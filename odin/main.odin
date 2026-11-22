package remote_tasks

// Remote Tasks — Odin + raylib slice.
// Scope: process table (sort, search, scroll, select, context menu, signals) + CPU/memory history.
// raylib draws everything; raygui supplies the text box, checkbox and buttons.

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:thread"
import "core:time"
import "core:unicode/utf8"
import rl "vendor:raylib"

// raylib bundles GLFW; posting an empty event wakes EndDrawing() while event waiting is on.
when ODIN_OS == .Linux {
	foreign import glfw_in_raylib "system:c" // symbol resolves from the libraylib.a vendor:raylib already links
	foreign glfw_in_raylib {
		glfwPostEmptyEvent :: proc "c" () ---
		glfwSetMouseButtonCallback :: proc "c" (window: rawptr, cb: Mouse_Cb) -> Mouse_Cb ---
		glfwSetKeyCallback :: proc "c" (window: rawptr, cb: Key_Cb) -> Key_Cb ---
	}
}

// raylib detects a click by comparing button state between frames, so a press and release that
// land in the same poll (touchpad taps, fast clicks while event-waiting) vanish. Latch them here.
Mouse_Cb :: #type proc "c" (window: rawptr, button, action, mods: i32)
Key_Cb :: #type proc "c" (window: rawptr, key, scancode, action, mods: i32)
raylib_mouse_cb: Mouse_Cb
raylib_key_cb: Key_Cb
mouse_latch: [8]bool
key_latch: [512]u8 // bit 0x80 = pressed this frame; low bits = GLFW mods at press time
MOD_CTRL :: 0x2

latch_key :: proc "c" (window: rawptr, key, scancode, action, mods: i32) {
	if action != 0 && key >= 0 && key < len(key_latch) do key_latch[key] = 0x80 | u8(mods & 0x3f) // press or repeat
	if raylib_key_cb != nil do raylib_key_cb(window, key, scancode, action, mods)
}

latch_mouse :: proc "c" (window: rawptr, button, action, mods: i32) {
	if action == 1 && button >= 0 && button < len(mouse_latch) do mouse_latch[button] = true
	if raylib_mouse_cb != nil do raylib_mouse_cb(window, button, action, mods)
}

clicked :: proc(b: rl.MouseButton) -> bool { return mouse_latch[int(b)] || rl.IsMouseButtonPressed(b) }
hit :: proc(k: rl.KeyboardKey) -> bool { return key_latch[int(k)] & 0x80 != 0 }
hit_rep :: hit // the callback latches repeats too
hit_ctrl :: proc(k: rl.KeyboardKey) -> bool { return hit(k) && key_latch[int(k)] & MOD_CTRL != 0 }

// ---------------------------------------------------------------- palette (matches the Electron CSS)
BG        :: rl.Color{0x0a, 0x0c, 0x16, 255}
BG2       :: rl.Color{0x0f, 0x12, 0x22, 255}
PANEL     :: rl.Color{0x14, 0x18, 0x30, 255}
PANEL2    :: rl.Color{0x1a, 0x1f, 0x3b, 255}
LINE      :: rl.Color{0x26, 0x2c, 0x52, 255}
LINE_SOFT :: rl.Color{0x1d, 0x22, 0x44, 255}
TEXT      :: rl.Color{0xe8, 0xea, 0xf8, 255}
MUTED     :: rl.Color{0x8b, 0x91, 0xbd, 255}
DIM       :: rl.Color{0x5b, 0x61, 0x90, 255}
CPU       :: rl.Color{0x22, 0xd3, 0xee, 255}
MEM       :: rl.Color{0xa7, 0x8b, 0xfa, 255}
DANGER    :: rl.Color{0xf4, 0x3f, 0x5e, 255}
OK        :: rl.Color{0x4a, 0xde, 0x80, 255}
AMBER     :: rl.Color{0xfb, 0xbf, 0x24, 255}
BLUE      :: rl.Color{0x60, 0xa5, 0xfa, 255}

ROW_H  :: 32
HEAD_H :: 32
HIST   :: 90
SPARK  :: 30

Sort_Key :: enum { Name, Pid, User, State, Cpu, Trend, Mem, Started, Command }

Column :: struct { title: string, key: Sort_Key, w: f32, right: bool }

COLUMNS := [?]Column{
	{"NAME", .Name, 0, false},     // flex
	{"PID", .Pid, 70, true},
	{"USER", .User, 96, false},
	{"STATE", .State, 96, false},
	{"CPU", .Cpu, 118, true},
	{"TREND", .Trend, 84, false},
	{"MEMORY", .Mem, 128, true},
	{"AGE", .Started, 72, true},
	{"COMMAND", .Command, 0, false}, // flex
}

Menu_Item :: enum { Copy_Pid, Copy_Command, Suspend, Resume, End, Kill }

