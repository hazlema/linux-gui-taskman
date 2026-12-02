package remote_tasks

// Overview page: a grid of monitor cards (system info, CPU, memory, GPUs, temperatures, drives,
// disk activity, network). Each monitor is one entry in MONITORS; to add one, write a sample proc
// (called every refresh tick, keep it cheap), a draw proc that fills the rectangle it's given, and a
// preferred height, then append it. Cards are laid out masonry-style in 2 or 3 columns, in list order.

import "core:dynlib"
import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import "core:thread"
import "core:time"
import os "core:os"
import rl "vendor:raylib"

Monitor :: struct {
	span:   int,                                   // columns wanted (clamped to the grid)
	count:  proc() -> int,                         // cards this monitor draws (nil = 1; 0 hides it)
	height: proc(i: int) -> f32,                   // preferred height of card i
	draw:   proc(r: rl.Rectangle, i: int, live: bool),
	sample: proc(dt: f32),                         // nil = nothing to sample
}

MONITORS := [?]Monitor{
	{span = 2, height = cpu_height,    draw = draw_cpu_card,    sample = cpu_sample},
	{span = 1, height = sys_height,    draw = draw_sys_card},
	{span = 1, height = mem_height,    draw = draw_mem_card,    sample = mem_sample},
	{span = 1, height = gpu_height,    draw = draw_gpu_card,    sample = gpu_sample, count = gpu_count},
	{span = 1, height = temps_height,  draw = draw_temps_card,  sample = temps_sample, count = temps_count},
	{span = 1, height = drives_height, draw = draw_drives_card, sample = drives_sample, count = drives_count},
	{span = 1, height = io_height,     draw = draw_io_card,     sample = io_sample},
	{span = 1, height = net_height,    draw = draw_netio_card,  sample = netio_sample},
}

CORES_MAX :: 256

Temp_Sensor :: struct {
	group, label, path: string,
	rank:               int, // sort order: CPU, GPU, NVMe, RAM, everything else
	c, high, crit:      f32,
	gpu:                int, // >0: reading comes from gpus[gpu-1] (NVIDIA via NVML) rather than a file
}

Fan_Sensor :: struct { label, path: string, rpm, max: f32 }

Drive :: struct {
	mount, dev, fs: string,
	total, used, avail: u64,
}

Iface :: struct {
	name:             string,
	physical, up:     bool,
	prev_rx, prev_tx: u64,
	rx, tx:           f32, // bytes/s
	seen:             bool,
}

Gpu :: struct {
	name, kind, dir: string, // kind: "amdgpu" | "nvidia"; dir = sysfs device dir (amdgpu)
	hwmon:           string,
	nv:              rawptr,
	busy:            f32,
	vram_used, vram_total: u64,
	temp, power, fan: f32,
	has_temp, has_power, has_fan: bool,
	hist:            [HIST]f32,
}

Overview :: struct {
	// static, read once
	os_name, kernel, arch, cpu_model, board, firmware, session: string,
	cores, threads: int,
	boot:           i64,

	// CPU
	ncpu:          int,
	core_pct:      [CORES_MAX]f32,
	core_prev_tot: [CORES_MAX]u64,
	core_prev_idle:[CORES_MAX]u64,
	freq_avg, freq_max: f32, // MHz
	load:          [3]f32,

	// memory (bytes)
	mem_total, mem_used, mem_cache, mem_free, swap_total, swap_used: u64,

	temps:  [dynamic]Temp_Sensor,
	fans:   [dynamic]Fan_Sensor,

	drives:       [dynamic]Drive,
	drive_arena:  virtual.Arena,
	disks:        [dynamic]string, // whole block devices counted for disk activity
	drive_tick:   int,

	io_r, io_w:   [HIST]f32, // bytes/s
	io_prev_r, io_prev_w: u64,
	io_primed:    bool,

	net_rx, net_tx: [HIST]f32,
	ifaces:       [16]Iface,
	n_ifaces:     int,

	gpus:         [dynamic]Gpu,

	last:         time.Tick,
	scroll:       f32,
	bar_drag:     bool,
	bar_grab:     f32,
	tip:          string,
	tip_at:       rl.Vector2,
}

O: Overview

// ---------------------------------------------------------------- lifecycle

overview_init :: proc() {
	buf: [8192]u8
	if s, ok := read_small("/etc/os-release", buf[:]); ok {
		for line in strings.split_lines_iterator(&s) {
			if strings.has_prefix(line, "PRETTY_NAME=") do O.os_name = strings.clone(strings.trim(line[12:], "\""))
		}
	}
	if O.os_name == "" do O.os_name = "Linux"
	uts: linux.UTS_Name
	if linux.uname(&uts) == .NONE {
		O.kernel = strings.clone(string(cstring(&uts.release[0])))
		O.arch = strings.clone(string(cstring(&uts.machine[0])))
	}
	if s, ok := read_small("/proc/cpuinfo", buf[:]); ok { // the first processor block is enough
		for line in strings.split_lines_iterator(&s) {
			k, _, v := strings.partition(line, ":")
			k = strings.trim_space(k); v = strings.trim_space(v)
			if k == "model name" && O.cpu_model == "" do O.cpu_model = strings.clone(v)
			if k == "cpu cores" && O.cores == 0 do O.cores, _ = strconv.parse_int(v)
		}
	}
	if s, ok := read_small("/proc/stat", buf[:]); ok {
		for line in strings.split_lines_iterator(&s) {
			if strings.has_prefix(line, "cpu") && len(line) > 3 && line[3] >= '0' && line[3] <= '9' do O.threads += 1
			if strings.has_prefix(line, "btime ") do O.boot, _ = strconv.parse_i64(strings.trim_space(line[6:]))
		}
	}
	if O.cores == 0 do O.cores = O.threads
	board := sysfs_str("/sys/class/dmi/id/board_name")
	if board == "" do board = sysfs_str("/sys/class/dmi/id/product_name")
	O.board = strings.clone(board)
	bv, bd := sysfs_str("/sys/class/dmi/id/bios_version"), sysfs_str("/sys/class/dmi/id/bios_date")
	if bv != "" do O.firmware = strings.clone(fmt.tprintf("%s (%s)", bv, bd) if bd != "" else bv)
	desk, _ := os.lookup_env("XDG_CURRENT_DESKTOP", context.temp_allocator)
	kind, _ := os.lookup_env("XDG_SESSION_TYPE", context.temp_allocator)
	if desk != "" || kind != "" do O.session = strings.clone(strings.trim(fmt.tprintf("%s · %s", desk, kind), " ·"))

	discover_sensors()
	discover_gpus()
	scan_drives()
	free_all(context.temp_allocator)
}

