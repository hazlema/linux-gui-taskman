package remote_tasks

// Process details drawer: everything /proc exposes about one process, every value click-to-copy.

import "core:fmt"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"
import rl "vendor:raylib"

DRAWER_W :: 400

Field :: struct { label, value: string }
Section :: struct { title: string, fields: [dynamic]Field }

Details :: struct {
	arena:    virtual.Arena,
	pid:      int,
	sections: [dynamic]Section,
	command:  string,
	env:      [dynamic]string,
	env_note: string, // why the environment is unavailable, if it is
	children: [dynamic]int,
	scroll:   f32,
	content:  f32, // laid-out height, for clamping scroll
	env_open: bool,
}

D: Details

NO_ACCESS :: "— (no permission)"

// Re-reads /proc/<pid>/*. Cheap enough to do every sample for the one selected process.
details_load :: proc(pid: int) {
	p, ok := proc_by_pid(pid)
	if !ok do return
	if D.pid != pid {
		D.scroll, D.env_open = 0, false
	}
	virtual.arena_destroy(&D.arena)
	_ = virtual.arena_init_growing(&D.arena)
	context.allocator = virtual.arena_allocator(&D.arena)
	D.pid = pid
	D.sections = make([dynamic]Section)
	D.env = make([dynamic]string)
	D.children = make([dynamic]int)
	D.env_note = ""

	path: [64]u8
	buf: [8192]u8

	status := make(map[string]string)
	if s, sok := read_small(fmt.bprintf(path[:], "/proc/%d/status", pid), buf[:]); sok {
		for line in strings.split_lines_iterator(&s) {
			c := strings.index_byte(line, ':')
			if c < 0 do continue
			status[strings.clone(line[:c])] = strings.clone(strings.trim_space(line[c + 1:]))
		}
	}
	st := status_fields(status)
	kb :: proc(v: string) -> string { // "1234 kB" -> "1.2 MB"
		if v == "" do return "—"
		f := strings.fields(v, context.temp_allocator)
		n, _ := strconv.parse_u64(f[0])
		return strings.clone(fmt_bytes(n * 1024))
	}

	// stat fields after comm (0-based): 15 priority, 16 nice, 11 utime, 12 stime
	prio, nice: string
	ticks := p.ticks
	if s, sok := read_small(fmt.bprintf(path[:], "/proc/%d/stat", pid), buf[:]); sok {
		if rp := strings.last_index_byte(s, ')'); rp > 0 && rp + 2 < len(s) {
			rest := s[rp + 2:]
			i := 0
			for f in strings.fields_iterator(&rest) {
				if i == 15 do prio = strings.clone(f)
				if i == 16 { nice = strings.clone(f); break }
				i += 1
			}
		}
	}

	parent := fmt.aprintf("%d", p.ppid)
	if pp, pok := proc_by_pid(p.ppid); pok do parent = fmt.aprintf("%s (%d)", pp.name, p.ppid)
	state_txt, _ := state_label(p.state)

	sec := Section{title = "Process"}
	add :: proc(s: ^Section, label, value: string) { append(&s.fields, Field{label, value if value != "" else "—"}) }
	add(&sec, "Name", p.name)
	add(&sec, "PID", fmt.aprintf("%d", p.pid))
	add(&sec, "Parent", parent)
	add(&sec, "User", fmt.aprintf("%s  (uid %s)", p.user, st.uids))
	add(&sec, "Group", fmt.aprintf("gid %s", st.gids))
	add(&sec, "State", fmt.aprintf("%s (%c)", state_txt, p.state))
	add(&sec, "Threads", status["Threads"])
	add(&sec, "Nice / priority", fmt.aprintf("%s / %s", nice, prio))
	add(&sec, "Started", fmt.aprintf("%s  (%s ago)", fmt_local(p.started), fmt_age(p.started)))
	add(&sec, "CPU now", fmt.aprintf("%.1f%% of all cores", p.cpu))
	add(&sec, "CPU time", fmt_cpu_time(ticks))
	append(&D.sections, sec)

	sec = Section{title = "Memory"}
	add(&sec, "Resident", kb(status["VmRSS"]))
	add(&sec, "  anonymous", kb(status["RssAnon"]))
	add(&sec, "  file-backed", kb(status["RssFile"]))
	add(&sec, "  shared mem", kb(status["RssShmem"]))
	add(&sec, "Peak resident", kb(status["VmHWM"]))
	add(&sec, "Virtual", kb(status["VmSize"]))
	add(&sec, "Swapped", kb(status["VmSwap"]))
	add(&sec, "Share of RAM", fmt.aprintf("%.2f%%", 100 * f64(p.rss) / f64(max(A.snap.mem_total, 1))))
	append(&D.sections, sec)

	sec = Section{title = "Files & I/O"}
	add(&sec, "Executable", read_link(fmt.bprintf(path[:], "/proc/%d/exe", pid)))
	add(&sec, "Working dir", read_link(fmt.bprintf(path[:], "/proc/%d/cwd", pid)))
	add(&sec, "Open files", count_fds(pid))
	if s, sok := read_small(fmt.bprintf(path[:], "/proc/%d/io", pid), buf[:]); sok && len(s) > 0 {
		rb, wb: u64
		for line in strings.split_lines_iterator(&s) {
			if strings.has_prefix(line, "read_bytes:") do rb, _ = strconv.parse_u64(strings.trim_space(line[11:]))
			if strings.has_prefix(line, "write_bytes:") do wb, _ = strconv.parse_u64(strings.trim_space(line[12:]))
		}
		add(&sec, "Disk read", strings.clone(fmt_bytes(rb)))
		add(&sec, "Disk written", strings.clone(fmt_bytes(wb)))
	} else {
		add(&sec, "Disk I/O", NO_ACCESS)
	}
	add(&sec, "Ctx switches", fmt.aprintf("%s voluntary · %s forced",
		status["voluntary_ctxt_switches"], status["nonvoluntary_ctxt_switches"]))
	if s, sok := read_small(fmt.bprintf(path[:], "/proc/%d/oom_score", pid), buf[:]); sok {
		add(&sec, "OOM score", strings.clone(strings.trim_space(s)))
	}
	if s, sok := read_small(fmt.bprintf(path[:], "/proc/%d/cgroup", pid), buf[:]); sok {
		s = strings.trim_space(s)
		if i := strings.last_index(s, "::"); i >= 0 do s = s[i + 2:]
		add(&sec, "Cgroup", strings.clone(s))
	}
	append(&D.sections, sec)

	D.command = strings.clone(p.command)

	// Environment can be large; read up to 128 KB.
	env_buf := make([]u8, 128 * 1024, context.temp_allocator)
	if s, sok := read_small(fmt.bprintf(path[:], "/proc/%d/environ", pid), env_buf); sok && len(s) > 0 {
		for kv in strings.split_iterator(&s, "\x00") do if kv != "" do append(&D.env, strings.clone(kv))
		if len(s) == len(env_buf) do D.env_note = "(truncated at 128 KB)"
	} else {
		D.env_note = "not readable (another user's process)" if p.user != A.me else "empty"
	}

	for q in A.snap.procs do if q.ppid == pid do append(&D.children, q.pid)
}