App :: struct {
	snap:         ^Snapshot,
	index:        map[int]int, // pid -> index in snap.procs
	cpu_hist:     [HIST]f32,
	mem_hist:     [HIST]f32,
	proc_hist:    map[int][SPARK]f32,
	rows:         [dynamic]int, // visible order, indices into snap.procs
	held:         map[int]int, // pid -> row position while the pointer is over the table
	sort:         Sort_Key,
	desc:         bool,
	hide_kernel:  bool,
	search:       [256]u8,
	search_len:   int,
	search_edit:  bool,
	selected:     int,
	scroll:       f32,
	bar_drag:     bool,
	bar_grab:     f32,
	menu_open:    bool,
	menu_pid:     int,
	menu_pos:     rl.Vector2,
	menu_fresh:   bool, // opened this frame: don't treat the opening click as "outside"
	confirm_pid:  int,
	confirm_sig:  linux.Signal,
	toast:        [160]u8,
	toast_len:    int,
	toast_bad:    bool,
	toast_until:  time.Tick,
	paused:       bool,
	interval:     time.Duration,
	last_sample:  time.Tick,
	me:           string,
	frame_ms:     f64,
}

A: App
quit: bool

Fonts :: struct { sans, semi, title, mono, mono_s: rl.Font }
F: Fonts
SCALE: f32 = 1

main :: proc() {
	procfs_init()
	A.sort, A.desc, A.hide_kernel = .Cpu, true, true
	A.interval = 1500 * time.Millisecond
	A.me = current_user()

	rl.SetTraceLogLevel(.WARNING)
	rl.SetConfigFlags({.WINDOW_RESIZABLE, .WINDOW_HIGHDPI, .MSAA_4X_HINT, .VSYNC_HINT})
	rl.InitWindow(1280, 820, "Remote Tasks")
	rl.SetWindowMinSize(900, 560)
	rl.SetExitKey(.KEY_NULL)
	s := rl.GetWindowScaleDPI()
	SCALE = s.x if s.x > 0 else 1

	load_fonts()

	// Two quick samples so the first frame already has CPU deltas.
	A.snap = sample(nil)
	time.sleep(250 * time.Millisecond)
	take_sample()

	raylib_mouse_cb = glfwSetMouseButtonCallback(rl.GetWindowHandle(), latch_mouse)
	raylib_key_cb = glfwSetKeyCallback(rl.GetWindowHandle(), latch_key)
	rl.EnableEventWaiting() // only redraw on input or when the ticker posts a wake-up
	thread.create_and_start(ticker, self_cleanup = true)

	for !rl.WindowShouldClose() {
		if !A.paused && time.tick_since(A.last_sample) >= A.interval - 60 * time.Millisecond do take_sample()
		t0 := time.tick_now()
		rl.BeginDrawing()
		draw_frame()
		mouse_latch = {}
		key_latch = {}
		A.frame_ms = time.duration_milliseconds(time.tick_since(t0)) // CPU time to build the frame
		rl.EndDrawing() // blocks here until the next event
		free_all(context.temp_allocator)
	}
	sync.atomic_store(&quit, true)
	rl.CloseWindow()
}

ticker :: proc() {
	for !sync.atomic_load(&quit) {
		time.sleep(A.interval)
		glfwPostEmptyEvent()
	}
}

take_sample :: proc() {
	next := sample(A.snap)
	snapshot_free(A.snap)
	A.snap = next
	A.last_sample = time.tick_now()

	clear(&A.index)
	for p, i in A.snap.procs do A.index[p.pid] = i

	mem_pct := 100 * f32(A.snap.mem_used) / f32(max(A.snap.mem_total, 1))
	if A.mem_hist[HIST - 1] == 0 do slice.fill(A.mem_hist[:], mem_pct) // no ramp from zero on launch
	copy(A.cpu_hist[:], A.cpu_hist[1:]); A.cpu_hist[HIST - 1] = A.snap.cpu_total
	copy(A.mem_hist[:], A.mem_hist[1:]); A.mem_hist[HIST - 1] = mem_pct

	for p in A.snap.procs {
		h := A.proc_hist[p.pid] or_else {}
		copy(h[:], h[1:]); h[SPARK - 1] = p.cpu
		A.proc_hist[p.pid] = h
	}
	dead := make([dynamic]int, context.temp_allocator)
	for pid in A.proc_hist do if pid not_in A.index do append(&dead, pid)
	for pid in dead do delete_key(&A.proc_hist, pid)
	if A.selected != 0 && A.selected not_in A.index do A.selected = 0
}

// ---------------------------------------------------------------- fonts & text

load_fonts :: proc() {
	SANS  :: []cstring{"/usr/share/fonts/opentype/fira/FiraSans-Regular.otf", "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"}
	SEMI  :: []cstring{"/usr/share/fonts/opentype/fira/FiraSans-SemiBold.otf", "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"}
	MONO  :: []cstring{"/usr/share/fonts/opentype/fira/FiraMono-Regular.otf", "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf"}
	F.sans   = load_font(SANS, 13)
	F.semi   = load_font(SEMI, 12)
	F.title  = load_font(SEMI, 26)
	F.mono   = load_font(MONO, 12)
	F.mono_s = load_font(MONO, 11)
}

load_font :: proc(paths: []cstring, px: f32) -> rl.Font {
	cps := make([dynamic]rune, context.temp_allocator)
	for r in rune(32) ..= rune(126) do append(&cps, r)
	for r in "…·≥✕—" do append(&cps, r)
	for p in paths {
		if !rl.FileExists(p) do continue
		f := rl.LoadFontEx(p, i32(px * SCALE + 0.5), raw_data(cps), i32(len(cps)))
		if f.texture.id == 0 do continue
		rl.SetTextureFilter(f.texture, .BILINEAR)
		return f
	}
	return rl.GetFontDefault()
}

