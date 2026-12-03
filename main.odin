package remote_tasks

// Remote Tasks — Odin + raylib.
// main.odin: window, frame loop, sampling schedule, sidebar, and the shared widgets every page uses.
// Pages: overview.odin, processes.odin (+ details.odin), net.odin (Remotes), logs.odin (Logs).

import "core:fmt"
import os "core:os"
import "core:mem/virtual"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:thread"
import "core:time"
import "core:unicode/utf8"
import rl "vendor:raylib"

// raylib bundles GLFW; posting an empty event wakes EndDrawing() while event waiting is on.
when ODIN_OS == .Linux {
	foreign import glfw_in_raylib "system:c" // symbols resolve from the libraylib.a vendor:raylib already links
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
MOD_SHIFT :: 0x1
MOD_CTRL  :: 0x2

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
hit_shift :: proc(k: rl.KeyboardKey) -> bool { return hit(k) && key_latch[int(k)] & MOD_SHIFT != 0 }

// ---------------------------------------------------------------- palette (matches the Electron CSS)
BG        :: rl.Color{0x0a, 0x0c, 0x16, 255}
BG2       :: rl.Color{0x0f, 0x12, 0x22, 255}
PANEL     :: rl.Color{0x14, 0x18, 0x30, 255}
PANEL2    :: rl.Color{0x1a, 0x1f, 0x3b, 255}
LINE      :: rl.Color{0x26, 0x2c, 0x52, 255}
LINE_SOFT :: rl.Color{0x1d, 0x22, 0x44, 255}
TEXT      :: rl.Color{0xe8, 0xea, 0xf8, 255}
MUTED     :: rl.Color{0x8b, 0x91, 0xbd, 255}
DIM       :: rl.Color{0x5c, 0x62, 0x8c, 255}
CPU       :: rl.Color{0x22, 0xd3, 0xee, 255}
MEM       :: rl.Color{0xa7, 0x8b, 0xfa, 255}
NET       :: rl.Color{0x34, 0xd3, 0x99, 255}
UP        :: rl.Color{0xf4, 0x72, 0xb6, 255}
DANGER    :: rl.Color{0xf4, 0x3f, 0x5e, 255}
OK        :: rl.Color{0x4a, 0xde, 0x80, 255}
AMBER     :: rl.Color{0xfb, 0xbf, 0x24, 255}
BLUE      :: rl.Color{0x60, 0xa5, 0xfa, 255}

ROW_H  :: 32
HEAD_H :: 32
HIST   :: 90
SPARK  :: 30
RAIL_W :: 216
PAD    :: 24

Hist :: struct { cpu, rss: [HIST]f32 }

Tab :: enum { Overview, Processes, Remotes, Logs }

App :: struct {
	tab:          Tab,
	snap:         ^Snapshot,
	index:        map[int]int, // pid -> index in snap.procs
	cpu_hist:     [HIST]f32,
	mem_hist:     [HIST]f32,
	proc_hist:    map[int]Hist,
	confirm_pid:  int,
	confirm_sig:  linux.Signal,
	toast:        [160]u8,
	toast_len:    int,
	toast_bad:    bool,
	toast_until:  time.Tick,
	paused:       bool,
	interval:     time.Duration,
	last_sample:  time.Tick,
	samples:      int,
	me:           string,
	host:         string,
	frame_ms:     f64,
	animating:    bool,
}

A: App
quit: bool

Fonts :: struct { sans, semi, semi_l, title, mono, mono_s: rl.Font }
F: Fonts
SCALE: f32 = 1 // monitor DPI scale
ZOOM: f32 = 1  // user's UI size (Ctrl +/-/0, or the sidebar control); layout and fonts scale together
ZOOMS := [?]f32{0.9, 1, 1.1, 1.2, 1.3, 1.4, 1.5}
MIN_W :: 1000 // smallest logical window the layout is designed for
MIN_H :: 600

INTERVALS := [?]time.Duration{1000 * time.Millisecond, 1500 * time.Millisecond, 3000 * time.Millisecond, 5000 * time.Millisecond}

main :: proc() {
	procfs_init()
	overview_init()
	procs_init()
	N.sort = .Port
	A.interval = 1500 * time.Millisecond
	A.me = current_user()
	A.host = hostname()

	rl.SetTraceLogLevel(.WARNING)
	rl.SetConfigFlags({.WINDOW_RESIZABLE, .WINDOW_HIGHDPI, .MSAA_4X_HINT, .VSYNC_HINT})
	rl.InitWindow(1360, 860, "Remote Tasks")
	rl.SetExitKey(.KEY_NULL)
	s := rl.GetWindowScaleDPI()
	SCALE = s.x if s.x > 0 else 1

	set_zoom(load_zoom(), save = false) // loads the fonts

	// Two quick samples so the first frame already has CPU deltas.
	A.snap = sample(nil)
	time.sleep(250 * time.Millisecond)
	take_sample()
	logs_start() // journal follower runs on its own thread from launch, like the Electron app

	raylib_mouse_cb = glfwSetMouseButtonCallback(rl.GetWindowHandle(), latch_mouse)
	raylib_key_cb = glfwSetKeyCallback(rl.GetWindowHandle(), latch_key)
	rl.EnableEventWaiting() // only redraw on input, a sample tick, or new log lines
	thread.create_and_start(ticker, self_cleanup = true)
	thread.create_and_start(animator, self_cleanup = true)

	for !rl.WindowShouldClose() {
		// The Remotes constellation animates; everything else redraws only when something changes.
		// raylib's frame limiter busy-waits, so rather than SetTargetFPS the animator thread wakes
		// the event wait ~30x/s; between frames the app stays blocked instead of spinning.
		sync.atomic_store(&A.animating, A.tab == .Remotes && rl.IsWindowFocused() && !A.paused)
		if !A.paused && time.tick_since(A.last_sample) >= A.interval - 60 * time.Millisecond do take_sample()
		logs_pump()

		t0 := time.tick_now()
		rl.BeginDrawing()
		rl.BeginMode2D({zoom = ZOOM}) // pages draw in logical units; the camera scales them
		draw_frame()
		rl.EndMode2D()
		mouse_latch = {}
		key_latch = {}
		A.frame_ms = time.duration_milliseconds(time.tick_since(t0)) // CPU time to build the frame
		rl.EndDrawing() // blocks here until the next event (unless animating)
		free_all(context.temp_allocator)
	}
	sync.atomic_store(&quit, true)
	logs_stop()
	rl.CloseWindow()
}

ticker :: proc() {
	for !sync.atomic_load(&quit) {
		time.sleep(A.interval)
		glfwPostEmptyEvent()
	}
}

animator :: proc() {
	for !sync.atomic_load(&quit) {
		if sync.atomic_load(&A.animating) {
			time.sleep(33 * time.Millisecond)
			glfwPostEmptyEvent()
		} else {
			time.sleep(100 * time.Millisecond)
		}
	}
}

take_sample :: proc() {
	next := sample(A.snap)
	snapshot_free(A.snap)
	A.snap = next
	A.last_sample = time.tick_now()
	A.samples += 1

	clear(&A.index)
	for p, i in A.snap.procs do A.index[p.pid] = i

	mem_pct := 100 * f32(A.snap.mem_used) / f32(max(A.snap.mem_total, 1))
	if A.mem_hist[HIST - 1] == 0 do slice.fill(A.mem_hist[:], mem_pct) // no ramp from zero on launch
	copy(A.cpu_hist[:], A.cpu_hist[1:]); A.cpu_hist[HIST - 1] = A.snap.cpu_total
	copy(A.mem_hist[:], A.mem_hist[1:]); A.mem_hist[HIST - 1] = mem_pct

	for p in A.snap.procs {
		h, seen := A.proc_hist[p.pid]
		if !seen do slice.fill(h.rss[:], f32(p.rss)) // flat memory line rather than a ramp from zero
		copy(h.cpu[:], h.cpu[1:]); h.cpu[HIST - 1] = p.cpu
		copy(h.rss[:], h.rss[1:]); h.rss[HIST - 1] = f32(p.rss)
		A.proc_hist[p.pid] = h
	}
	dead := make([dynamic]int, context.temp_allocator)
	for pid in A.proc_hist do if pid not_in A.index do append(&dead, pid)
	for pid in dead do delete_key(&A.proc_hist, pid)
	procs_after_sample()

	// Socket scan reads every /proc/*/fd link (~10 ms); do it each tick only while it is on screen.
	if A.tab == .Remotes || A.samples % 4 == 1 do net_sample()
	overview_sample()
}

// ---------------------------------------------------------------- frame

draw_frame :: proc() {
	W, H := screen_w(), screen_h()
	rl.ClearBackground(BG)
	rl.SetMouseCursor(.DEFAULT)
	modal := M.open || A.confirm_pid != 0
	ui_live = !modal

	route_chars(modal)
	global_keys(modal)

	draw_rail({0, 0, RAIL_W, H}, !modal)
	area := rl.Rectangle{RAIL_W + PAD, 20, W - RAIL_W - PAD * 2, H - 20 - PAD}
	switch A.tab {
	case .Overview:  draw_overview(area, !modal)
	case .Processes: draw_processes(area, !modal)
	case .Remotes:   draw_remotes(area, !modal)
	case .Logs:      draw_logs(area, !modal)
	}

	if M.open do draw_menu()
	if A.confirm_pid != 0 do draw_confirm(W, H)
	draw_toast(W, H)
}

global_keys :: proc(modal: bool) {
	if A.confirm_pid != 0 {
		if hit(.ESCAPE) do A.confirm_pid = 0
		if hit(.ENTER) || hit(.KP_ENTER) do do_confirm()
		return
	}
	if hit(.ESCAPE) {
		if M.open do M.open = false
		else if focus_field != nil do field_blur()
		else {
			switch A.tab {
			case .Overview:  overview_escape()
			case .Processes: procs_escape()
			case .Remotes:   net_escape()
			case .Logs:      logs_escape()
			}
		}
		key_latch[int(rl.KeyboardKey.ESCAPE)] = 0
		return
	}
	if hit_ctrl(.EQUAL) || hit_ctrl(.KP_ADD) do zoom_step(+1)
	if hit_ctrl(.MINUS) || hit_ctrl(.KP_SUBTRACT) do zoom_step(-1)
	if hit_ctrl(.ZERO) || hit_ctrl(.KP_0) do set_zoom(1)
	if modal do return
	for t, i in ([4]rl.KeyboardKey{.ONE, .TWO, .THREE, .FOUR}) {
		if hit_ctrl(t) || (focus_field == nil && hit(t)) do go_tab(Tab(i))
	}
	if focus_field != nil do return
	if hit(.SLASH) || hit_ctrl(.F) {
		if f := page_field(); f != nil {
			field_focus(f)
			if hit(.SLASH) do f.swallow = '/' // the '/' char may arrive later via the input method
		}
		key_latch[int(rl.KeyboardKey.SLASH)] = 0
	}
	if hit(.SPACE) do A.paused = !A.paused
}

go_tab :: proc(t: Tab) {
	if focus_field != nil do field_blur()
	A.tab = t
	if t == .Remotes do net_sample() // fresh data the moment you look
}

page_field :: proc() -> ^Text_Field {
	switch A.tab {
	case .Overview:  return nil
	case .Processes: return &P.search
	case .Remotes:   return &N.search
	case .Logs:      return &L.search
	}
	return &P.search
}

// ---------------------------------------------------------------- sidebar

draw_rail :: proc(r: rl.Rectangle, live: bool) {
	rl.DrawRectangleRec(r, BG2)
	rl.DrawLineV({r.x + r.width, 0}, {r.x + r.width, r.height}, LINE_SOFT)
	mouse := rl.GetMousePosition()

	// brand
	logo := rl.Rectangle{20, 22, 38, 38}
	rl.DrawRectangleRounded(logo, 0.3, 8, CPU)
	rl.DrawRectangleGradientH(i32(logo.x + 8), i32(logo.y), i32(logo.width - 16), i32(logo.height), CPU, NET)
	text(F.semi_l, "RT", logo.x + (38 - measure(F.semi_l, "RT")) / 2, logo.y + 10, BG)
	text(F.semi_l, "Remote Tasks", 68, 22, TEXT)
	text(F.sans, fit(F.sans, fmt.tprintf("%s@%s", A.me, A.host), RAIL_W - 80), 68, 42, MUTED)

	// tabs
	y: f32 = 88
	labels := [Tab]string{.Overview = "Overview", .Processes = "Processes", .Remotes = "Remotes", .Logs = "Logs"}
	for t in Tab {
		tr := rl.Rectangle{14, y, RAIL_W - 28, 40}
		hot := live && rl.CheckCollisionPointRec(mouse, tr)
		active := A.tab == t
		if active {
			rl.DrawRectangleRounded(tr, 0.25, 8, PANEL)
			rl.DrawRectangleRoundedLinesEx(tr, 0.25, 8, 1, rl.Fade(CPU, 0.45))
		} else if hot {
			rl.DrawRectangleRounded(tr, 0.25, 8, rl.Fade(PANEL, 0.6))
		}
		col := TEXT if active || hot else MUTED
		tab_icon(t, tr.x + 14, tr.y + 13, CPU if active else col)
		text_mid(F.sans, labels[t], tr.x + 42, tr.y, tr.height, col)
		badge, hot_badge := tab_badge(t)
		if badge != "" {
			bw := measure(F.mono_s, badge) + 14
			br := rl.Rectangle{tr.x + tr.width - bw - 10, tr.y + 11, bw, 18}
			rl.DrawRectangleRounded(br, 1, 8, rl.Fade(DANGER, 0.22) if hot_badge else PANEL2)
			text_mid(F.mono_s, badge, br.x + 7, br.y, br.height, DANGER if hot_badge else MUTED)
		}
		if hot {
			rl.SetMouseCursor(.POINTING_HAND)
			if clicked(.LEFT) do go_tab(t)
		}
		y += 46
	}

	// current load
	gy := y + 14
	rl.DrawLineV({20, gy}, {RAIL_W - 20, gy}, LINE_SOFT)
	section_title("Currently", 20, gy + 12)
	threads := max(O.threads, 1)
	busy := A.snap.cpu_total / 100 * f32(threads)
	gauge({RAIL_W * 0.28, gy + 70}, A.snap.cpu_total / 100, fmt.tprintf("%.0f%%", A.snap.cpu_total), "CPU",
		fmt.tprintf("%.1f/%d", busy, threads) if busy < 9.95 else fmt.tprintf("%.0f/%d", busy, threads), "threads busy", CPU)
	gb :: proc(b: u64) -> f64 { return f64(b) / (1 << 30) }
	gauge({RAIL_W * 0.72, gy + 70}, f32(A.snap.mem_used) / f32(max(A.snap.mem_total, 1)),
		fmt.tprintf("%.0f%%", 100 * f64(A.snap.mem_used) / f64(max(A.snap.mem_total, 1))), "MEMORY",
		fmt.tprintf("%.1f/%.1f", gb(A.snap.mem_used), gb(A.snap.mem_total)), "GB used", MEM)

	// footer: refresh rate, text size, pause, status
	by := r.height - 156
	rl.DrawLineV({20, by}, {RAIL_W - 20, by}, LINE_SOFT)
	ry := by + 14
	text_mid(F.sans, "Refresh", 20, ry, 26, MUTED)
	switch stepper({RAIL_W - 20 - 108, ry, 108, 26}, fmt.tprintf("%.1fs", time.duration_seconds(A.interval))) {
	case -1, 1:
		d := stepper_dir
		for v, i in INTERVALS do if v == A.interval { A.interval = INTERVALS[clamp(i + d, 0, len(INTERVALS) - 1)]; break }
	}
	zy := ry + 34
	text_mid(F.sans, "Text size", 20, zy, 26, MUTED)
	switch stepper({RAIL_W - 20 - 108, zy, 108, 26}, fmt.tprintf("%.0f%%", ZOOM * 100)) {
	case -1, 1: zoom_step(stepper_dir)
	case 2:     set_zoom(1) // click the value to reset
	}
	py := zy + 42
	pause_button({20, py, RAIL_W - 40, 34})
	sy := py + 48
	text_mid(F.mono_s, fmt.tprintf("up %s", fmt_uptime()), 20, sy, 16, DIM)
	text_right(F.mono_s, fmt.tprintf("%.1f ms/frame", A.frame_ms), RAIL_W - 20, sy, 16, DIM)
}

// Compact [− value +] control. Returns -1 / +1 for the buttons (also left in `stepper_dir`),
// 2 when the value itself is clicked, 0 otherwise.
stepper_dir: int
stepper :: proc(r: rl.Rectangle, value: string) -> int {
	rl.DrawRectangleRounded(r, 0.35, 6, PANEL)
	rl.DrawRectangleRoundedLinesEx(r, 0.35, 6, 1, LINE)
	seg := r.height + 2
	parts := [3]rl.Rectangle{{r.x, r.y, seg, r.height}, {r.x + seg, r.y, r.width - seg * 2, r.height}, {r.x + r.width - seg, r.y, seg, r.height}}
	rl.DrawLineV({parts[1].x, r.y + 5}, {parts[1].x, r.y + r.height - 5}, LINE_SOFT)
	rl.DrawLineV({parts[2].x, r.y + 5}, {parts[2].x, r.y + r.height - 5}, LINE_SOFT)
	mouse := rl.GetMousePosition()
	result := 0
	codes := [3]int{-1, 2, 1}
	for p, i in parts {
		hot := ui_live && rl.CheckCollisionPointRec(mouse, p)
		if hot {
			rl.SetMouseCursor(.POINTING_HAND)
			if i != 1 do rl.DrawRectangleRounded({p.x + 2, p.y + 2, p.width - 4, p.height - 4}, 0.3, 4, PANEL2)
			if clicked(.LEFT) do result = codes[i]
		}
		cx, cy := p.x + p.width / 2, p.y + p.height / 2
		col := TEXT if hot else MUTED
		switch i {
		case 0: rl.DrawRectangleRec({cx - 5, cy - 0.75, 10, 1.5}, col)
		case 2: rl.DrawRectangleRec({cx - 5, cy - 0.75, 10, 1.5}, col); rl.DrawRectangleRec({cx - 0.75, cy - 5, 1.5, 10}, col)
		case 1: text_mid(F.mono, value, cx - measure(F.mono, value) / 2, p.y, p.height, TEXT)
		}
	}
	if result == -1 || result == 1 do stepper_dir = result
	return result
}

pause_button :: proc(r: rl.Rectangle) {
	hot := ui_live && rl.CheckCollisionPointRec(rl.GetMousePosition(), r)
	accent := AMBER if A.paused else CPU
	bg := rl.Fade(AMBER, 0.16 if hot else 0.1) if A.paused else (PANEL2 if hot else PANEL)
	rl.DrawRectangleRounded(r, 8 / r.height, 6, bg)
	rl.DrawRectangleRoundedLinesEx(r, 8 / r.height, 6, 1, rl.Fade(AMBER, 0.6) if A.paused else LINE)
	ix, cy := r.x + 16, r.y + r.height / 2
	if A.paused {
		rl.DrawTriangle({ix, cy - 6}, {ix, cy + 6}, {ix + 10, cy}, accent)
	} else {
		rl.DrawRectangleRounded({ix, cy - 6, 3.5, 12}, 0.5, 4, accent)
		rl.DrawRectangleRounded({ix + 6.5, cy - 6, 3.5, 12}, 0.5, 4, accent)
	}
	text_mid(F.sans, "Resume updates" if A.paused else "Pause updates", ix + 22, r.y, r.height, TEXT)
	text_right(F.mono_s, "Space", r.x + r.width - 12, r.y, r.height, DIM)
	if hot {
		rl.SetMouseCursor(.POINTING_HAND)
		if clicked(.LEFT) do A.paused = !A.paused
	}
}

tab_badge :: proc(t: Tab) -> (string, bool) {
	switch t {
	case .Overview:  return overview_badge()
	case .Processes: return fmt.tprintf("%d", len(A.snap.procs)), false
	case .Remotes:   return fmt.tprintf("%d", N.n_listen), false
	case .Logs:      e := logs_recent_errors(); return fmt.tprintf("%d", e), e > 0
	}
	return "", false
}

// Minimal line icons, drawn so there's no icon font to ship.
tab_icon :: proc(t: Tab, x, y: f32, c: rl.Color) {
	switch t {
	case .Overview:
		for i in 0 ..< 4 do rl.DrawRectangleRounded({x + f32(i % 2) * 9, y + f32(i / 2) * 9 - 1, 7, 7}, 0.3, 4, c)
	case .Processes:
		for i in 0 ..< 3 {
			yy := y + f32(i) * 6
			rl.DrawRectangleRec({x, yy, 3, 3}, c)
			rl.DrawRectangleRec({x + 6, yy + 0.5, 10, 2}, c)
		}
	case .Remotes:
		a, b, d := rl.Vector2{x + 2, y + 13}, rl.Vector2{x + 8, y + 2}, rl.Vector2{x + 15, y + 11}
		rl.DrawLineEx(a, b, 1.5, c); rl.DrawLineEx(b, d, 1.5, c); rl.DrawLineEx(a, d, 1.5, c)
		for v in ([3]rl.Vector2{a, b, d}) do rl.DrawCircleV(v, 2.6, c)
	case .Logs:
		rl.DrawRectangleRoundedLinesEx({x + 1, y - 1, 14, 17}, 0.25, 4, 1.5, c)
		for i in 0 ..< 3 do rl.DrawRectangleRec({x + 4, y + 3 + f32(i) * 4, 8 - f32(i % 2) * 3, 1.5}, c)
	}
}

// Ring gauge with the percentage inside, then a label, an "x/y" amount and its unit underneath.
gauge :: proc(c: rl.Vector2, frac: f32, value, label, amount, unit: string, col: rl.Color) {
	rl.DrawRing(c, 25, 29, 0, 360, 48, LINE_SOFT)
	rl.DrawRing(c, 25, 29, -90, -90 + 360 * clamp(frac, 0, 1), 48, col)
	text(F.semi_l, value, c.x - measure(F.semi_l, value) / 2, c.y - 9, TEXT)
	text(F.mono_s, label, c.x - measure(F.mono_s, label) / 2, c.y + 36, col)
	text(F.mono, amount, c.x - measure(F.mono, amount) / 2, c.y + 52, TEXT)
	text(F.mono_s, unit, c.x - measure(F.mono_s, unit) / 2, c.y + 68, DIM)
}

// ---------------------------------------------------------------- fonts & text

load_fonts :: proc() {
	for f in ([]rl.Font{F.sans, F.semi, F.semi_l, F.title, F.mono, F.mono_s}) {
		if f.texture.id != 0 && f.texture.id != rl.GetFontDefault().texture.id do rl.UnloadFont(f)
	}
	SANS  :: []cstring{"/usr/share/fonts/opentype/fira/FiraSans-Regular.otf", "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"}
	SEMI  :: []cstring{"/usr/share/fonts/opentype/fira/FiraSans-SemiBold.otf", "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"}
	MONO  :: []cstring{"/usr/share/fonts/opentype/fira/FiraMono-Regular.otf", "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf"}
	F.sans   = load_font(SANS, 13)
	F.semi   = load_font(SEMI, 12)
	F.semi_l = load_font(SEMI, 16)
	F.title  = load_font(SEMI, 26)
	F.mono   = load_font(MONO, 12)
	F.mono_s = load_font(MONO, 11)
}

load_font :: proc(paths: []cstring, px: f32) -> rl.Font {
	cps := make([dynamic]rune, context.temp_allocator)
	for r in rune(32) ..= rune(126) do append(&cps, r)
	for r in rune(0xA0) ..= rune(0xFF) do append(&cps, r) // Latin-1 (common in log lines)
	for r in "…·≥✕—–−‘’“”•→←↑↓" do append(&cps, r)
	for p in paths {
		if !rl.FileExists(p) do continue
		f := rl.LoadFontEx(p, i32(px * SCALE * ZOOM + 0.5), raw_data(cps), i32(len(cps)))
		if f.texture.id == 0 do continue
		rl.SetTextureFilter(f.texture, .BILINEAR)
		return f
	}
	return rl.GetFontDefault()
}

// Fonts are rasterised at physical size (DPI × zoom) and drawn at logical size, so they stay 1:1 with the screen.
fsize :: #force_inline proc(f: rl.Font) -> f32 { return f32(f.baseSize) / (SCALE * ZOOM) }
snap_px :: #force_inline proc(v: f32) -> f32 { return f32(int(v * SCALE * ZOOM + 0.5)) / (SCALE * ZOOM) }
screen_w :: proc() -> f32 { return f32(rl.GetScreenWidth()) / ZOOM }
screen_h :: proc() -> f32 { return f32(rl.GetScreenHeight()) / ZOOM }

// Scissor takes window coordinates (raylib applies the DPI scale itself), so only the zoom is ours to apply.
scissor :: proc(r: rl.Rectangle) {
	rl.BeginScissorMode(i32(r.x * ZOOM), i32(r.y * ZOOM), i32(r.width * ZOOM + 0.5), i32(r.height * ZOOM + 0.5))
}

// ---------------------------------------------------------------- zoom

zoom_step :: proc(dir: int) {
	i := 0
	for z, k in ZOOMS do if abs(z - ZOOM) < 0.01 { i = k; break }
	set_zoom(ZOOMS[clamp(i + dir, 0, len(ZOOMS) - 1)])
}

set_zoom :: proc(z: f32, save := true) {
	// Cap it so the smallest logical layout still fits on this monitor.
	m := rl.GetCurrentMonitor()
	mw, mh := f32(rl.GetMonitorWidth(m)), f32(rl.GetMonitorHeight(m))
	cap: f32 = min(mw / MIN_W, (mh - 60) / MIN_H) if mw > 0 && mh > 0 else 2
	nz := clamp(z, ZOOMS[0], max(min(cap, ZOOMS[len(ZOOMS) - 1]), 1))
	if abs(nz - ZOOM) < 0.001 && F.sans.texture.id != 0 do return
	ZOOM = nz
	rl.SetWindowMinSize(i32(MIN_W * ZOOM), i32(MIN_H * ZOOM))
	w, h := rl.GetScreenWidth(), rl.GetScreenHeight()
	if f32(w) < MIN_W * ZOOM || f32(h) < MIN_H * ZOOM {
		rl.SetWindowSize(max(w, i32(MIN_W * ZOOM)), max(h, i32(MIN_H * ZOOM)))
	}
	rl.SetMouseScale(1 / ZOOM, 1 / ZOOM) // GetMousePosition then reports logical coordinates
	load_fonts()
	if save do save_zoom()
	if z != nz && save do show_toast(fmt.tprintf("Text size %.0f%% is the largest that fits this screen", nz * 100), false)
}

settings_path :: proc() -> string {
	dir, err := os.user_config_dir(context.temp_allocator)
	if err != nil do return ""
	return fmt.tprintf("%s/remote-tasks/odin.conf", dir)
}

load_zoom :: proc() -> f32 {
	path := settings_path()
	if path == "" do return 1
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return 1
	for line in strings.split_lines(string(data), context.temp_allocator) {
		if !strings.has_prefix(line, "zoom=") do continue
		if z, ok := strconv.parse_f32(strings.trim_space(line[len("zoom="):])); ok do return z
	}
	return 1
}

save_zoom :: proc() {
	path := settings_path()
	if path == "" do return
	dir := path[:strings.last_index_byte(path, '/')]
	_ = os.make_directory_all(dir)
	_ = os.write_entire_file(path, fmt.tprintf("zoom=%.2f\n", ZOOM))
}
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
// Right-aligned at x.
text_right :: proc(f: rl.Font, s: string, x, y, h: f32, c: rl.Color) {
	text_mid(f, s, x - measure(f, s), y, h, c)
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

// Page heading + subtitle at the top-left of a page.
page_head :: proc(area: rl.Rectangle, title, sub: string) {
	text(F.title, title, area.x, area.y, TEXT)
	text(F.sans, fit(F.sans, sub, area.width - 420), area.x, area.y + 34, MUTED)
}

// ---------------------------------------------------------------- shared widgets

card :: proc(r: rl.Rectangle) {
	rl.DrawRectangleRounded(r, 12 / min(r.width, r.height), 8, PANEL)
	rl.DrawRectangleRoundedLinesEx(r, 12 / min(r.width, r.height), 8, 1, LINE_SOFT)
}

chart :: proc(r: rl.Rectangle, title, value: string, data: []f32, col: rl.Color) {
	card(r)
	text(F.mono_s, title, r.x + 14, r.y + 12, MUTED)
	text(F.semi, value, r.x + r.width - 14 - measure(F.semi, value), r.y + 11, TEXT)
	plot := rl.Rectangle{r.x + 14, r.y + 34, r.width - 28, r.height - 46}
	rl.DrawLineV({plot.x, plot.y + plot.height}, {plot.x + plot.width, plot.y + plot.height}, LINE_SOFT)
	area(plot, data, 100, col)
}

// Big number card (Remotes stats).
stat_card :: proc(r: rl.Rectangle, label, value, hint: string, accent: rl.Color) {
	card(r)
	rl.DrawRectangleRounded({r.x, r.y + 14, 3, r.height - 28}, 1, 4, accent)
	text(F.mono_s, strings.to_upper(label, context.temp_allocator), r.x + 18, r.y + 14, MUTED)
	text(F.title, value, r.x + 18, r.y + 32, TEXT)
	text(F.sans, fit(F.sans, hint, r.width - 36), r.x + 18, r.y + r.height - 26, DIM)
}

// While a menu or dialog is open, controls still draw but don't react (`ui_live` is false).
ui_live: bool

button :: proc(r: rl.Rectangle, label: string, danger: bool) -> bool {
	hot := ui_live && rl.CheckCollisionPointRec(rl.GetMousePosition(), r)
	base := rl.Fade(DANGER, 0.22 if hot else 0.14) if danger else (PANEL2 if hot else PANEL)
	rl.DrawRectangleRounded(r, 8 / r.height, 6, base)
	rl.DrawRectangleRoundedLinesEx(r, 8 / r.height, 6, 1, rl.Fade(DANGER, 0.5) if danger else LINE)
	text_mid(F.sans, label, r.x + (r.width - measure(F.sans, label)) / 2, r.y, r.height, TEXT)
	if hot do rl.SetMouseCursor(.POINTING_HAND)
	return hot && clicked(.LEFT)
}

// Switch styled like the CSS .toggle. Returns the clickable width via `w_out`.
toggle :: proc(r: rl.Rectangle, label: string, on: bool) -> bool {
	w := 30 + 8 + measure(F.sans, label)
	hit_r := rl.Rectangle{r.x, r.y, w, r.height}
	track := rl.Rectangle{r.x, r.y + (r.height - 17) / 2, 30, 17}
	rl.DrawRectangleRounded(track, 1, 8, CPU if on else LINE)
	rl.DrawCircleV({track.x + (21.5 if on else 8.5), track.y + 8.5}, 6.5, TEXT)
	text_mid(F.sans, label, r.x + 38, r.y, r.height, MUTED)
	hot := ui_live && rl.CheckCollisionPointRec(rl.GetMousePosition(), hit_r)
	if hot do rl.SetMouseCursor(.POINTING_HAND)
	return hot && clicked(.LEFT)
}
toggle_w :: proc(label: string) -> f32 { return 38 + measure(F.sans, label) }

// Segmented chip group. Returns the clicked index (or -1); `w_out` is the group's width.
chips :: proc(x, y: f32, labels: []string, active: int, live: bool) -> (picked: int, w_out: f32) {
	picked = -1
	ws := make([]f32, len(labels), context.temp_allocator)
	total: f32 = 6
	for l, i in labels { ws[i] = measure(F.sans, l) + 22; total += ws[i] + 2 }
	g := rl.Rectangle{x, y, total, 30}
	rl.DrawRectangleRounded(g, 11 / 30.0, 8, BG2)
	rl.DrawRectangleRoundedLinesEx(g, 11 / 30.0, 8, 1, LINE_SOFT)
	cx := x + 3
	mouse := rl.GetMousePosition()
	for l, i in labels {
		cr := rl.Rectangle{cx, y + 3, ws[i], 24}
		hot := live && rl.CheckCollisionPointRec(mouse, cr)
		if i == active {
			rl.DrawRectangleRounded(cr, 8 / 24.0, 6, PANEL2)
			rl.DrawRectangleRoundedLinesEx(cr, 8 / 24.0, 6, 1, LINE)
		}
		text_mid(F.sans, l, cr.x + 11, cr.y, cr.height, TEXT if i == active || hot else MUTED)
		if hot {
			rl.SetMouseCursor(.POINTING_HAND)
			if clicked(.LEFT) do picked = i
		}
		cx += ws[i] + 2
	}
	return picked, total
}

// Small pill with a ✕ (active filter). Returns true when clicked.
pill :: proc(x, y: f32, label: string, col: rl.Color, live: bool) -> (clicked_it: bool, w: f32) {
	w = measure(F.sans, label) + 34
	r := rl.Rectangle{x, y + 2, w, 26}
	hot := live && rl.CheckCollisionPointRec(rl.GetMousePosition(), r)
	rl.DrawRectangleRounded(r, 1, 8, rl.Fade(col, 0.22 if hot else 0.14))
	rl.DrawRectangleRoundedLinesEx(r, 1, 8, 1, rl.Fade(col, 0.45))
	text_mid(F.sans, label, r.x + 11, r.y, r.height, TEXT)
	text_mid(F.sans, "✕", r.x + w - 19, r.y, r.height, TEXT if hot else MUTED)
	if hot do rl.SetMouseCursor(.POINTING_HAND)
	return hot && clicked(.LEFT), w
}

// Vertical scrollbar for a list; handles dragging. Returns the new scroll.
scrollbar :: proc(track: rl.Rectangle, scroll, content, view: f32, drag: ^bool, grab: ^f32, live: bool) -> f32 {
	max_scroll := content - view
	if max_scroll <= 0 do return 0
	s := scroll
	mouse := rl.GetMousePosition()
	th := max(track.height * view / content, 30)
	ty := track.y + (track.height - th) * s / max_scroll
	thumb := rl.Rectangle{track.x, ty, track.width, th}
	over := live && rl.CheckCollisionPointRec(mouse, {track.x - 4, track.y, track.width + 8, track.height})
	if over && clicked(.LEFT) {
		drag^ = true
		grab^ = mouse.y - ty if rl.CheckCollisionPointRec(mouse, {thumb.x - 4, thumb.y, thumb.width + 8, thumb.height}) else th / 2
	}
	if drag^ {
		if !rl.IsMouseButtonDown(.LEFT) do drag^ = false
		else do s = clamp((mouse.y - grab^ - track.y) / (track.height - th) * max_scroll, 0, max_scroll)
		ty = track.y + (track.height - th) * s / max_scroll
	}
	rl.DrawRectangleRounded({track.x, ty, track.width, th}, 1, 6, DIM if over || drag^ else LINE)
	return s
}

// Sortable header cell. Returns true when clicked.
head_cell :: proc(r: rl.Rectangle, title: string, active, desc, right, live: bool) -> bool {
	mouse := rl.GetMousePosition()
	hot := live && rl.CheckCollisionPointRec(mouse, r)
	color := CPU if active else (TEXT if hot else MUTED)
	tw := measure(F.mono_s, title)
	tx := r.x + 8 if !right else r.x + r.width - 8 - tw - (10 if active else 0)
	text_mid(F.mono_s, title, tx, r.y, r.height, color)
	if active {
		ax, ay := tx + tw + 5, r.y + r.height / 2
		if desc do rl.DrawTriangle({ax, ay - 2}, {ax + 3, ay + 3}, {ax + 6, ay - 2}, CPU)
		else do rl.DrawTriangle({ax + 3, ay - 3}, {ax, ay + 2}, {ax + 6, ay + 2}, CPU)
	}
	if hot do rl.SetMouseCursor(.POINTING_HAND)
	return hot && clicked(.LEFT)
}

// ---------------------------------------------------------------- text fields

// One per page. Only one is focused at a time (`focus_field`).
Text_Field :: struct {
	buf:     [256]u8,
	n:       int,
	swallow: rune, // the '/' that focused the field, if the input method delivers it late
}

focus_field: ^Text_Field
blurred_field: ^Text_Field
blur_at: time.Tick

field_text :: proc(f: ^Text_Field) -> string { return string(f.buf[:f.n]) }
field_set :: proc(f: ^Text_Field, s: string) { f.n = copy(f.buf[:], s) }
field_focus :: proc(f: ^Text_Field) { focus_field = f; f.swallow = 0 }
field_blur :: proc() {
	if focus_field == nil do return
	blurred_field, blur_at = focus_field, time.tick_now()
	focus_field = nil
}

// Routes typed characters once per frame, before key handling, so an Esc in the same poll
// doesn't discard what was typed. With an input method (ibus) chars trail their key events by a
// keystroke or two, so for a short sliding window after blur they still go to the field just left.
route_chars :: proc(modal: bool) {
	for ch := rl.GetCharPressed(); ch != 0; ch = rl.GetCharPressed() {
		if focus_field != nil && !modal {
			field_insert(focus_field, ch)
		} else if blurred_field != nil && time.tick_since(blur_at) < 400 * time.Millisecond {
			field_insert(blurred_field, ch)
			blur_at = time.tick_now()
		}
	}
}

field_insert :: proc(f: ^Text_Field, ch: rune) {
	if ch < ' ' do return
	if f.swallow != 0 {
		was := f.swallow
		f.swallow = 0
		if ch == was do return
	}
	b, n := utf8.encode_rune(ch)
	if f.n + n > len(f.buf) do return
	copy(f.buf[f.n:], b[:n])
	f.n += n
}

// Draws the field, handles click-to-focus, editing keys. Returns true when Enter was pressed in it.
field_draw :: proc(f: ^Text_Field, r: rl.Rectangle, placeholder: string, live: bool) -> (submitted: bool) {
	mouse := rl.GetMousePosition()
	inside := rl.CheckCollisionPointRec(mouse, r)
	if live && clicked(.LEFT) {
		if inside do field_focus(f)
		else if focus_field == f do field_blur()
	}
	if live && inside do rl.SetMouseCursor(.IBEAM)
	focused := focus_field == f && live
	if focused {
		if hit_rep(.BACKSPACE) {
			if hit_ctrl(.BACKSPACE) {
				for f.n > 0 && f.buf[f.n - 1] == ' ' do f.n -= 1
				for f.n > 0 && f.buf[f.n - 1] != ' ' do f.n -= 1
			} else {
				for f.n > 0 {
					f.n -= 1
					if f.buf[f.n] & 0xC0 != 0x80 do break // whole UTF-8 char
				}
			}
		}
		if hit_ctrl(.U) do f.n = 0
		if hit_ctrl(.V) {
			if clip := rl.GetClipboardText(); clip != nil do for ch in string(clip) do field_insert(f, ch)
		}
		submitted = hit(.ENTER) || hit(.KP_ENTER)
	}
	rl.DrawRectangleRounded(r, 10 / r.height, 6, BG2 if focused else PANEL)
	rl.DrawRectangleRoundedLinesEx(r, 10 / r.height, 6, 1, CPU if focused else LINE)
	// magnifier
	mx, my := r.x + 18, r.y + r.height / 2 - 1
	rl.DrawRing({mx, my}, 4.5, 6, 0, 360, 24, DIM)
	rl.DrawLineEx({mx + 4.5, my + 4.5}, {mx + 8, my + 8}, 1.6, DIM)
	tx := r.x + 34
	s := field_text(f)
	if s == "" && !focused {
		text_mid(F.sans, fit(F.sans, placeholder, r.width - 48), tx, r.y, r.height, DIM)
		return
	}
	avail := r.width - 48 - 30
	vis := s
	for len(vis) > 0 && measure(F.sans, vis) > avail {
		_, n := utf8.decode_rune_in_string(vis)
		vis = vis[n:]
	}
	text_mid(F.sans, vis, tx, r.y, r.height, TEXT)
	if focused do rl.DrawRectangleRec({tx + measure(F.sans, vis) + 1, r.y + 10, 1.5, r.height - 20}, CPU)
	if s != "" {
		xr := rl.Rectangle{r.x + r.width - 30, r.y + (r.height - 20) / 2, 20, 20}
		hot := live && rl.CheckCollisionPointRec(mouse, xr)
		text_mid(F.sans, "✕", xr.x + 4, xr.y, xr.height, TEXT if hot else DIM)
		if hot {
			rl.SetMouseCursor(.POINTING_HAND)
			if clicked(.LEFT) { f.n = 0; submitted = false }
		}
	}
	return
}

// ---------------------------------------------------------------- context menu

Menu_Act :: enum {
	None, Copy, Proc_Details, Show_Process, Suspend, Resume, End, Kill,
	Net_Filter, Log_Source, Log_Nearby, Log_Pid,
}

Menu_Entry :: struct {
	label:    string,
	act:      Menu_Act,
	s:        string,
	n:        int,
	danger:   bool,
	disabled: bool,
	sep:      bool, // separator line above this entry
}

Menu :: struct {
	open, fresh: bool,
	pos:         rl.Vector2,
	title:       string,
	items:       [dynamic]Menu_Entry,
	arena:       virtual.Arena,
}

M: Menu

menu_begin :: proc(title: string) {
	virtual.arena_destroy(&M.arena)
	_ = virtual.arena_init_growing(&M.arena)
	a := virtual.arena_allocator(&M.arena)
	M.items = make([dynamic]Menu_Entry, a)
	M.title = strings.clone(title, a)
	M.open, M.fresh = true, true
	M.pos = rl.GetMousePosition()
}

menu_add :: proc(label: string, act: Menu_Act, s := "", n := 0, danger := false, disabled := false, sep := false) {
	a := virtual.arena_allocator(&M.arena)
	append(&M.items, Menu_Entry{strings.clone(label, a), act, strings.clone(s, a), n, danger, disabled, sep})
}

// Standard actions for a process; every page's menu ends with these.
menu_add_proc_actions :: proc(pid: int, sep := true) {
	p, ok := proc_by_pid(pid)
	menu_add("Suspend" if !ok || p.state != 'T' else "Resume", .Suspend if !ok || p.state != 'T' else .Resume, n = pid, disabled = !ok, sep = sep)
	menu_add("End process", .End, n = pid, danger = true, disabled = !ok)
	menu_add("Force kill", .Kill, n = pid, danger = true, disabled = !ok)
}

draw_menu :: proc() {
	w: f32 = 0
	for e in M.items do w = max(w, measure(F.sans, e.label) + 34)
	w = clamp(max(w, measure(F.semi, M.title) + 30), 200, 380)
	head: f32 = 30
	seps: f32 = 0
	for e in M.items do if e.sep do seps += 9
	h := head + f32(len(M.items)) * 30 + seps + 8
	x := min(M.pos.x, screen_w() - w - 8)
	y := min(M.pos.y, screen_h() - h - 8)
	r := rl.Rectangle{x, y, w, h}
	rl.DrawRectangleRounded({r.x + 2, r.y + 6, r.width, r.height}, 0.06, 8, rl.Fade(rl.BLACK, 0.4))
	rl.DrawRectangleRounded(r, 0.06, 8, PANEL2)
	rl.DrawRectangleRoundedLinesEx(r, 0.06, 8, 1, LINE)
	text_mid(F.semi, fit(F.semi, M.title, w - 24), x + 12, y + 2, head, MUTED)
	mouse := rl.GetMousePosition()
	iy := y + head
	for e in M.items {
		if e.sep {
			rl.DrawLineV({x + 10, iy + 4}, {x + w - 10, iy + 4}, LINE)
			iy += 9
		}
		ir := rl.Rectangle{x + 4, iy, w - 8, 28}
		hot := !e.disabled && rl.CheckCollisionPointRec(mouse, ir)
		if hot do rl.DrawRectangleRounded(ir, 0.25, 6, rl.Fade(DANGER, 0.15) if e.danger else LINE_SOFT)
		col := DIM if e.disabled else (DANGER if e.danger else TEXT)
		text_mid(F.sans, fit(F.sans, e.label, w - 28), ir.x + 10, ir.y, ir.height, col)
		if hot do rl.SetMouseCursor(.POINTING_HAND)
		if hot && clicked(.LEFT) {
			M.open = false
			menu_run(e)
			return
		}
		iy += 30
	}
	if (clicked(.LEFT) || clicked(.RIGHT)) && !rl.CheckCollisionPointRec(mouse, r) && !M.fresh {
		M.open = false
	}
	M.fresh = false
}

menu_run :: proc(e: Menu_Entry) {
	switch e.act {
	case .None:
	case .Copy:
		rl.SetClipboardText(cstr(e.s))
		show_toast(fmt.tprintf("Copied %s", strings.trim_prefix(e.label, "Copy ")), false)
	case .Proc_Details: select_pid(e.n)
	case .Show_Process: show_process(e.n)
	case .Suspend:      signal(e.n, .SIGSTOP)
	case .Resume:       signal(e.n, .SIGCONT)
	case .End:          ask(e.n, .SIGTERM)
	case .Kill:         ask(e.n, .SIGKILL)
	case .Net_Filter:   go_tab(.Remotes); field_set(&N.search, e.s)
	case .Log_Source:   go_tab(.Logs); logs_set_source(e.s)
	case .Log_Nearby:   logs_show_nearby(u64(e.n))
	case .Log_Pid:      go_tab(.Logs); field_set(&L.search, e.s)
	}
}

// ---------------------------------------------------------------- confirm, toast, signals

ask :: proc(pid: int, sig: linux.Signal) {
	if pid == own_pid() { show_toast("That's Remote Tasks itself", true); return }
	if pid <= 1 { show_toast(fmt.tprintf("Refusing to signal PID %d", pid), true); return }
	A.confirm_pid, A.confirm_sig = pid, sig
}

do_confirm :: proc() {
	signal(A.confirm_pid, A.confirm_sig)
	A.confirm_pid = 0
}

signal :: proc(pid: int, sig: linux.Signal) {
	p, _ := proc_by_pid(pid)
	if pid == own_pid() || pid <= 1 { show_toast("Refusing to signal that process", true); return }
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
	ui_live = true // the dialog's own buttons are live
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
	r := rl.Rectangle{RAIL_W + (W - RAIL_W - w) / 2, H - 64, w, 36}
	rl.DrawRectangleRounded(r, 0.4, 8, PANEL2)
	rl.DrawRectangleRoundedLinesEx(r, 0.4, 8, 1, DANGER if A.toast_bad else OK)
	text_mid(F.sans, msg, r.x + 16, r.y, r.height, TEXT)
}

// ---------------------------------------------------------------- helpers

proc_by_pid :: proc(pid: int) -> (Proc, bool) {
	i, ok := A.index[pid]
	if !ok do return {}, false
	return A.snap.procs[i], true
}

proc_name :: proc(pid: int) -> string {
	if p, ok := proc_by_pid(pid); ok do return p.name
	return fmt.tprintf("PID %d", pid)
}

own_pid :: proc() -> int {
	@(static) pid: int
	if pid == 0 do pid = int(linux.getpid())
	return pid
}

hostname :: proc() -> string {
	buf: [256]u8
	s, ok := read_small("/proc/sys/kernel/hostname", buf[:])
	return strings.clone(strings.trim_space(s)) if ok else "localhost"
}

fmt_uptime :: proc() -> string {
	buf: [128]u8
	s, _ := read_small("/proc/uptime", buf[:])
	f := strings.fields(s, context.temp_allocator)
	if len(f) == 0 do return "?"
	secs := 0
	for c in f[0] { if c == '.' do break; secs = secs * 10 + int(c - '0') }
	switch {
	case secs < 3600:  return fmt.tprintf("%dm", secs / 60)
	case secs < 86400: return fmt.tprintf("%dh %dm", secs / 3600, secs % 3600 / 60)
	}
	return fmt.tprintf("%dd %dh", secs / 86400, secs % 86400 / 3600)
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

avatar :: proc(x, y, size: f32, name: string) {
	r := rl.Rectangle{x, y, size, size}
	rl.DrawRectangleRounded(r, 0.35, 6, avatar_color(name))
	initial := strings.to_upper(name[:1] if len(name) > 0 else "?", context.temp_allocator)
	text(F.semi, initial, x + (size - measure(F.semi, initial)) / 2, y + (size - fsize(F.semi)) / 2, BG)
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

// Case-insensitive "all terms present" check against an already-lowercased haystack.
match_terms :: proc(hay: string, terms: []string) -> bool {
	for t in terms do if !strings.contains(hay, t) do return false
	return true
}