Status_Ids :: struct { uids, gids: string }

// "Uid: 1000 1000 1000 1000" -> "1000" when real/effective/saved/fs agree, else all four.
status_fields :: proc(status: map[string]string) -> Status_Ids {
	squash :: proc(v: string) -> string {
		f := strings.fields(v, context.temp_allocator)
		for x in f do if x != f[0] do return strings.clone(strings.join(f, " / ", context.temp_allocator))
		return strings.clone(f[0]) if len(f) > 0 else "?"
	}
	return {squash(status["Uid"]), squash(status["Gid"])}
}

read_link :: proc(path: string) -> string {
	pbuf: [128]u8
	copy(pbuf[:], path)
	out: [4096]u8
	n, err := linux.readlink(cstring(&pbuf[0]), out[:])
	if err != nil do return NO_ACCESS
	return strings.clone(string(out[:n]))
}

count_fds :: proc(pid: int) -> string {
	path: [64]u8
	s := fmt.bprintf(path[:63], "/proc/%d/fd", pid)
	path[len(s)] = 0
	fd, err := linux.open(cstring(&path[0]), {.DIRECTORY})
	if err != nil do return NO_ACCESS
	defer linux.close(fd)
	dents: [16 * 1024]u8
	n := 0
	for {
		got, gerr := linux.getdents(fd, dents[:])
		if gerr != nil || got <= 0 do break
		off := 0
		for d in linux.dirent_iterate_buf(dents[:got], &off) {
			name := linux.dirent_name(d)
			if name != "." && name != ".." do n += 1
		}
	}
	return fmt.aprintf("%d", n)
}