fsize :: #force_inline proc(f: rl.Font) -> f32 { return f32(f.baseSize) / SCALE }
snap_px :: #force_inline proc(v: f32) -> f32 { return f32(int(v * SCALE + 0.5)) / SCALE }
cstr :: proc(s: string) -> cstring { return strings.clone_to_cstring(s, context.temp_allocator) }

text :: proc(f: rl.Font, s: string, x, y: f32, c: rl.Color) {
	rl.DrawTextEx(f, cstr(s), {snap_px(x), snap_px(y)}, fsize(f), 0, c)
}
measure :: proc(f: rl.Font, s: string) -> f32 {
	return rl.MeasureTextEx(f, cstr(s), fsize(f), 0).x
}
// Text vertically centred in a band [y, y+h].
text_mid :: proc(f: rl.Font, s: string, x, y, h: f32, c: rl.Color) {
	text(f, s, x, y + (h - fsize(f)) / 2, c)
}
// Truncates with an ellipsis to fit `w`.
fit :: proc(f: rl.Font, s: string, w: f32) -> string {
	if measure(f, s) <= w do return s
	lo, hi := 0, len(s)
	for lo < hi {
		mid := (lo + hi + 1) / 2
		for mid > 0 && mid < len(s) && s[mid] & 0xC0 == 0x80 do mid -= 1
		if mid <= lo { break }
		if measure(f, fmt.tprintf("%s…", s[:mid])) <= w do lo = mid
		else do hi = mid - 1
	}
	return fmt.tprintf("%s…", s[:lo])
}

// ---------------------------------------------------------------- list building

search_text :: proc() -> string { return string(A.search[:A.search_len]) }

build_rows :: proc(hold: bool) {
	clear(&A.rows)
	q := strings.to_lower(strings.trim_space(search_text()), context.temp_allocator)
	terms := strings.fields(q, context.temp_allocator)
	A.snap.kernel_hidden = 0
	outer: for p, i in A.snap.procs {
		if A.hide_kernel && p.kernel { A.snap.kernel_hidden += 1; continue }
		for t in terms do if !strings.contains(p.hay, t) do continue outer
		append(&A.rows, i)
	}
	if hold && len(A.held) > 0 {
		slice.sort_by(A.rows[:], proc(a, b: int) -> bool {
			pa, pb := A.snap.procs[a].pid, A.snap.procs[b].pid
			ia := A.held[pa] or_else 1 << 30
			ib := A.held[pb] or_else 1 << 30
			return ia < ib if ia != ib else pa < pb
		})
	} else {
		slice.sort_by(A.rows[:], less)
	}
	clear(&A.held)
	for r, i in A.rows do A.held[A.snap.procs[r].pid] = i
}

less :: proc(ai, bi: int) -> bool {
	a, b := &A.snap.procs[ai], &A.snap.procs[bi]
	c: int
	switch A.sort {
	case .Name:    c = strings.compare(a.name, b.name)
	case .Pid:     c = cmp(a.pid, b.pid)
	case .User:    c = strings.compare(a.user, b.user)
	case .State:   c = cmp(a.state, b.state)
	case .Cpu, .Trend: c = cmp(a.cpu, b.cpu)
	case .Mem:     c = cmp(a.rss, b.rss)
	case .Started: c = cmp(a.started, b.started)
	case .Command: c = strings.compare(a.command, b.command)
	}
	if c == 0 do return a.pid < b.pid
	return c > 0 if A.desc else c < 0
}

cmp :: proc(a, b: $T) -> int { return -1 if a < b else (1 if a > b else 0) }

// ---------------------------------------------------------------- frame

draw_frame :: proc() {
	W, H := f32(rl.GetScreenWidth()), f32(rl.GetScreenHeight())
	rl.ClearBackground(BG)
	rl.SetMouseCursor(.IBEAM if rl.CheckCollisionPointRec(rl.GetMousePosition(), {f32(rl.GetScreenWidth()) - 24 - 380, 22, 380, 36}) else .DEFAULT)
	modal := A.menu_open || A.confirm_pid != 0
	mouse := rl.GetMousePosition()

	pad: f32 = 24
	table := rl.Rectangle{pad, 236, W - pad * 2, H - 236 - pad}
	hovering_table := !modal && rl.CheckCollisionPointRec(mouse, table)
	build_rows(hovering_table)

	handle_keys(table)

	// header
	text(F.title, "Processes", pad, 20, TEXT)
	sub := fmt.tprintf("Showing %d of %d processes", len(A.rows), len(A.snap.procs))
	if A.hide_kernel && A.snap.kernel_hidden > 0 do sub = fmt.tprintf("%s · %d kernel threads hidden", sub, A.snap.kernel_hidden)
	if hovering_table do sub = fmt.tprintf("%s · order held while hovering", sub)
	if A.paused do sub = fmt.tprintf("%s · PAUSED", sub)
	text(F.sans, sub, pad, 54, MUTED)

	// search (raygui)
	sr := rl.Rectangle{W - pad - 380, 22, 380, 36}
	if !modal && clicked(.LEFT) do A.search_edit = rl.CheckCollisionPointRec(mouse, sr)
	text_input(sr, A.search_edit && !modal)
	if !modal {
		if toggle({pad, 82, 0, 24}, "Hide kernel threads", A.hide_kernel) do A.hide_kernel = !A.hide_kernel
		if button({pad + 190, 80, 86, 28}, "Resume" if A.paused else "Pause", false) do A.paused = !A.paused
	}

	// perf readout — proves the "cheap" claim
	perf := fmt.tprintf("frame %.2f ms · sample every %.1fs", A.frame_ms, time.duration_seconds(A.interval))
	text(F.mono_s, perf, W - pad - measure(F.mono_s, perf), 88, DIM)

	// charts
	cw := (W - pad * 2 - 16) / 2
	chart({pad, 120, cw, 100}, "CPU", fmt.tprintf("%.1f%%", A.snap.cpu_total), A.cpu_hist[:], CPU)
	chart({pad + cw + 16, 120, cw, 100}, "MEMORY",
		fmt.tprintf("%s / %s", fmt_bytes(A.snap.mem_used), fmt_bytes(A.snap.mem_total)), A.mem_hist[:], MEM)

	draw_table(table, modal)

	if A.menu_open do draw_menu()
	if A.confirm_pid != 0 do draw_confirm(W, H)
	draw_toast(W, H)
}