// Every refresh tick (all monitors keep history even while another page is showing).
overview_sample :: proc() {
	dt: f32 = 1.5
	if O.last != {} do dt = max(f32(time.duration_seconds(time.tick_since(O.last))), 0.05)
	O.last = time.tick_now()
	nv_adopt()
	for m in MONITORS do if m.sample != nil do m.sample(dt)
}

overview_escape :: proc() {}

// Hottest CPU reading, for the sidebar badge.
overview_badge :: proc() -> (string, bool) {
	for t in O.temps do if t.rank == 0 && t.c > 0 do return fmt.tprintf("%.0f°", t.c), t.c >= temp_warn(t)
	return "", false
}

// ---------------------------------------------------------------- page

draw_overview :: proc(area: rl.Rectangle, live: bool) {
	O.tip = ""
	sub := fmt.tprintf("%s · %s · kernel %s · up %s", A.host, O.os_name, O.kernel, fmt_uptime())
	page_head(area, "Overview", sub)

	body := rl.Rectangle{area.x, area.y + 70, area.width, area.height - 70}
	GAP :: 16
	cols := 3 if body.width >= 1180 else 2

	// Masonry: each card goes where its column(s) are shortest, keeping its own height.
	Placed :: struct { m, i, col, span: int, y, h: f32 }
	placed := make([dynamic]Placed, context.temp_allocator)
	col_h := make([]f32, cols, context.temp_allocator)
	for m, mi in MONITORS {
		n := m.count() if m.count != nil else 1
		for i in 0 ..< n {
			span := clamp(m.span, 1, cols)
			best, best_y := 0, f32(1e9)
			for c in 0 ..= cols - span {
				y := slice.max(col_h[c:c + span])
				if y < best_y - 0.5 { best, best_y = c, y }
			}
			h := m.height(i)
			append(&placed, Placed{mi, i, best, span, best_y, h})
			for c in best ..< best + span do col_h[c] = best_y + h + GAP
		}
	}
	content := slice.max(col_h) - GAP
	overflow := content > body.height
	inner_w := body.width - (14 if overflow else 0)
	col_w := (inner_w - GAP * f32(cols - 1)) / f32(cols)

	mouse := rl.GetMousePosition()
	if live && rl.CheckCollisionPointRec(mouse, body) do O.scroll -= rl.GetMouseWheelMove() * 60
	O.scroll = clamp(O.scroll, 0, max(content - body.height, 0))

	scissor(body)
	for p in placed {
		r := rl.Rectangle{body.x + f32(p.col) * (col_w + GAP), body.y - O.scroll + p.y, col_w * f32(p.span) + GAP * f32(p.span - 1), p.h}
		if r.y > body.y + body.height || r.y + r.height < body.y do continue
		card(r)
		card_live := live && rl.CheckCollisionPointRec(mouse, body)
		MONITORS[p.m].draw(r, p.i, card_live)
	}
	rl.EndScissorMode()

	if overflow {
		track := rl.Rectangle{body.x + body.width - 6, body.y, 6, body.height}
		O.scroll = scrollbar(track, O.scroll, content, body.height, &O.bar_drag, &O.bar_grab, live)
	}
	if O.tip != "" do draw_tip(O.tip, O.tip_at)
}

// ---------------------------------------------------------------- shared drawing

// Card header: title + subtitle on the left, a big value on the right. Returns the body below it.
mon_head :: proc(r: rl.Rectangle, title, sub, value: string, accent := TEXT) -> rl.Rectangle {
	vw := measure(F.title, value) if value != "" else 0
	text(F.semi_l, fit(F.semi_l, title, r.width - 40 - vw), r.x + 16, r.y + 14, TEXT)
	text(F.sans, fit(F.sans, sub, r.width - 40 - vw), r.x + 16, r.y + 36, MUTED)
	if value != "" do text(F.title, value, r.x + r.width - 16 - vw, r.y + 14, accent)
	return {r.x + 16, r.y + 64, r.width - 32, r.height - 64 - 14}
}

// Vertical bar chart, one bar per value, scaled to `peak`. Returns the hovered bar or -1.
vbars :: proc(r: rl.Rectangle, data: []f32, peak: f32, col: rl.Color, live: bool, track := false) -> int {
	n := len(data)
	if n == 0 || r.width <= 0 || r.height <= 0 do return -1
	slot := r.width / f32(n)
	gap: f32 = 1 if slot < 6 else (2 if slot < 12 else 3)
	bw := max(slot - gap, 1)
	mouse := rl.GetMousePosition()
	hot := -1
	if live && rl.CheckCollisionPointRec(mouse, r) do hot = clamp(int((mouse.x - r.x) / slot), 0, n - 1)
	rl.DrawLineV({r.x, r.y + r.height}, {r.x + r.width, r.y + r.height}, LINE_SOFT)
	for v, i in data {
		x := r.x + f32(i) * slot
		if track do rl.DrawRectangleRounded({x, r.y, bw, r.height}, 0.3 if bw > 6 else 0, 4, rl.Fade(LINE_SOFT, 0.55))
		h := r.height * clamp(v / max(peak, 1e-6), 0, 1)
		if h < 0.5 do continue
		c := col if i != hot else rl.ColorBrightness(col, 0.35)
		rl.DrawRectangleGradientV(i32(x), i32(r.y + r.height - h), i32(max(bw, 1)), i32(max(h, 1)), c, rl.Fade(c, 0.45))
	}
	if hot >= 0 do rl.DrawRectangleRec({r.x + f32(hot) * slot, r.y, bw, r.height}, rl.Fade(TEXT, 0.05))
	return hot
}

// Mirrored bars around a centre line: `up` above it, `down` below. Returns the hovered column or -1.
mirror_bars :: proc(r: rl.Rectangle, up, down: []f32, peak: f32, cu, cd: rl.Color, live: bool) -> int {
	n := len(up)
	if n == 0 do return -1
	mid := r.y + r.height / 2
	slot := r.width / f32(n)
	gap: f32 = 1 if slot < 6 else 2
	bw := max(slot - gap, 1)
	mouse := rl.GetMousePosition()
	hot := -1
	if live && rl.CheckCollisionPointRec(mouse, r) do hot = clamp(int((mouse.x - r.x) / slot), 0, n - 1)
	half := r.height / 2 - 1
	for i in 0 ..< n {
		x := r.x + f32(i) * slot
		hu := half * clamp(up[i] / max(peak, 1e-6), 0, 1)
		hd := half * clamp(down[i] / max(peak, 1e-6), 0, 1)
		a, b := cu, cd
		if i == hot { a = rl.ColorBrightness(cu, 0.35); b = rl.ColorBrightness(cd, 0.35) }
		if hu >= 0.5 do rl.DrawRectangleGradientV(i32(x), i32(mid - hu), i32(bw), i32(max(hu, 1)), a, rl.Fade(a, 0.5))
		if hd >= 0.5 do rl.DrawRectangleGradientV(i32(x), i32(mid + 1), i32(bw), i32(max(hd, 1)), rl.Fade(b, 0.5), b)
	}
	rl.DrawLineV({r.x, mid}, {r.x + r.width, mid}, LINE)
	if hot >= 0 do rl.DrawRectangleRec({r.x + f32(hot) * slot, r.y, bw, r.height}, rl.Fade(TEXT, 0.05))
	return hot
}