fmt_local :: proc(unix: i64) -> string {
	t := posix.time_t(unix)
	tm: posix.tm
	if posix.localtime_r(&t, &tm) == nil do return "?"
	return fmt.aprintf("%04d-%02d-%02d %02d:%02d:%02d", tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday, tm.tm_hour, tm.tm_min, tm.tm_sec)
}

fmt_cpu_time :: proc(ticks: u64) -> string {
	secs := f64(ticks) / HZ
	if secs < 60 do return fmt.aprintf("%.2fs", secs)
	s := u64(secs)
	if s < 3600 do return fmt.aprintf("%dm %02ds", s / 60, s % 60)
	return fmt.aprintf("%dh %02dm %02ds", s / 3600, s % 3600 / 60, s % 60)
}

copy_all :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	for sec in D.sections {
		fmt.sbprintf(&b, "[%s]\n", sec.title)
		for f in sec.fields do fmt.sbprintf(&b, "%s: %s\n", strings.trim_left_space(f.label), f.value)
		strings.write_byte(&b, '\n')
	}
	fmt.sbprintf(&b, "[Command]\n%s\n", D.command)
	if len(D.env) > 0 {
		strings.write_string(&b, "\n[Environment]\n")
		for e in D.env do fmt.sbprintf(&b, "%s\n", e)
	}
	return strings.to_string(b)
}

// Breaks `s` into lines that fit `w` (character-based; exact for the monospace font).
wrap_mono :: proc(f: rl.Font, s: string, w: f32) -> []string {
	cw := max(measure(f, "M"), 1)
	per := max(int(w / cw), 8)
	lines := make([dynamic]string, context.temp_allocator)
	rest := s
	for len(rest) > 0 {
		n, cut := 0, 0
		for _, i in rest {
			if n == per { cut = i; break }
			n += 1
			cut = len(rest)
		}
		append(&lines, rest[:cut])
		rest = rest[cut:]
	}
	if len(lines) == 0 do append(&lines, "")
	return lines[:]
}

// ---------------------------------------------------------------- drawing