chart :: proc(r: rl.Rectangle, title, value: string, data: []f32, col: rl.Color) {
	card(r)
	text(F.mono_s, title, r.x + 14, r.y + 12, MUTED)
	text(F.semi, value, r.x + r.width - 14 - measure(F.semi, value), r.y + 11, TEXT)
	plot := rl.Rectangle{r.x + 14, r.y + 34, r.width - 28, r.height - 46}
	rl.DrawLineV({plot.x, plot.y + plot.height}, {plot.x + plot.width, plot.y + plot.height}, LINE_SOFT)
	n := len(data)
	step := plot.width / f32(n - 1)
	ys := make([]f32, n, context.temp_allocator)
	for v, i in data do ys[i] = plot.y + plot.height * (1 - clamp(v, 0, 100) / 100)
	// Gradient fill, one column per pixel: cheap and avoids triangle-winding fuss.
	top := rl.Fade(col, 0.35); bot := rl.Fade(col, 0.0)
	for x := plot.x; x < plot.x + plot.width; x += 1 {
		t := (x - plot.x) / step
		i := min(int(t), n - 2)
		y := ys[i] + (ys[i + 1] - ys[i]) * (t - f32(i))
		rl.DrawRectangleGradientV(i32(x), i32(y), 1, i32(plot.y + plot.height - y), top, bot)
	}
	for i in 0 ..< n - 1 {
		rl.DrawLineEx({plot.x + f32(i) * step, ys[i]}, {plot.x + f32(i + 1) * step, ys[i + 1]}, 2, col)
	}
}

card :: proc(r: rl.Rectangle) {
	rl.DrawRectangleRounded(r, 12 / min(r.width, r.height), 8, PANEL)
	rl.DrawRectangleRoundedLinesEx(r, 12 / min(r.width, r.height), 8, 1, LINE_SOFT)
}

col_widths :: proc(total: f32) -> [len(COLUMNS)]f32 {
	w: [len(COLUMNS)]f32
	fixed: f32
	for c, i in COLUMNS { w[i] = c.w; fixed += c.w }
	flex := max(total - fixed, 200)
	w[0] = flex * 0.38
	w[len(COLUMNS) - 1] = flex * 0.62
	return w
}