// Horizontal meter: rounded track with a fill.
hbar :: proc(r: rl.Rectangle, frac: f32, col: rl.Color) {
	rl.DrawRectangleRounded(r, 1, 6, LINE_SOFT)
	f := clamp(frac, 0, 1)
	if f * r.width >= 1 do rl.DrawRectangleRounded({r.x, r.y, max(r.width * f, r.height), r.height}, 1, 6, col)
}

// Horizontal bar split into parts (fractions of the whole), each with its colour.
stacked_hbar :: proc(r: rl.Rectangle, parts: []f32, cols: []rl.Color) {
	rl.DrawRectangleRounded(r, 0.5, 6, LINE_SOFT)
	x := r.x
	for p, i in parts {
		w := r.width * clamp(p, 0, 1)
		if w < 0.5 do continue
		rl.DrawRectangleRec({x, r.y, min(w, r.x + r.width - x), r.height}, cols[i])
		x += w
	}
	// round the ends again over the square fills
	rl.DrawRectangleRoundedLinesEx(r, 0.5, 6, 2, PANEL)
}

legend :: proc(x, y: f32, col: rl.Color, label: string) -> f32 {
	rl.DrawRectangleRounded({x, y + 4, 9, 9}, 0.3, 4, col)
	text(F.sans, label, x + 14, y, MUTED)
	return x + 14 + measure(F.sans, label) + 16
}

history_n :: proc(w: f32) -> int { return clamp(int(w / 6), 10, HIST) }

set_tip :: proc(s: string) { O.tip = s; O.tip_at = rl.GetMousePosition() }

draw_tip :: proc(s: string, at: rl.Vector2) {
	w := measure(F.sans, s) + 18
	x := min(at.x + 14, screen_w() - w - 8)
	y := max(at.y - 34, 4)
	rl.DrawRectangleRounded({x, y, w, 26}, 0.35, 6, PANEL2)
	rl.DrawRectangleRoundedLinesEx({x, y, w, 26}, 0.35, 6, 1, LINE)
	text_mid(F.sans, s, x + 9, y, 26, TEXT)
}

fmt_rate :: proc(v: f32) -> string {
	switch {
	case v >= 1 << 30: return fmt.tprintf("%.1f GB/s", v / (1 << 30))
	case v >= 1 << 20: return fmt.tprintf("%.1f MB/s", v / (1 << 20))
	case v >= 1024:    return fmt.tprintf("%.0f KB/s", v / 1024)
	}
	return fmt.tprintf("%.0f B/s", v)
}

// Ago label for a history column (`i` of `n`, newest last).
ago :: proc(i, n: int) -> string {
	s := time.duration_seconds(A.interval) * f64(n - 1 - i)
	if s < 1 do return "now"
	if s < 90 do return fmt.tprintf("%.0fs ago", s)
	return fmt.tprintf("%.1f min ago", s / 60)
}

sysfs_str :: proc(path: string) -> string {
	buf: [512]u8
	s, ok := read_small(path, buf[:])
	if !ok do return ""
	return strings.clone(strings.trim_space(s), context.temp_allocator)
}

sysfs_num :: proc(path: string) -> (f64, bool) {
	buf: [64]u8
	s, ok := read_small(path, buf[:])
	if !ok do return 0, false
	return strconv.parse_f64(strings.trim_space(s))
}

list_dir :: proc(path: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	pbuf: [256]u8
	if len(path) >= len(pbuf) do return out[:]
	copy(pbuf[:], path)
	fd, err := linux.open(cstring(&pbuf[0]), {.DIRECTORY})
	if err != nil do return out[:]
	defer linux.close(fd)
	dents: [8192]u8
	for {
		n, derr := linux.getdents(fd, dents[:])
		if derr != nil || n <= 0 do break
		off := 0
		for d in linux.dirent_iterate_buf(dents[:n], &off) {
			name := linux.dirent_name(d)
			if name == "." || name == ".." do continue
			append(&out, strings.clone(name, context.temp_allocator))
		}
	}
	slice.sort(out[:])
	return out[:]
}

// ---------------------------------------------------------------- system info

sys_rows :: proc() -> [dynamic]Field {
	rows := make([dynamic]Field, context.temp_allocator)
	append(&rows, Field{"Host", A.host})
	append(&rows, Field{"OS", O.os_name})
	append(&rows, Field{"Kernel", fmt.tprintf("%s (%s)", O.kernel, O.arch)})
	if O.session != "" do append(&rows, Field{"Session", O.session})
	append(&rows, Field{"CPU", O.cpu_model})
	append(&rows, Field{"Cores", fmt.tprintf("%d cores · %d threads", O.cores, O.threads)})
	append(&rows, Field{"Memory", fmt_bytes(A.snap.mem_total)})
	for g in O.gpus do append(&rows, Field{"GPU", g.name})
	if O.board != "" do append(&rows, Field{"Board", O.board})
	if O.firmware != "" do append(&rows, Field{"Firmware", O.firmware})
	append(&rows, Field{"Booted", fmt_local(O.boot)})
	append(&rows, Field{"Uptime", fmt_uptime()})
	return rows
}

sys_height :: proc(_: int) -> f32 { return 64 + f32(len(sys_rows())) * 26 + 10 }

draw_sys_card :: proc(r: rl.Rectangle, _: int, live: bool) {
	body := mon_head(r, "System", "click a row to copy it", "")
	y := body.y
	for f in sys_rows() {
		row := rl.Rectangle{body.x - 6, y, body.width + 12, 26}
		copyable_row(row, live, f.label, f.value)
		text_mid(F.sans, f.label, body.x, y, 26, MUTED)
		text_mid(F.sans, fit(F.sans, f.value, body.width - 92), body.x + 86, y, 26, TEXT)
		y += 26
	}
}

// ---------------------------------------------------------------- CPU