draw_details :: proc(r: rl.Rectangle, live: bool) {
	p, ok := proc_by_pid(D.pid)
	if !ok do return
	card(r)
	mouse := rl.GetMousePosition()
	over := live && rl.CheckCollisionPointRec(mouse, r)

	// fixed header
	x := r.x + 18
	w := r.width - 36
	av := rl.Rectangle{x, r.y + 18, 38, 38}
	rl.DrawRectangleRounded(av, 0.3, 8, avatar_color(p.name))
	initial := strings.to_upper(p.name[:1] if len(p.name) > 0 else "?", context.temp_allocator)
	text(F.title, initial, av.x + (38 - measure(F.title, initial)) / 2, av.y + (38 - fsize(F.title)) / 2, BG)
	text(F.semi_l, fit(F.semi_l, p.name, w - 80), x + 50, r.y + 18, TEXT)
	st_label, _ := state_label(p.state)
	text(F.sans, fit(F.sans, fmt.tprintf("PID %d · %s · %s", p.pid, p.user, st_label), w - 80), x + 50, r.y + 40, MUTED)
	xr := rl.Rectangle{r.x + r.width - 40, r.y + 16, 24, 24}
	xhot := over && rl.CheckCollisionPointRec(mouse, xr)
	text_mid(F.sans, "✕", xr.x + 6, xr.y, xr.height, TEXT if xhot else MUTED)
	if xhot && clicked(.LEFT) { P.detail_open = false; return }

	by := r.y + 70
	bw := (w - 18) / 4
	if live {
		if button({x, by, bw, 30}, "End", true) do ask(p.pid, .SIGTERM)
		if button({x + (bw + 6), by, bw, 30}, "Kill", true) do ask(p.pid, .SIGKILL)
		if button({x + (bw + 6) * 2, by, bw, 30}, "Resume" if p.state == 'T' else "Suspend", false) {
			signal(p.pid, .SIGCONT if p.state == 'T' else .SIGSTOP)
		}
		if button({x + (bw + 6) * 3, by, bw, 30}, "Copy all", false) {
			rl.SetClipboardText(cstr(copy_all()))
			show_toast("Copied all details", false)
		}
	}

	// scrolling body
	body := rl.Rectangle{r.x + 1, by + 44, r.width - 2, r.y + r.height - (by + 44) - 1}
	rl.DrawLineV({r.x + 1, body.y - 1}, {r.x + r.width - 1, body.y - 1}, LINE_SOFT)
	if over && rl.CheckCollisionPointRec(mouse, body) do D.scroll -= rl.GetMouseWheelMove() * 48
	D.scroll = clamp(D.scroll, 0, max(D.content - body.height, 0))
	in_body := over && rl.CheckCollisionPointRec(mouse, body)

	scissor(body)
	defer rl.EndScissorMode()
	y := body.y + 14 - D.scroll
	top := y

	// history charts
	h := A.proc_hist[p.pid] or_else {}
	half := (w - 12) / 2
	mini_chart({x, y, half, 74}, "CPU", fmt.tprintf("%.1f%%", p.cpu), h.cpu[:], 0, CPU)
	mini_chart({x + half + 12, y, half, 74}, "MEMORY", fmt_bytes(p.rss), h.rss[:], 0, MEM)
	y += 88

	label_w: f32 = 118
	val_w := w - label_w - 8
	for sec in D.sections {
		section_title(sec.title, x, y); y += 26
		for f in sec.fields {
			lines := wrap_mono(F.mono, f.value, val_w)
			fh := max(f32(len(lines)) * 17 + 8, 26)
			row := rl.Rectangle{x - 8, y, w + 16, fh}
			if copyable_row(row, in_body, f.label, f.value) {}
			text(F.sans, f.label, x, y + 5, MUTED)
			for l, i in lines do text(F.mono, l, x + label_w, y + 6 + f32(i) * 17, TEXT)
			y += fh
		}
		y += 12
	}

	// command
	section_title("Command", x, y); y += 26
	{
		lines := wrap_mono(F.mono, D.command, w - 20)
		bh := f32(len(lines)) * 17 + 16
		br := rl.Rectangle{x, y, w, bh}
		hot := in_body && rl.CheckCollisionPointRec(mouse, br)
		rl.DrawRectangleRounded(br, 8 / bh, 6, BG)
		rl.DrawRectangleRoundedLinesEx(br, 8 / bh, 6, 1, CPU if hot else LINE_SOFT)
		for l, i in lines do text(F.mono, l, x + 10, y + 8 + f32(i) * 17, MUTED if !hot else TEXT)
		if hot {
			rl.SetMouseCursor(.POINTING_HAND)
			if clicked(.LEFT) { rl.SetClipboardText(cstr(D.command)); show_toast("Copied command", false) }
		}
		y += bh + 18
	}

	// children
	if len(D.children) > 0 {
		section_title(fmt.tprintf("Children (%d)", len(D.children)), x, y); y += 26
		for cpid in D.children {
			c, cok := proc_by_pid(cpid)
			if !cok do continue
			row := rl.Rectangle{x - 8, y, w + 16, 26}
			hot := in_body && rl.CheckCollisionPointRec(mouse, row)
			if hot do rl.DrawRectangleRec(row, rl.Fade(CPU, 0.07))
			text_mid(F.sans, fit(F.sans, c.name, w - 140), x, y, 26, CPU if hot else TEXT)
			s := fmt.tprintf("%d · %.1f%% · %s", c.pid, c.cpu, fmt_bytes(c.rss))
			text_mid(F.mono_s, s, x + w - measure(F.mono_s, s), y, 26, DIM)
			if hot {
				rl.SetMouseCursor(.POINTING_HAND)
				if clicked(.LEFT) { select_pid(c.pid); return }
			}
			y += 26
		}
		y += 12
	}

	// environment (collapsible)
	{
		title := fmt.tprintf("Environment (%d)", len(D.env)) if len(D.env) > 0 else "Environment"
		hr := rl.Rectangle{x - 8, y - 4, w + 16, 26}
		hot := len(D.env) > 0 && in_body && rl.CheckCollisionPointRec(mouse, hr)
		section_title(title, x + (14 if len(D.env) > 0 else 0), y)
		if len(D.env) > 0 {
			ax, ay := x + 2, y + 6
			if D.env_open do rl.DrawTriangle({ax, ay}, {ax + 4, ay + 6}, {ax + 8, ay}, MUTED)
			else do rl.DrawTriangle({ax + 1, ay - 1}, {ax + 1, ay + 7}, {ax + 7, ay + 3}, MUTED)
		}
		if hot {
			rl.SetMouseCursor(.POINTING_HAND)
			if clicked(.LEFT) do D.env_open = !D.env_open
		}
		y += 26
		if D.env_note != "" { text(F.sans, D.env_note, x, y, DIM); y += 22 }
		if D.env_open {
			for e in D.env {
				lines := wrap_mono(F.mono_s, e, w)
				eh := f32(len(lines)) * 15 + 8
				row := rl.Rectangle{x - 8, y, w + 16, eh}
				eq := strings.index_byte(e, '=')
				copyable_row(row, in_body, e[:eq] if eq > 0 else "variable", e)
				for l, i in lines {
					col := TEXT
					if i == 0 && eq > 0 && eq < len(l) {
						text(F.mono_s, l[:eq + 1], x, y + 4, CPU)
						text(F.mono_s, l[eq + 1:], x + measure(F.mono_s, l[:eq + 1]), y + 4, TEXT)
						continue
					}
					text(F.mono_s, l, x, y + 4 + f32(i) * 15, col)
				}
				y += eh
			}
		}
	}
	y += 20
	D.content = y - top + 14

	// scrollbar
	if D.content > body.height {
		th := max(body.height * body.height / D.content, 30)
		ty := body.y + (body.height - th) * D.scroll / (D.content - body.height)
		rl.DrawRectangleRounded({r.x + r.width - 8, ty + 2, 4, th - 4}, 1, 6, LINE)
	}
}