draw_table :: proc(r: rl.Rectangle, modal: bool) {
	card(r)
	inner := rl.Rectangle{r.x + 1, r.y + 1, r.width - 12, r.height - 2}
	ws := col_widths(inner.width - 16)
	mouse := rl.GetMousePosition()
	live := !modal

	// header
	x := inner.x + 8
	for c, i in COLUMNS {
		hr := rl.Rectangle{x, inner.y, ws[i], HEAD_H}
		hot := live && c.key != .Trend && rl.CheckCollisionPointRec(mouse, hr)
		active := A.sort == c.key
		color := CPU if active else (TEXT if hot else MUTED)
		tw := measure(F.mono_s, c.title)
		tx := hr.x + 8 if !c.right else hr.x + hr.width - 8 - tw - (10 if active else 0)
		text_mid(F.mono_s, c.title, tx, hr.y, HEAD_H, color)
		if active {
			ax, ay := tx + tw + 5, hr.y + HEAD_H / 2
			if A.desc do rl.DrawTriangle({ax, ay - 2}, {ax + 3, ay + 3}, {ax + 6, ay - 2}, CPU)
			else do rl.DrawTriangle({ax + 3, ay - 3}, {ax, ay + 2}, {ax + 6, ay + 2}, CPU)
		}
		if hot do rl.SetMouseCursor(.POINTING_HAND)
		if hot && clicked(.LEFT) {
			if A.sort == c.key do A.desc = !A.desc
			else { A.sort = c.key; A.desc = c.key == .Cpu || c.key == .Mem || c.key == .Started }
			clear(&A.held) // a deliberate re-sort overrides the hover hold
		}
		x += ws[i]
	}
	rl.DrawLineV({inner.x, inner.y + HEAD_H}, {inner.x + inner.width + 10, inner.y + HEAD_H}, LINE_SOFT)

	body := rl.Rectangle{inner.x, inner.y + HEAD_H, inner.width, inner.height - HEAD_H}
	content := f32(len(A.rows)) * ROW_H
	max_scroll := max(content - body.height, 0)
	if live && rl.CheckCollisionPointRec(mouse, r) do A.scroll -= rl.GetMouseWheelMove() * ROW_H * 3
	A.scroll = clamp(A.scroll, 0, max_scroll)

	if len(A.rows) == 0 {
		msg := "No processes match those filters."
		text(F.sans, msg, body.x + (body.width - measure(F.sans, msg)) / 2, body.y + 40, MUTED)
	}

	max_rss: u64 = 1
	for i in A.rows do max_rss = max(max_rss, A.snap.procs[i].rss)

	rl.BeginScissorMode(i32(body.x * SCALE), i32(body.y * SCALE), i32((body.width + 10) * SCALE), i32(body.height * SCALE))
	first := int(A.scroll / ROW_H)
	last := min(len(A.rows), first + int(body.height / ROW_H) + 2)
	for ri in first ..< last {
		p := &A.snap.procs[A.rows[ri]]
		y := body.y + f32(ri) * ROW_H - A.scroll
		rr := rl.Rectangle{body.x, y, body.width + 10, ROW_H}
		hot := live && !A.bar_drag && rl.CheckCollisionPointRec(mouse, rr) && rl.CheckCollisionPointRec(mouse, body)
		if p.pid == A.selected {
			rl.DrawRectangleRec(rr, rl.Fade(CPU, 0.12))
			rl.DrawRectangleRec({rr.x, rr.y, 3, rr.height}, CPU)
		} else if hot {
			rl.DrawRectangleRec(rr, rl.Fade(CPU, 0.05))
		}
		rl.DrawLineV({rr.x, y + ROW_H}, {rr.x + rr.width, y + ROW_H}, rl.Fade(LINE_SOFT, 0.6))
		draw_row(p, inner.x + 8, y, ws, max_rss)
		if hot && clicked(.LEFT) { A.selected = p.pid; A.search_edit = false }
		if hot && clicked(.RIGHT) {
			A.selected = p.pid
			A.menu_open, A.menu_pid, A.menu_pos, A.menu_fresh = true, p.pid, mouse, true
		}
	}
	rl.EndScissorMode()

	// scrollbar
	if max_scroll > 0 {
		track := rl.Rectangle{r.x + r.width - 10, body.y + 4, 6, body.height - 8}
		th := max(track.height * body.height / content, 30)
		ty := track.y + (track.height - th) * A.scroll / max_scroll
		thumb := rl.Rectangle{track.x, ty, track.width, th}
		over := live && rl.CheckCollisionPointRec(mouse, {track.x - 4, track.y, track.width + 8, track.height})
		if over && clicked(.LEFT) {
			A.bar_drag = true
			A.bar_grab = mouse.y - ty if rl.CheckCollisionPointRec(mouse, {thumb.x - 4, thumb.y, thumb.width + 8, thumb.height}) else th / 2
		}
		if A.bar_drag {
			if !rl.IsMouseButtonDown(.LEFT) do A.bar_drag = false
			else do A.scroll = clamp((mouse.y - A.bar_grab - track.y) / (track.height - th) * max_scroll, 0, max_scroll)
		}
		rl.DrawRectangleRounded(thumb, 1, 6, LINE if !(over || A.bar_drag) else DIM)
	}
}

draw_row :: proc(p: ^Proc, x0, y: f32, ws: [len(COLUMNS)]f32, max_rss: u64) {
	x := x0
	for c, i in COLUMNS {
		w := ws[i]
		cx := x + 8
		cw := w - 16
		switch c.key {
		case .Name:
			av := rl.Rectangle{cx, y + 6, 20, 20}
			rl.DrawRectangleRounded(av, 0.35, 6, avatar_color(p.name))
			initial := strings.to_upper(p.name[:1] if len(p.name) > 0 else "?", context.temp_allocator)
			text(F.semi, initial, av.x + (20 - measure(F.semi, initial)) / 2, av.y + (20 - fsize(F.semi)) / 2, BG)
			label := p.name
			tag := ""
			if p.pid == own_pid() do tag = "THIS APP"
			text_mid(F.sans, fit(F.sans, label, cw - 28 - (measure(F.mono_s, tag) + 14 if tag != "" else 0)), cx + 28, y, ROW_H, TEXT)
			if tag != "" {
				tx := cx + 28 + measure(F.sans, label) + 8
				tr := rl.Rectangle{tx, y + 9, measure(F.mono_s, tag) + 10, 15}
				rl.DrawRectangleRounded(tr, 0.4, 4, rl.Fade(OK, 0.18))
				text_mid(F.mono_s, tag, tr.x + 5, tr.y, tr.height, OK)
			}
		case .Pid:
			s := fmt.tprintf("%d", p.pid)
			text_mid(F.mono, s, cx + cw - measure(F.mono, s), y, ROW_H, TEXT)
		case .User:
			text_mid(F.mono, fit(F.mono, p.user, cw), cx, y, ROW_H, TEXT if p.user == A.me else DIM)
		case .State:
			label, col := state_label(p.state)
			rl.DrawCircleV({cx + 4, y + ROW_H / 2}, 3.5, col)
			text_mid(F.sans, label, cx + 14, y, ROW_H, MUTED)
		case .Cpu:
			hot := p.cpu >= 25
			s := fmt.tprintf("%.1f%%", p.cpu)
			meter(cx, y, cw, s, p.cpu / 100, DANGER if hot else CPU, DANGER if hot else TEXT)
		case .Trend:
			h := A.proc_hist[p.pid] or_else {}
			spark({cx, y + 7, min(cw, 70), ROW_H - 14}, h[:], DANGER if p.cpu >= 25 else CPU)
		case .Mem:
			meter(cx, y, cw, fmt_bytes(p.rss), f32(p.rss) / f32(max_rss), MEM, TEXT)
		case .Started:
			s := fmt_age(p.started)
			text_mid(F.mono, s, cx + cw - measure(F.mono, s), y, ROW_H, DIM)
		case .Command:
			text_mid(F.mono, fit(F.mono, p.command, cw), cx, y, ROW_H, DIM)
		}
		x += w
	}
}