cpu_sample :: proc(_: f32) {
	buf: [16 * 1024]u8
	s, ok := read_small("/proc/stat", buf[:])
	if !ok do return
	n := 0
	for line in strings.split_lines_iterator(&s) {
		if !strings.has_prefix(line, "cpu") || len(line) < 4 || line[3] < '0' || line[3] > '9' do continue
		if n >= CORES_MAX do break
		f := strings.fields(line, context.temp_allocator)
		tot, idle: u64
		for v, k in f[1:min(len(f), 9)] {
			x, _ := strconv.parse_u64(v)
			tot += x
			if k == 3 || k == 4 do idle += x // idle + iowait
		}
		dt, di := tot - O.core_prev_tot[n], idle - O.core_prev_idle[n]
		if O.core_prev_tot[n] != 0 && tot > O.core_prev_tot[n] && idle >= O.core_prev_idle[n] {
			O.core_pct[n] = 100 * (1 - f32(di) / f32(dt))
		}
		O.core_prev_tot[n], O.core_prev_idle[n] = tot, idle
		n += 1
	}
	O.ncpu = n

	sum, mx: f32
	got := 0
	for i in 0 ..< n {
		v, vok := sysfs_num(fmt.tprintf("/sys/devices/system/cpu/cpu%d/cpufreq/scaling_cur_freq", i))
		if !vok do continue
		mhz := f32(v / 1000)
		sum += mhz; mx = max(mx, mhz); got += 1
	}
	if got > 0 { O.freq_avg = sum / f32(got); O.freq_max = mx }

	lb: [128]u8
	if l, lok := read_small("/proc/loadavg", lb[:]); lok {
		for v, k in strings.fields(l, context.temp_allocator) {
			if k >= 3 do break
			O.load[k], _ = strconv.parse_f32(v)
		}
	}
}

cpu_height :: proc(_: int) -> f32 { return 330 }

draw_cpu_card :: proc(r: rl.Rectangle, _: int, live: bool) {
	freq := ""
	if O.freq_avg > 0 do freq = fmt.tprintf(" · %.1f GHz avg, %.1f max", O.freq_avg / 1000, O.freq_max / 1000)
	sub := fmt.tprintf("%s · load %.2f  %.2f  %.2f%s", O.cpu_model, O.load[0], O.load[1], O.load[2], freq)
	body := mon_head(r, "CPU", sub, fmt.tprintf("%.0f%%", A.snap.cpu_total), CPU)

	label_h: f32 = 18
	cores_h := (body.height - label_h * 2 - 14) * 0.58
	section_title(fmt.tprintf("Per thread · %d", O.ncpu), body.x, body.y)
	cr := rl.Rectangle{body.x, body.y + label_h, body.width, cores_h}
	if h := vbars(cr, O.core_pct[:O.ncpu], 100, CPU, live, track = true); h >= 0 {
		set_tip(fmt.tprintf("CPU %d · %.0f%%", h, O.core_pct[h]))
	}
	hy := cr.y + cr.height + 14
	n := history_n(body.width)
	section_title("History", body.x, hy)
	hr := rl.Rectangle{body.x, hy + label_h, body.width, body.y + body.height - hy - label_h}
	data := A.cpu_hist[HIST - n:]
	if h := vbars(hr, data, 100, CPU, live); h >= 0 do set_tip(fmt.tprintf("%.0f%% · %s", data[h], ago(h, n)))
}

// ---------------------------------------------------------------- memory

mem_sample :: proc(_: f32) {
	buf: [4096]u8
	s, ok := read_small("/proc/meminfo", buf[:])
	if !ok do return
	kv: map[string]u64
	kv.allocator = context.temp_allocator
	for line in strings.split_lines_iterator(&s) {
		k, _, v := strings.partition(line, ":")
		f := strings.fields(v, context.temp_allocator)
		if len(f) == 0 do continue
		x, _ := strconv.parse_u64(f[0])
		kv[k] = x * 1024
	}
	O.mem_total = kv["MemTotal"]
	avail := min(kv["MemAvailable"], O.mem_total)
	O.mem_used = O.mem_total - avail
	O.mem_free = min(kv["MemFree"], avail)
	O.mem_cache = avail - O.mem_free // reclaimable: page cache, buffers, slab
	O.swap_total = kv["SwapTotal"]
	O.swap_used = O.swap_total - min(kv["SwapFree"], O.swap_total)
}

mem_height :: proc(_: int) -> f32 { return 270 }

draw_mem_card :: proc(r: rl.Rectangle, _: int, live: bool) {
	t := f32(max(O.mem_total, 1))
	body := mon_head(r, "Memory", fmt.tprintf("%s total", fmt_bytes(O.mem_total)), fmt.tprintf("%.0f%%", 100 * f32(O.mem_used) / t), MEM)
	y := body.y
	stacked_hbar({body.x, y, body.width, 12}, {f32(O.mem_used) / t, f32(O.mem_cache) / t}, {MEM, rl.Fade(MEM, 0.4)})
	y += 22
	x := legend(body.x, y, MEM, fmt.tprintf("Used %s", fmt_bytes(O.mem_used)))
	x = legend(x, y, rl.Fade(MEM, 0.4), fmt.tprintf("Cache %s", fmt_bytes(O.mem_cache)))
	legend(x, y, LINE_SOFT, fmt.tprintf("Free %s", fmt_bytes(O.mem_free)))
	y += 30
	if O.swap_total > 0 {
		text_mid(F.sans, "Swap", body.x, y, 18, MUTED)
		sw := fmt.tprintf("%s / %s", fmt_bytes(O.swap_used), fmt_bytes(O.swap_total))
		text_right(F.mono_s, sw, body.x + body.width, y, 18, MUTED)
		hbar({body.x + 46, y + 6, body.width - 46 - measure(F.mono_s, sw) - 12, 6}, f32(O.swap_used) / f32(O.swap_total), UP)
		y += 30
	}
	n := history_n(body.width)
	section_title("Used · history", body.x, y)
	hr := rl.Rectangle{body.x, y + 18, body.width, body.y + body.height - y - 18}
	data := A.mem_hist[HIST - n:]
	if h := vbars(hr, data, 100, MEM, live); h >= 0 do set_tip(fmt.tprintf("%.0f%% · %s", data[h], ago(h, n)))
}

// ---------------------------------------------------------------- GPUs

// NVIDIA has no sysfs counters with the proprietary driver; NVML (libnvidia-ml, part of the driver)
// is loaded at runtime when present, so the binary doesn't depend on it.
Nvml :: struct {
	init:   proc "c" () -> i32,
	count:  proc "c" (n: ^u32) -> i32,
	handle: proc "c" (i: u32, dev: ^rawptr) -> i32,
	name:   proc "c" (dev: rawptr, buf: [^]u8, n: u32) -> i32,
	util:   proc "c" (dev: rawptr, u: ^[2]u32) -> i32,       // gpu %, memory %
	mem:    proc "c" (dev: rawptr, m: ^[3]u64) -> i32,       // total, free, used
	temp:   proc "c" (dev: rawptr, sensor: u32, t: ^u32) -> i32,
	power:  proc "c" (dev: rawptr, mw: ^u32) -> i32,
	fan:    proc "c" (dev: rawptr, pct: ^u32) -> i32,
}
nv: Nvml
nv_ready: i32 // 1 once the loader thread has finished (successfully or not)
nv_found: [8]struct { dev: rawptr, name: [96]u8 }
nv_n: int
nv_adopted: bool