// Hover highlight + click to copy. Returns true when copied.
copyable_row :: proc(row: rl.Rectangle, live: bool, label, value: string) -> bool {
	hot := live && rl.CheckCollisionPointRec(rl.GetMousePosition(), row)
	if !hot do return false
	rl.DrawRectangleRounded(row, 6 / row.height, 6, rl.Fade(CPU, 0.07))
	hint := "click to copy"
	text(F.mono_s, hint, row.x + row.width - 8 - measure(F.mono_s, hint), row.y + row.height - 15, DIM)
	rl.SetMouseCursor(.POINTING_HAND)
	if clicked(.LEFT) {
		rl.SetClipboardText(cstr(value))
		show_toast(fmt.tprintf("Copied %s", strings.trim_left_space(label)), false)
		return true
	}
	return false
}

section_title :: proc(title: string, x, y: f32) {
	text(F.mono_s, strings.to_upper(title, context.temp_allocator), x, y + 2, DIM)
}

mini_chart :: proc(r: rl.Rectangle, title, value: string, data: []f32, peak_min: f32, col: rl.Color) {
	rl.DrawRectangleRounded(r, 8 / r.height, 6, BG2)
	text(F.mono_s, title, r.x + 10, r.y + 8, MUTED)
	text(F.semi, value, r.x + r.width - 10 - measure(F.semi, value), r.y + 7, TEXT)
	plot := rl.Rectangle{r.x + 10, r.y + 28, r.width - 20, r.height - 36}
	peak := peak_min
	for v in data do peak = max(peak, v)
	if peak <= 0 do peak = 1
	peak *= 1.15
	area(plot, data, peak, col)
}

// Area chart with a gradient fill, one column per pixel.
area :: proc(plot: rl.Rectangle, data: []f32, peak: f32, col: rl.Color) {
	n := len(data)
	if n < 2 do return
	step := plot.width / f32(n - 1)
	ys := make([]f32, n, context.temp_allocator)
	for v, i in data do ys[i] = plot.y + plot.height * (1 - clamp(v / peak, 0, 1))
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