meter :: proc(x, y, w: f32, label: string, frac: f32, bar, fg: rl.Color) {
	tw := max(measure(F.mono, label), 50)
	track := rl.Rectangle{x, y + ROW_H / 2 - 2, max(w - tw - 8, 10), 4}
	rl.DrawRectangleRounded(track, 1, 4, LINE_SOFT)
	if frac > 0.005 do rl.DrawRectangleRounded({track.x, track.y, max(track.width * clamp(frac, 0, 1), 3), track.height}, 1, 4, bar)
	text_mid(F.mono, label, x + w - measure(F.mono, label), y, ROW_H, fg)
}

spark :: proc(r: rl.Rectangle, data: []f32, col: rl.Color) {
	peak: f32 = 5
	for v in data do peak = max(peak, v)
	n := len(data)
	step := r.width / f32(n - 1)
	for i in 0 ..< n - 1 {
		a := rl.Vector2{r.x + f32(i) * step, r.y + r.height * (1 - data[i] / peak)}
		b := rl.Vector2{r.x + f32(i + 1) * step, r.y + r.height * (1 - data[i + 1] / peak)}
		rl.DrawLineEx(a, b, 1.5, col)
	}
}

// ---------------------------------------------------------------- input

handle_keys :: proc(table: rl.Rectangle) {
	if A.confirm_pid != 0 {
		if hit(.ESCAPE) do A.confirm_pid = 0
		if hit(.ENTER) || hit(.KP_ENTER) do do_confirm()
		return
	}
	if hit(.ESCAPE) {
		if A.menu_open do A.menu_open = false
		else if A.search_edit do A.search_edit = false
		else do A.selected = 0
		return
	}
	if A.search_edit do return // raygui owns the keyboard while editing
	if hit(.SLASH) || hit_ctrl(.F) {
		A.search_edit = true
		return
	}
	if hit(.SPACE) do A.paused = !A.paused
	if len(A.rows) == 0 do return

	cur := -1
	for r, i in A.rows do if A.snap.procs[r].pid == A.selected { cur = i; break }
	page := int((table.height - HEAD_H) / ROW_H) - 1
	next := cur
	if hit_rep(.DOWN) do next = cur + 1
	if hit_rep(.UP) do next = max(cur - 1, 0)
	if hit_rep(.PAGE_DOWN) do next = cur + page
	if hit_rep(.PAGE_UP) do next = max(cur - page, 0)
	if hit(.HOME) do next = 0
	if hit(.END) do next = len(A.rows) - 1
	if next != cur {
		next = clamp(next, 0, len(A.rows) - 1)
		A.selected = A.snap.procs[A.rows[next]].pid
		// keep it in view
		body_h := table.height - HEAD_H - 2
		top := f32(next) * ROW_H
		if top < A.scroll do A.scroll = top
		if top + ROW_H > A.scroll + body_h do A.scroll = top + ROW_H - body_h
	}
	if A.selected != 0 && hit(.DELETE) {
		ask(A.selected, .SIGKILL if key_latch[int(rl.KeyboardKey.DELETE)] & 0x1 != 0 else .SIGTERM) // 0x1 = shift
	}
}

// ---------------------------------------------------------------- context menu, confirm, toast

draw_menu :: proc() {
	p, ok := proc_by_pid(A.menu_pid)
	if !ok { A.menu_open = false; return }
	items := [?]Menu_Item{.Copy_Pid, .Copy_Command, .Resume if p.state == 'T' else .Suspend, .End, .Kill}
	labels := [Menu_Item]string{
		.Copy_Pid = "Copy PID", .Copy_Command = "Copy command", .Suspend = "Suspend", .Resume = "Resume",
		.End = "End process", .Kill = "Force kill",
	}
	w: f32 = 210
	head: f32 = 30
	h := head + f32(len(items)) * 30 + 8
	x := min(A.menu_pos.x, f32(rl.GetScreenWidth()) - w - 8)
	y := min(A.menu_pos.y, f32(rl.GetScreenHeight()) - h - 8)
	r := rl.Rectangle{x, y, w, h}
	rl.DrawRectangleRounded({r.x + 2, r.y + 6, r.width, r.height}, 0.06, 8, rl.Fade(rl.BLACK, 0.4))
	rl.DrawRectangleRounded(r, 0.06, 8, PANEL2)
	rl.DrawRectangleRoundedLinesEx(r, 0.06, 8, 1, LINE)
	text_mid(F.semi, fit(F.semi, fmt.tprintf("%s · %d", p.name, p.pid), w - 24), x + 12, y + 2, head, MUTED)
	mouse := rl.GetMousePosition()
	for it, i in items {
		ir := rl.Rectangle{x + 4, y + head + f32(i) * 30, w - 8, 28}
		hot := rl.CheckCollisionPointRec(mouse, ir)
		danger := it == .End || it == .Kill
		if hot do rl.DrawRectangleRounded(ir, 0.25, 6, rl.Fade(DANGER, 0.15) if danger else LINE_SOFT)
		text_mid(F.sans, labels[it], ir.x + 10, ir.y, ir.height, DANGER if danger else TEXT)
		if hot && clicked(.LEFT) {
			A.menu_open = false
			switch it {
			case .Copy_Pid:     rl.SetClipboardText(cstr(fmt.tprintf("%d", p.pid))); show_toast("Copied PID", false)
			case .Copy_Command: rl.SetClipboardText(cstr(p.command)); show_toast("Copied command", false)
			case .Suspend:      signal(p.pid, .SIGSTOP)
			case .Resume:       signal(p.pid, .SIGCONT)
			case .End:          ask(p.pid, .SIGTERM)
			case .Kill:         ask(p.pid, .SIGKILL)
			}
		}
	}
	if (clicked(.LEFT) || clicked(.RIGHT)) && !rl.CheckCollisionPointRec(mouse, r) && !A.menu_fresh {
		A.menu_open = false
	}
	A.menu_fresh = false
}