discover_gpus :: proc() {
	for card in list_dir("/sys/class/drm") {
		if !strings.has_prefix(card, "card") || strings.contains(card, "-") do continue
		dir := fmt.tprintf("/sys/class/drm/%s/device", card)
		ue := sysfs_str(fmt.tprintf("%s/uevent", dir))
		driver, pci := "", ""
		for line in strings.split_lines(ue, context.temp_allocator) {
			if strings.has_prefix(line, "DRIVER=") do driver = line[7:]
			if strings.has_prefix(line, "PCI_ID=") do pci = line[7:]
		}
		if driver != "amdgpu" || !os.exists(fmt.tprintf("%s/gpu_busy_percent", dir)) do continue
		g := Gpu{kind = "amdgpu", dir = strings.clone(dir)}
		name := sysfs_str(fmt.tprintf("%s/product_name", dir))
		if name == "" do name = pci_name(pci)
		if name == "" do name = "AMD Radeon Graphics"
		g.name = strings.clone(name)
		if hw := list_dir(fmt.tprintf("%s/hwmon", dir)); len(hw) > 0 do g.hwmon = strings.clone(fmt.tprintf("%s/hwmon/%s", dir, hw[0]))
		append(&O.gpus, g)
	}
	thread.create_and_start(nv_load, self_cleanup = true) // nvmlInit can take a while; don't hold up launch
}

nv_load :: proc() {
	defer sync.atomic_store(&nv_ready, 1)
	lib, ok := dynlib.load_library("libnvidia-ml.so.1")
	if !ok do return
	sym :: proc(lib: dynlib.Library, name: string, out: ^$T) -> bool {
		p, found := dynlib.symbol_address(lib, name)
		if found do out^ = transmute(T)p
		return found
	}
	ok = sym(lib, "nvmlInit_v2", &nv.init) && sym(lib, "nvmlDeviceGetCount_v2", &nv.count) &&
		sym(lib, "nvmlDeviceGetHandleByIndex_v2", &nv.handle) && sym(lib, "nvmlDeviceGetName", &nv.name) &&
		sym(lib, "nvmlDeviceGetUtilizationRates", &nv.util) && sym(lib, "nvmlDeviceGetMemoryInfo", &nv.mem) &&
		sym(lib, "nvmlDeviceGetTemperature", &nv.temp)
	if !ok || nv.init() != 0 do return
	sym(lib, "nvmlDeviceGetPowerUsage", &nv.power)
	sym(lib, "nvmlDeviceGetFanSpeed", &nv.fan)
	count: u32
	if nv.count(&count) != 0 do return
	for i in 0 ..< min(int(count), len(nv_found)) {
		if nv.handle(u32(i), &nv_found[nv_n].dev) != 0 do continue
		nv.name(nv_found[nv_n].dev, &nv_found[nv_n].name[0], len(nv_found[nv_n].name))
		nv_n += 1
	}
}

// On the UI thread: take over what the loader found.
nv_adopt :: proc() {
	if nv_adopted || sync.atomic_load(&nv_ready) == 0 do return
	nv_adopted = true
	for i in 0 ..< nv_n {
		name := strings.trim_prefix(string(cstring(&nv_found[i].name[0])), "NVIDIA ")
		append(&O.gpus, Gpu{kind = "nvidia", name = strings.clone(name), nv = nv_found[i].dev})
		append(&O.temps, Temp_Sensor{group = "GPU", label = strings.clone(short_gpu(name)), rank = 1, gpu = len(O.gpus)})
	}
	slice.stable_sort_by(O.temps[:], proc(a, b: Temp_Sensor) -> bool { return a.rank < b.rank })
}

short_gpu :: proc(name: string) -> string {
	s := strings.trim_prefix(strings.trim_prefix(name, "GeForce "), "AMD ")
	return s
}

// Device name from the PCI ID database ("VVVV:DDDD"), preferring the marketing name in brackets.
pci_name :: proc(pci: string) -> string {
	if len(pci) != 9 do return ""
	vendor, device := strings.to_lower(pci[:4], context.temp_allocator), strings.to_lower(pci[5:], context.temp_allocator)
	for path in ([]string{"/usr/share/hwdata/pci.ids", "/usr/share/misc/pci.ids"}) {
		data, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil do continue
		s := string(data)
		in_vendor := false
		for line in strings.split_lines_iterator(&s) {
			if len(line) == 0 || line[0] == '#' do continue
			if line[0] != '\t' { in_vendor = strings.has_prefix(line, vendor); continue }
			if !in_vendor || len(line) < 7 || line[1] == '\t' do continue
			if line[1:5] == device {
				name := strings.trim_space(line[6:])
				if a, b := strings.index_byte(name, '['), strings.last_index_byte(name, ']'); a >= 0 && b > a do name = name[a + 1:b]
				return name
			}
		}
	}
	return ""
}

gpu_count :: proc() -> int { return len(O.gpus) }
gpu_height :: proc(_: int) -> f32 { return 270 }

gpu_sample :: proc(_: f32) {
	for &g in O.gpus {
		switch g.kind {
		case "amdgpu":
			if v, ok := sysfs_num(fmt.tprintf("%s/gpu_busy_percent", g.dir)); ok do g.busy = f32(v)
			if v, ok := sysfs_num(fmt.tprintf("%s/mem_info_vram_used", g.dir)); ok do g.vram_used = u64(v)
			if v, ok := sysfs_num(fmt.tprintf("%s/mem_info_vram_total", g.dir)); ok do g.vram_total = u64(v)
			if g.hwmon != "" {
				if v, ok := sysfs_num(fmt.tprintf("%s/temp1_input", g.hwmon)); ok { g.temp = f32(v / 1000); g.has_temp = true }
				pw, pok := sysfs_num(fmt.tprintf("%s/power1_average", g.hwmon))
				if !pok do pw, pok = sysfs_num(fmt.tprintf("%s/power1_input", g.hwmon))
				if pok { g.power = f32(pw / 1e6); g.has_power = true }
			}
		case "nvidia":
			u: [2]u32
			if nv.util(g.nv, &u) == 0 do g.busy = f32(u[0])
			m: [3]u64
			if nv.mem(g.nv, &m) == 0 { g.vram_total = m[0]; g.vram_used = m[2] }
			t: u32
			if nv.temp(g.nv, 0, &t) == 0 { g.temp = f32(t); g.has_temp = true }
			mw: u32
			if nv.power != nil && nv.power(g.nv, &mw) == 0 { g.power = f32(mw) / 1000; g.has_power = true }
			fp: u32
			if nv.fan != nil && nv.fan(g.nv, &fp) == 0 { g.fan = f32(fp); g.has_fan = true }
		}
		copy(g.hist[:], g.hist[1:]); g.hist[HIST - 1] = g.busy
	}
}

draw_gpu_card :: proc(r: rl.Rectangle, i: int, live: bool) {
	g := &O.gpus[i]
	meta := make([dynamic]string, context.temp_allocator)
	append(&meta, "NVIDIA" if g.kind == "nvidia" else "AMD")
	if g.has_temp do append(&meta, fmt.tprintf("%.0f°C", g.temp))
	if g.has_power do append(&meta, fmt.tprintf("%.0f W", g.power))
	if g.has_fan do append(&meta, fmt.tprintf("fan %.0f%%", g.fan))
	body := mon_head(r, g.name, strings.join(meta[:], " · ", context.temp_allocator), fmt.tprintf("%.0f%%", g.busy), OK)
	y := body.y
	if g.vram_total > 0 {
		text_mid(F.sans, "VRAM", body.x, y, 18, MUTED)
		v := fmt.tprintf("%s / %s", fmt_bytes(g.vram_used), fmt_bytes(g.vram_total))
		text_right(F.mono_s, v, body.x + body.width, y, 18, MUTED)
		hbar({body.x + 46, y + 6, body.width - 46 - measure(F.mono_s, v) - 12, 6}, f32(g.vram_used) / f32(g.vram_total), OK)
		y += 30
	}
	n := history_n(body.width)
	section_title("Busy · history", body.x, y)
	hr := rl.Rectangle{body.x, y + 18, body.width, body.y + body.height - y - 18}
	data := g.hist[HIST - n:]
	if h := vbars(hr, data, 100, OK, live); h >= 0 do set_tip(fmt.tprintf("%.0f%% · %s", data[h], ago(h, n)))
}

// ---------------------------------------------------------------- temperatures (+ fans)

discover_sensors :: proc() {
	groups_seen: map[string]int
	groups_seen.allocator = context.temp_allocator
	for hw in list_dir("/sys/class/hwmon") {
		base := fmt.tprintf("/sys/class/hwmon/%s", hw)
		chip := sysfs_str(fmt.tprintf("%s/name", base))
		group, rank := chip_group(chip)
		groups_seen[group] += 1
		files := list_dir(base)
		for f in files {
			if strings.has_prefix(f, "temp") && strings.has_suffix(f, "_input") {
				stem := f[:len(f) - 6]
				label := sysfs_str(fmt.tprintf("%s/%s_label", base, stem))
				t := Temp_Sensor{rank = rank, path = strings.clone(fmt.tprintf("%s/%s", base, f))}
				if v, ok := sysfs_num(fmt.tprintf("%s/%s_max", base, stem)); ok && v > 0 && v < 200000 do t.high = f32(v / 1000)
				if v, ok := sysfs_num(fmt.tprintf("%s/%s_crit", base, stem)); ok && v > 0 && v < 200000 do t.crit = f32(v / 1000)
				if label == "" do label = fmt.tprintf("#%d", groups_seen[group]) if group != chip else stem
				t.group, t.label = strings.clone(group), strings.clone(label)
				append(&O.temps, t)
			} else if strings.has_prefix(f, "fan") && strings.has_suffix(f, "_input") {
				stem := f[:len(f) - 6]
				label := sysfs_str(fmt.tprintf("%s/%s_label", base, stem))
				if label == "" do label = fmt.tprintf("%s %s", chip, stem)
				fan := Fan_Sensor{label = strings.clone(label), path = strings.clone(fmt.tprintf("%s/%s", base, f)), max = 2500}
				if v, ok := sysfs_num(fmt.tprintf("%s/%s_max", base, stem)); ok && v > 0 do fan.max = f32(v)
				append(&O.fans, fan)
			}
		}
	}
	// Single-sensor groups don't need a "#1".
	for &t in O.temps {
		if t.label == "#1" && groups_seen[t.group] == 1 do t.label = ""
		else if t.group == "RAM" && strings.has_prefix(t.label, "#") do t.label = fmt.aprintf("DIMM %s", t.label[1:])
	}
	slice.stable_sort_by(O.temps[:], proc(a, b: Temp_Sensor) -> bool { return a.rank < b.rank })
}

chip_group :: proc(chip: string) -> (string, int) {
	switch {
	case chip == "k10temp" || chip == "coretemp" || chip == "zenpower" || chip == "cpu_thermal": return "CPU", 0
	case chip == "amdgpu" || chip == "radeon" || chip == "nouveau" || chip == "i915" || chip == "xe": return "GPU", 1
	case chip == "nvme":                                    return "NVMe", 2
	case chip == "spd5118" || chip == "jc42":               return "RAM", 3
	case strings.has_prefix(chip, "r8169") || chip == "igb" || chip == "e1000e" || strings.has_prefix(chip, "atlantic"): return "Ethernet", 4
	case strings.has_prefix(chip, "mt79") || strings.has_prefix(chip, "iwlwifi") || strings.has_prefix(chip, "ath"): return "Wi-Fi", 4
	case chip == "acpitz":                                  return "ACPI", 5
	}
	return chip, 6
}

temp_warn :: proc(t: Temp_Sensor) -> f32 {
	if t.high > 0 do return t.high
	if t.crit > 0 do return t.crit - 10
	return 85
}

temp_color :: proc(t: Temp_Sensor) -> rl.Color {
	w := temp_warn(t)
	if t.c >= w do return DANGER
	if t.c >= w - 12 do return AMBER
	return NET
}

temps_sample :: proc(_: f32) {
	for &t in O.temps {
		if t.gpu > 0 {
			g := O.gpus[t.gpu - 1]
			t.c = g.temp if g.has_temp else 0
		} else if v, ok := sysfs_num(t.path); ok {
			t.c = f32(v / 1000)
		}
	}
	for &f in O.fans do if v, ok := sysfs_num(f.path); ok do f.rpm = f32(v)
}

temps_count :: proc() -> int { return 1 if len(O.temps) + len(O.fans) > 0 else 0 }

temps_height :: proc(_: int) -> f32 {
	h := 64 + f32(len(O.temps)) * 28 + 10
	if len(O.fans) > 0 do h += 30 + f32(len(O.fans)) * 28
	return max(h, 200)
}