ask :: proc(pid: int, sig: linux.Signal) { A.confirm_pid, A.confirm_sig = pid, sig }

do_confirm :: proc() {
	signal(A.confirm_pid, A.confirm_sig)
	A.confirm_pid = 0
}

signal :: proc(pid: int, sig: linux.Signal) {
	p, _ := proc_by_pid(pid)
	if send_signal(pid, sig) {
		show_toast(fmt.tprintf("Sent %v to %s (%d)", sig, p.name, pid), false)
	} else {
		show_toast(fmt.tprintf("Couldn't signal %s (%d): permission denied?", p.name, pid), true)
	}
}

draw_confirm :: proc(W, H: f32) {
	rl.DrawRectangleRec({0, 0, W, H}, rl.Fade(BG, 0.7))
	p, ok := proc_by_pid(A.confirm_pid)
	if !ok { A.confirm_pid = 0; return }
	kill := A.confirm_sig == .SIGKILL
	r := rl.Rectangle{(W - 420) / 2, (H - 170) / 2, 420, 170}
	card(r)
	text(F.title, "Force kill?" if kill else "End process?", r.x + 22, r.y + 20, TEXT)
	text(F.sans, fit(F.sans, fmt.tprintf("%s (PID %d) · %s", p.name, p.pid, p.user), r.width - 44), r.x + 22, r.y + 62, MUTED)
	text(F.sans, "SIGKILL can't be caught; unsaved work is lost." if kill else "Sends SIGTERM so it can shut down cleanly.", r.x + 22, r.y + 84, DIM)
	if button({r.x + r.width - 222, r.y + r.height - 50, 96, 32}, "Cancel  (Esc)", false) do A.confirm_pid = 0
	else if button({r.x + r.width - 118, r.y + r.height - 50, 96, 32}, "Kill  (Enter)" if kill else "End  (Enter)", true) do do_confirm()
}

show_toast :: proc(msg: string, bad: bool) {
	A.toast_len = copy(A.toast[:], msg)
	A.toast_bad = bad
	A.toast_until = time.tick_add(time.tick_now(), 3 * time.Second)
}

draw_toast :: proc(W, H: f32) {
	if A.toast_len == 0 do return
	if time.tick_diff(time.tick_now(), A.toast_until) <= 0 { A.toast_len = 0; return }
	msg := string(A.toast[:A.toast_len])
	w := measure(F.sans, msg) + 32
	r := rl.Rectangle{(W - w) / 2, H - 64, w, 36}
	rl.DrawRectangleRounded(r, 0.4, 8, PANEL2)
	rl.DrawRectangleRoundedLinesEx(r, 0.4, 8, 1, DANGER if A.toast_bad else OK)
	text_mid(F.sans, msg, r.x + 16, r.y, r.height, TEXT)
}

// ---------------------------------------------------------------- widgets (latch-aware)