draw_temps_card :: proc(r: rl.Rectangle, _: int, live: bool) {
	hot := -1
	for t, i in O.temps do if hot < 0 || t.c > O.temps[hot].c do hot = i
	value, sub := "", fmt.tprintf("%d sensors", len(O.temps))
	accent := TEXT
	if hot >= 0 {
		h := O.temps[hot]
		value = fmt.tprintf("%.0f°", h.c)
		sub = fmt.tprintf("%d sensors · hottest: %s %s", len(O.temps), h.group, h.label)
		accent = temp_color(h)
	}
	body := mon_head(r, "Temperatures", sub, value, accent)
	mouse := rl.GetMousePosition()
	y := body.y
	label_w := min(body.width * 0.42, 170)
	for t in O.temps {
		row := rl.Rectangle{body.x, y, body.width, 28}
		text_mid(F.sans, t.group, body.x, y, 28, MUTED)
		text_mid(F.sans, fit(F.sans, t.label, label_w - 72), body.x + 72, y, 28, TEXT)
		v := fmt.tprintf("%.1f°C", t.c)
		text_right(F.mono, v, body.x + body.width, y, 28, temp_color(t))
		scale := t.crit if t.crit > 0 else max(105, t.high * 1.2)
		bar := rl.Rectangle{body.x + label_w, y + 11, body.width - label_w - 64, 6}
		hbar(bar, t.c / scale, temp_color(t))
		if t.high > 0 {
			mx := bar.x + bar.width * clamp(t.high / scale, 0, 1)
			rl.DrawLineEx({mx, bar.y - 3}, {mx, bar.y + bar.height + 3}, 1.5, rl.Fade(DANGER, 0.7))
		}
		if live && rl.CheckCollisionPointRec(mouse, row) {
			lim := ""
			if t.high > 0 do lim = fmt.tprintf(" · high %.0f°", t.high)
			if t.crit > 0 do lim = fmt.tprintf("%s · critical %.0f°", lim, t.crit)
			set_tip(fmt.tprintf("%s %s · %.1f°C%s", t.group, t.label, t.c, lim))
		}
		y += 28
	}
	if len(O.fans) > 0 {
		y += 8
		section_title("Fans", body.x, y)
		y += 22
		for f in O.fans {
			text_mid(F.sans, fit(F.sans, f.label, label_w - 8), body.x, y, 28, MUTED)
			v := fmt.tprintf("%.0f rpm", f.rpm)
			text_right(F.mono, v, body.x + body.width, y, 28, TEXT)
			hbar({body.x + label_w, y + 11, body.width - label_w - 64, 6}, f.rpm / f.max, BLUE)
			y += 28
		}
	}
}

// ---------------------------------------------------------------- drives

LOCAL_FS :: []string{"ext2", "ext3", "ext4", "btrfs", "xfs", "f2fs", "zfs", "vfat", "exfat", "ntfs", "ntfs3", "fuseblk", "bcachefs", "jfs", "reiserfs"}

// Local block filesystems only: statvfs on a dead network mount can block for a long time.
scan_drives :: proc() {
	virtual.arena_destroy(&O.drive_arena)
	_ = virtual.arena_init_growing(&O.drive_arena)
	a := virtual.arena_allocator(&O.drive_arena)
	O.drives = make([dynamic]Drive, a)
	O.disks = make([dynamic]string, a)

	buf: [64 * 1024]u8
	s, ok := read_small("/proc/self/mounts", buf[:])
	if ok {
		seen: map[string]bool
		seen.allocator = context.temp_allocator
		for line in strings.split_lines_iterator(&s) {
			f := strings.fields(line, context.temp_allocator)
			if len(f) < 3 || !slice.contains(LOCAL_FS, f[2]) || !strings.has_prefix(f[0], "/dev/") do continue
			if seen[f[0]] do continue // btrfs subvolumes, bind mounts
			seen[f[0]] = true
			mount, _ := strings.replace_all(f[1], "\\040", " ", context.temp_allocator)
			append(&O.drives, Drive{mount = strings.clone(mount, a), dev = strings.clone(f[0][5:], a), fs = strings.clone(f[2], a)})
		}
	}
	for d in list_dir("/sys/block") {
		skip := false
		for pre in ([]string{"loop", "ram", "zram", "dm-", "sr", "fd"}) do if strings.has_prefix(d, pre) do skip = true
		if skip do continue
		append(&O.disks, strings.clone(d, a))
	}
	drives_stat()
}

drives_stat :: proc() {
	for &d in O.drives {
		st: posix.statvfs_t
		if posix.statvfs(cstr(d.mount), &st) != .OK do continue
		fr := u64(st.f_frsize)
		d.total = u64(st.f_blocks) * fr
		d.used = d.total - u64(st.f_bfree) * fr
		d.avail = u64(st.f_bavail) * fr
	}
}

drives_sample :: proc(_: f32) {
	O.drive_tick += 1
	if O.drive_tick % 20 == 0 do scan_drives() // picks up newly mounted drives
	else if O.drive_tick % 4 == 0 do drives_stat()
}

drives_count :: proc() -> int { return 1 if len(O.drives) > 0 else 0 }
drives_height :: proc(_: int) -> f32 { return max(64 + f32(len(O.drives)) * 54 + 6, 150) }

draw_drives_card :: proc(r: rl.Rectangle, _: int, live: bool) {
	total, avail: u64
	for d in O.drives { total += d.total; avail += d.avail }
	body := mon_head(r, "Drives", fmt.tprintf("%d volumes · %s total", len(O.drives), fmt_bytes(total)), fmt_bytes(avail), BLUE)
	text_right(F.mono_s, "free", r.x + r.width - 16, r.y + 44, 16, DIM)
	mouse := rl.GetMousePosition()
	y := body.y
	for d in O.drives {
		pct := f32(d.used) / f32(max(d.used + d.avail, 1)) // like df: reserved blocks don't count as free
		col := DANGER if pct >= 0.9 else (AMBER if pct >= 0.75 else BLUE)
		mw := measure(F.semi_l, d.mount)
		text(F.semi_l, fit(F.semi_l, d.mount, body.width * 0.5), body.x, y, TEXT)
		text(F.mono_s, fit(F.mono_s, fmt.tprintf("%s · %s", d.fs, d.dev), body.width * 0.5 - mw - 10), body.x + min(mw, body.width * 0.5) + 10, y + 4, DIM)
		free_s := fmt.tprintf("%s free of %s", fmt_bytes(d.avail), fmt_bytes(d.total))
		text_right(F.sans, free_s, body.x + body.width, y, 20, MUTED)
		bar := rl.Rectangle{body.x, y + 28, body.width - 44, 8}
		hbar(bar, pct, col)
		text_right(F.mono, fmt.tprintf("%.0f%%", pct * 100), body.x + body.width, y + 22, 20, col)
		if live && rl.CheckCollisionPointRec(mouse, {body.x, y, body.width, 44}) {
			set_tip(fmt.tprintf("%s · %s used of %s", d.mount, fmt_bytes(d.used), fmt_bytes(d.total)))
		}
		y += 54
	}
}

// ---------------------------------------------------------------- disk activity

io_sample :: proc(dt: f32) {
	buf: [32 * 1024]u8
	s, ok := read_small("/proc/diskstats", buf[:])
	if !ok do return
	rd, wr: u64
	for line in strings.split_lines_iterator(&s) {
		f := strings.fields(line, context.temp_allocator)
		if len(f) < 10 || !slice.contains(O.disks[:], f[2]) do continue
		r, _ := strconv.parse_u64(f[5])
		w, _ := strconv.parse_u64(f[9])
		rd += r * 512; wr += w * 512
	}
	cr, cw: f32
	if O.io_primed {
		if rd >= O.io_prev_r do cr = f32(rd - O.io_prev_r) / dt
		if wr >= O.io_prev_w do cw = f32(wr - O.io_prev_w) / dt
	}
	O.io_prev_r, O.io_prev_w, O.io_primed = rd, wr, true
	copy(O.io_r[:], O.io_r[1:]); O.io_r[HIST - 1] = cr
	copy(O.io_w[:], O.io_w[1:]); O.io_w[HIST - 1] = cw
}

io_height :: proc(_: int) -> f32 { return 270 }

draw_io_card :: proc(r: rl.Rectangle, _: int, live: bool) {
	rr, ww := O.io_r[HIST - 1], O.io_w[HIST - 1]
	names := strings.join(O.disks[:], ", ", context.temp_allocator)
	body := mon_head(r, "Disk activity", names, fmt_rate(rr + ww), CPU)
	draw_mirror(body, O.io_r[:], O.io_w[:], "Read", "Write", CPU, UP, live)
}

// Legend + mirrored history shared by Disk activity and Network.
draw_mirror :: proc(body: rl.Rectangle, up, down: []f32, lu, ld: string, cu, cd: rl.Color, live: bool) {
	n := history_n(body.width)
	u, d := up[HIST - n:], down[HIST - n:]
	peak: f32 = 64 * 1024 // don't magnify idle noise
	for i in 0 ..< n do peak = max(peak, u[i], d[i])
	x := legend(body.x, body.y, cu, fmt.tprintf("%s %s", lu, fmt_rate(u[n - 1])))
	legend(x, body.y, cd, fmt.tprintf("%s %s", ld, fmt_rate(d[n - 1])))
	text_right(F.mono_s, fmt.tprintf("peak %s", fmt_rate(peak)), body.x + body.width, body.y, 18, DIM)
	hr := rl.Rectangle{body.x, body.y + 28, body.width, body.height - 28}
	if h := mirror_bars(hr, u, d, peak, cu, cd, live); h >= 0 {
		set_tip(fmt.tprintf("%s %s · %s %s · %s", lu, fmt_rate(u[h]), ld, fmt_rate(d[h]), ago(h, n)))
	}
}

// ---------------------------------------------------------------- network

netio_sample :: proc(dt: f32) {
	buf: [16 * 1024]u8
	s, ok := read_small("/proc/net/dev", buf[:])
	if !ok do return
	for &f in O.ifaces[:O.n_ifaces] do f.seen = false
	trx, ttx: f32
	k := 0
	for line in strings.split_lines_iterator(&s) {
		k += 1
		if k <= 2 do continue
		name, _, rest := strings.partition(line, ":")
		name = strings.trim_space(name)
		if name == "lo" do continue
		f := strings.fields(rest, context.temp_allocator)
		if len(f) < 9 do continue
		rx, _ := strconv.parse_u64(f[0])
		tx, _ := strconv.parse_u64(f[8])
		ifc: ^Iface
		for &x in O.ifaces[:O.n_ifaces] do if x.name == name { ifc = &x; break }
		if ifc == nil {
			if O.n_ifaces >= len(O.ifaces) do continue
			ifc = &O.ifaces[O.n_ifaces]; O.n_ifaces += 1
			// Physical NICs only for the totals: bridges, veths and tunnels would count traffic twice.
			ifc^ = {name = strings.clone(name), physical = os.exists(fmt.tprintf("/sys/class/net/%s/device", name)), prev_rx = rx, prev_tx = tx}
		}
		ifc.seen = true
		ifc.rx = f32(rx - ifc.prev_rx) / dt if rx >= ifc.prev_rx else 0
		ifc.tx = f32(tx - ifc.prev_tx) / dt if tx >= ifc.prev_tx else 0
		ifc.prev_rx, ifc.prev_tx = rx, tx
		if ifc.physical {
			ifc.up = sysfs_str(fmt.tprintf("/sys/class/net/%s/operstate", name)) == "up"
			trx += ifc.rx; ttx += ifc.tx
		}
	}
	copy(O.net_rx[:], O.net_rx[1:]); O.net_rx[HIST - 1] = trx
	copy(O.net_tx[:], O.net_tx[1:]); O.net_tx[HIST - 1] = ttx
}

n_physical :: proc() -> int {
	n := 0
	for f in O.ifaces[:O.n_ifaces] do if f.physical && f.seen do n += 1
	return n
}

net_height :: proc(_: int) -> f32 { return 270 + f32(n_physical()) * 24 }

draw_netio_card :: proc(r: rl.Rectangle, _: int, live: bool) {
	names := make([dynamic]string, context.temp_allocator)
	for f in O.ifaces[:O.n_ifaces] do if f.physical && f.seen && f.up do append(&names, f.name)
	sub := strings.join(names[:], ", ", context.temp_allocator) if len(names) > 0 else "no link"
	body := mon_head(r, "Network", sub, fmt_rate(O.net_rx[HIST - 1] + O.net_tx[HIST - 1]), NET)
	list_h := f32(n_physical()) * 24
	graph := rl.Rectangle{body.x, body.y, body.width, body.height - list_h - (8 if list_h > 0 else 0)}
	draw_mirror(graph, O.net_rx[:], O.net_tx[:], "Down", "Up", NET, BLUE, live)
	y := graph.y + graph.height + 8
	for f in O.ifaces[:O.n_ifaces] {
		if !f.physical || !f.seen do continue
		rl.DrawCircleV({body.x + 4, y + 12}, 3.5, OK if f.up else DIM)
		text_mid(F.mono, f.name, body.x + 14, y, 24, TEXT if f.up else DIM)
		v := fmt.tprintf("↓ %s   ↑ %s", fmt_rate(f.rx), fmt_rate(f.tx)) if f.up else "link down"
		text_right(F.mono_s, v, body.x + body.width, y, 24, MUTED if f.up else DIM)
		y += 24
	}
}