// Single-line search field. Drains the whole char queue each frame (raygui's GuiTextBox takes one
// char per frame, and raylib clears the queue every poll, so fast typing and pastes lost characters).
text_input :: proc(r: rl.Rectangle, focused: bool) {
	if focused {
		for ch := rl.GetCharPressed(); ch != 0; ch = rl.GetCharPressed() {
			when ODIN_DEBUG do fmt.eprintf("char %q\n", ch)
			search_insert(ch)
		}
		if hit_rep(.BACKSPACE) {
			if hit_ctrl(.BACKSPACE) {
				for A.search_len > 0 && A.search[A.search_len - 1] == ' ' do A.search_len -= 1
				for A.search_len > 0 && A.search[A.search_len - 1] != ' ' do A.search_len -= 1
			} else {
				for A.search_len > 0 {
					A.search_len -= 1
					if A.search[A.search_len] & 0xC0 != 0x80 do break // whole UTF-8 char
				}
			}
		}
		if hit_ctrl(.U) do A.search_len = 0
		if hit_ctrl(.V) {
			if clip := rl.GetClipboardText(); clip != nil do for ch in string(clip) do search_insert(ch)
		}
	} else {
		for rl.GetCharPressed() != 0 {} // e.g. the '/' that focuses the field
	}
	rl.DrawRectangleRounded(r, 10 / r.height, 6, BG2 if focused else PANEL)
	rl.DrawRectangleRoundedLinesEx(r, 10 / r.height, 6, 1, CPU if focused else LINE)
	tx := r.x + 14
	s := search_text()
	if s == "" && !focused {
		text_mid(F.sans, "Search name, PID, user, command…  ( / )", tx, r.y, r.height, DIM)
		return
	}
	// Show the tail when the text is wider than the box.
	avail := r.width - 28 - 30
	vis := s
	for len(vis) > 0 && measure(F.sans, vis) > avail {
		_, n := utf8_first(vis)
		vis = vis[n:]
	}
	text_mid(F.sans, vis, tx, r.y, r.height, TEXT)
	if focused {
		cx := tx + measure(F.sans, vis) + 1
		rl.DrawRectangleRec({cx, r.y + 10, 1.5, r.height - 20}, CPU)
	}
	if s != "" {
		xr := rl.Rectangle{r.x + r.width - 30, r.y + (r.height - 20) / 2, 20, 20}
		hot := rl.CheckCollisionPointRec(rl.GetMousePosition(), xr)
		text_mid(F.sans, "✕", xr.x + 4, xr.y, xr.height, TEXT if hot else DIM)
		if hot && clicked(.LEFT) do A.search_len = 0
	}
}

search_insert :: proc(ch: rune) {
	if ch < ' ' do return
	b, n := utf8_encode(ch)
	if A.search_len + n > len(A.search) do return
	copy(A.search[A.search_len:], b[:n])
	A.search_len += n
}

button :: proc(r: rl.Rectangle, label: string, danger: bool) -> bool {
	hot := rl.CheckCollisionPointRec(rl.GetMousePosition(), r)
	base := rl.Fade(DANGER, 0.22 if hot else 0.14) if danger else (PANEL2 if hot else PANEL)
	rl.DrawRectangleRounded(r, 8 / r.height, 6, base)
	rl.DrawRectangleRoundedLinesEx(r, 8 / r.height, 6, 1, rl.Fade(DANGER, 0.5) if danger else LINE)
	text_mid(F.sans, label, r.x + (r.width - measure(F.sans, label)) / 2, r.y, r.height, TEXT)
	if hot do rl.SetMouseCursor(.POINTING_HAND)
	return hot && clicked(.LEFT)
}

// Switch styled like the CSS .toggle; r.width is ignored (sized to the label).
toggle :: proc(r: rl.Rectangle, label: string, on: bool) -> bool {
	w := 30 + 8 + measure(F.sans, label)
	hit_r := rl.Rectangle{r.x, r.y, w, r.height}
	track := rl.Rectangle{r.x, r.y + (r.height - 17) / 2, 30, 17}
	rl.DrawRectangleRounded(track, 1, 8, CPU if on else LINE)
	rl.DrawCircleV({track.x + (21.5 if on else 8.5), track.y + 8.5}, 6.5, TEXT)
	text_mid(F.sans, label, r.x + 38, r.y, r.height, MUTED)
	hot := rl.CheckCollisionPointRec(rl.GetMousePosition(), hit_r)
	if hot do rl.SetMouseCursor(.POINTING_HAND)
	return hot && clicked(.LEFT)
}

// ---------------------------------------------------------------- helpers

proc_by_pid :: proc(pid: int) -> (Proc, bool) {
	i, ok := A.index[pid]
	if !ok do return {}, false
	return A.snap.procs[i], true
}

own_pid :: proc() -> int {
	@(static) pid: int
	if pid == 0 do pid = int(linux.getpid())
	return pid
}

state_label :: proc(s: u8) -> (string, rl.Color) {
	switch s {
	case 'R': return "Running", OK
	case 'S', 'I': return "Sleeping", BLUE
	case 'D': return "Blocked", AMBER
	case 'T', 't': return "Stopped", DANGER
	case 'Z': return "Zombie", DANGER
	}
	return "Unknown", DIM
}

avatar_color :: proc(name: string) -> rl.Color {
	h: u32 = 2166136261
	for c in transmute([]u8)name do h = (h ~ u32(c)) * 16777619
	return rl.ColorFromHSV(f32(h % 360), 0.55, 0.95)
}

fmt_bytes :: proc(b: u64) -> string {
	f := f64(b)
	switch {
	case f >= 1 << 30: return fmt.tprintf("%.1f GB", f / (1 << 30))
	case f >= 100 << 20: return fmt.tprintf("%.0f MB", f / (1 << 20))
	case f >= 1 << 20: return fmt.tprintf("%.1f MB", f / (1 << 20))
	}
	return fmt.tprintf("%.0f KB", f / 1024)
}

fmt_age :: proc(started: i64) -> string {
	d := time.time_to_unix(time.now()) - started
	switch {
	case d < 60: return fmt.tprintf("%ds", d)
	case d < 3600: return fmt.tprintf("%dm", d / 60)
	case d < 86400: return fmt.tprintf("%dh %dm", d / 3600, d % 3600 / 60)
	}
	return fmt.tprintf("%dd %dh", d / 86400, d % 86400 / 3600)
}

utf8_first :: proc(s: string) -> (rune, int) { return utf8.decode_rune_in_string(s) }
utf8_encode :: proc(r: rune) -> ([4]u8, int) { return utf8.encode_rune(r) }
