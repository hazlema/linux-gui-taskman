package remote_tasks

// Processes page: sortable/searchable process table + details drawer (details.odin).

import "core:fmt"
import "core:slice"
import "core:strings"
import rl "vendor:raylib"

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

Procs_Page :: struct {
	search:      Text_Field,
	rows:        [dynamic]int, // visible order, indices into A.snap.procs
	held:        map[int]int,  // pid -> row position while the pointer is over the table
	sort:        Sort_Key,
	desc:        bool,
	hide_kernel: bool,
	kernel_hidden: int,
	selected:    int,
	detail_open: bool,
	scroll:      f32,
	bar_drag:    bool,
	bar_grab:    f32,
	scroll_to:   int, // pid to bring into view on the next draw
}

P: Procs_Page

procs_init :: proc() {
	P.sort, P.desc, P.hide_kernel = .Cpu, true, true
}

procs_after_sample :: proc() {
	if P.selected != 0 && P.selected not_in A.index { P.selected = 0; P.detail_open = false }
	if P.detail_open && P.selected != 0 do details_load(P.selected)
}

procs_escape :: proc() {
	if P.detail_open do P.detail_open = false
	else do P.selected = 0
}

// Selects a process; opens (or keeps) the details drawer.
select_pid :: proc(pid: int, open := true) {
	P.selected = pid
	P.detail_open = open
	if open do details_load(pid)
}

// Jump to Processes with `pid` selected, visible (filters relaxed if they hide it) and in view.
show_process :: proc(pid: int) {
	p, ok := proc_by_pid(pid)
	if !ok { show_toast(fmt.tprintf("PID %d is no longer running", pid), true); return }
	go_tab(.Processes)
	q := strings.to_lower(field_text(&P.search), context.temp_allocator)
	if !match_terms(p.hay, strings.fields(q, context.temp_allocator)) do P.search.n = 0
	if p.kernel && P.hide_kernel do P.hide_kernel = false
	select_pid(pid)
	P.scroll_to = pid
}

build_rows :: proc(hold: bool) {
	clear(&P.rows)
	q := strings.to_lower(strings.trim_space(field_text(&P.search)), context.temp_allocator)
	terms := strings.fields(q, context.temp_allocator)
	P.kernel_hidden = 0
	for p, i in A.snap.procs {
		if P.hide_kernel && p.kernel { P.kernel_hidden += 1; continue }
		if !match_terms(p.hay, terms) do continue
		append(&P.rows, i)
	}
	if hold && len(P.held) > 0 {
		slice.sort_by(P.rows[:], proc(a, b: int) -> bool {
			pa, pb := A.snap.procs[a].pid, A.snap.procs[b].pid
			ia := P.held[pa] or_else 1 << 30
			ib := P.held[pb] or_else 1 << 30
			return ia < ib if ia != ib else pa < pb
		})
	} else {
		slice.sort_by(P.rows[:], less)
	}
	clear(&P.held)
	for r, i in P.rows do P.held[A.snap.procs[r].pid] = i
}

less :: proc(ai, bi: int) -> bool {
	a, b := &A.snap.procs[ai], &A.snap.procs[bi]
	c: int
	switch P.sort {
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
	return c > 0 if P.desc else c < 0
}

cmp :: proc(a, b: $T) -> int { return -1 if a < b else (1 if a > b else 0) }

draw_processes :: proc(area: rl.Rectangle, live: bool) {
	mouse := rl.GetMousePosition()
	drawer := P.detail_open && P.selected != 0
	left_w := area.width - (DRAWER_W + 16 if drawer else 0)
	table := rl.Rectangle{area.x, area.y + 216, left_w, area.height - 216}
	hovering_table := live && rl.CheckCollisionPointRec(mouse, table)
	build_rows(hovering_table && P.scroll_to == 0)
	if live && focus_field == nil do procs_keys(table)

	sub := fmt.tprintf("Showing %d of %d processes", len(P.rows), len(A.snap.procs))
	if P.hide_kernel && P.kernel_hidden > 0 do sub = fmt.tprintf("%s · %d kernel threads hidden", sub, P.kernel_hidden)
	if hovering_table do sub = fmt.tprintf("%s · order held while hovering", sub)
	if A.paused do sub = fmt.tprintf("%s · PAUSED", sub)
	page_head(area, "Processes", sub)
	field_draw(&P.search, {area.x + area.width - 380, area.y + 2, 380, 36}, "Search name, PID, user, command…  ( / )", live)
	if toggle({area.x, area.y + 62, 0, 24}, "Hide kernel threads", P.hide_kernel) do P.hide_kernel = !P.hide_kernel

	cw := (left_w - 16) / 2
	chart({area.x, area.y + 100, cw, 100}, "CPU", fmt.tprintf("%.1f%%", A.snap.cpu_total), A.cpu_hist[:], CPU)
	chart({area.x + cw + 16, area.y + 100, cw, 100}, "MEMORY",
		fmt.tprintf("%s / %s", fmt_bytes(A.snap.mem_used), fmt_bytes(A.snap.mem_total)), A.mem_hist[:], MEM)

	draw_table(table, live)
	if drawer do draw_details({area.x + area.width - DRAWER_W, area.y + 100, DRAWER_W, area.height - 100}, live)
}

col_widths :: proc(total: f32) -> [len(COLUMNS)]f32 {
	w: [len(COLUMNS)]f32
	fixed: f32
	for c, i in COLUMNS { w[i] = c.w; fixed += c.w }
	// Narrow (details open): drop Age, then Trend, before squeezing names.
	for drop in ([2]Sort_Key{.Started, .Trend}) {
		if total - fixed >= 380 do break
		for c, i in COLUMNS do if c.key == drop { fixed -= w[i]; w[i] = 0 }
	}
	flex := max(total - fixed, 200)
	w[0] = max(flex * 0.38, min(flex * 0.62, 170)) // names stay readable when the table is narrow
	w[len(COLUMNS) - 1] = flex - w[0]
	return w
}

draw_table :: proc(r: rl.Rectangle, live: bool) {
	card(r)
	inner := rl.Rectangle{r.x + 1, r.y + 1, r.width - 12, r.height - 2}
	ws := col_widths(inner.width - 16)
	mouse := rl.GetMousePosition()

	x := inner.x + 8
	for c, i in COLUMNS {
		if ws[i] == 0 do continue
		if head_cell({x, inner.y, ws[i], HEAD_H}, c.title, P.sort == c.key, P.desc, c.right, live && c.key != .Trend) {
			if P.sort == c.key do P.desc = !P.desc
			else { P.sort = c.key; P.desc = c.key == .Cpu || c.key == .Mem || c.key == .Started }
			clear(&P.held) // a deliberate re-sort overrides the hover hold
		}
		x += ws[i]
	}
	rl.DrawLineV({inner.x, inner.y + HEAD_H}, {inner.x + inner.width + 10, inner.y + HEAD_H}, LINE_SOFT)

	body := rl.Rectangle{inner.x, inner.y + HEAD_H, inner.width, inner.height - HEAD_H}
	content := f32(len(P.rows)) * ROW_H
	if P.scroll_to != 0 {
		for ri, i in P.rows do if A.snap.procs[ri].pid == P.scroll_to { P.scroll = f32(i) * ROW_H - body.height / 2 + ROW_H / 2; break }
		P.scroll_to = 0
	}
	if live && rl.CheckCollisionPointRec(mouse, r) do P.scroll -= rl.GetMouseWheelMove() * ROW_H * 3
	P.scroll = clamp(P.scroll, 0, max(content - body.height, 0))

	if len(P.rows) == 0 {
		msg := "No processes match those filters."
		text(F.sans, msg, body.x + (body.width - measure(F.sans, msg)) / 2, body.y + 40, MUTED)
	}

	max_rss: u64 = 1
	for i in P.rows do max_rss = max(max_rss, A.snap.procs[i].rss)

	scissor({body.x, body.y, body.width + 10, body.height})
	first := int(P.scroll / ROW_H)
	last := min(len(P.rows), first + int(body.height / ROW_H) + 2)
	for ri in first ..< last {
		p := &A.snap.procs[P.rows[ri]]
		y := body.y + f32(ri) * ROW_H - P.scroll
		rr := rl.Rectangle{body.x, y, body.width + 10, ROW_H}
		hot := live && !P.bar_drag && rl.CheckCollisionPointRec(mouse, rr) && rl.CheckCollisionPointRec(mouse, body)
		if p.pid == P.selected {
			rl.DrawRectangleRec(rr, rl.Fade(CPU, 0.12))
			rl.DrawRectangleRec({rr.x, rr.y, 3, rr.height}, CPU)
		} else if hot {
			rl.DrawRectangleRec(rr, rl.Fade(CPU, 0.05))
		}
		rl.DrawLineV({rr.x, y + ROW_H}, {rr.x + rr.width, y + ROW_H}, rl.Fade(LINE_SOFT, 0.6))
		draw_row(p, inner.x + 8, y, ws, max_rss)
		if hot && clicked(.LEFT) do select_pid(p.pid)
		if hot && clicked(.RIGHT) {
			P.selected = p.pid
			proc_menu(p.pid)
		}
	}
	rl.EndScissorMode()

	P.scroll = scrollbar({r.x + r.width - 10, body.y + 4, 6, body.height - 8}, P.scroll, content, body.height, &P.bar_drag, &P.bar_grab, live)
}

proc_menu :: proc(pid: int) {
	p, _ := proc_by_pid(pid)
	menu_begin(fmt.tprintf("%s · %d", p.name, pid))
	menu_add("Details", .Proc_Details, n = pid)
	menu_add("Show its sockets", .Net_Filter, s = fmt.tprintf("%d", pid))
	menu_add("Show its logs", .Log_Pid, s = fmt.tprintf("%d", pid))
	menu_add("Copy PID", .Copy, s = fmt.tprintf("%d", pid), sep = true)
	menu_add("Copy command", .Copy, s = p.command)
	menu_add_proc_actions(pid)
}

draw_row :: proc(p: ^Proc, x0, y: f32, ws: [len(COLUMNS)]f32, max_rss: u64) {
	x := x0
	for c, i in COLUMNS {
		w := ws[i]
		if w == 0 do continue
		cx := x + 8
		cw := w - 16
		switch c.key {
		case .Name:
			avatar(cx, y + 6, 20, p.name)
			tag := ""
			if p.pid == own_pid() && cw > 170 do tag = "THIS APP"
			text_mid(F.sans, fit(F.sans, p.name, cw - 28 - (measure(F.mono_s, tag) + 14 if tag != "" else 0)), cx + 28, y, ROW_H, TEXT)
			if tag != "" {
				tx := cx + 28 + measure(F.sans, p.name) + 8
				tr := rl.Rectangle{tx, y + 9, measure(F.mono_s, tag) + 10, 15}
				rl.DrawRectangleRounded(tr, 0.4, 4, rl.Fade(OK, 0.18))
				text_mid(F.mono_s, tag, tr.x + 5, tr.y, tr.height, OK)
			}
		case .Pid:
			text_right(F.mono, fmt.tprintf("%d", p.pid), cx + cw, y, ROW_H, TEXT)
		case .User:
			text_mid(F.mono, fit(F.mono, p.user, cw), cx, y, ROW_H, TEXT if p.user == A.me else DIM)
		case .State:
			label, col := state_label(p.state)
			rl.DrawCircleV({cx + 4, y + ROW_H / 2}, 3.5, col)
			text_mid(F.sans, label, cx + 14, y, ROW_H, MUTED)
		case .Cpu:
			hot := p.cpu >= 25
			meter(cx, y, cw, fmt.tprintf("%.1f%%", p.cpu), p.cpu / 100, DANGER if hot else CPU, DANGER if hot else TEXT)
		case .Trend:
			h := A.proc_hist[p.pid] or_else {}
			spark({cx, y + 7, min(cw, 70), ROW_H - 14}, h.cpu[HIST - SPARK:], DANGER if p.cpu >= 25 else CPU)
		case .Mem:
			meter(cx, y, cw, fmt_bytes(p.rss), f32(p.rss) / f32(max_rss), MEM, TEXT)
		case .Started:
			text_right(F.mono, fmt_age(p.started), cx + cw, y, ROW_H, DIM)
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
	text_right(F.mono, label, x + w, y, ROW_H, fg)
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

procs_keys :: proc(table: rl.Rectangle) {
	if len(P.rows) == 0 do return
	cur := -1
	for r, i in P.rows do if A.snap.procs[r].pid == P.selected { cur = i; break }
	page := int((table.height - HEAD_H) / ROW_H) - 1
	next := cur
	if hit_rep(.DOWN) do next = cur + 1
	if hit_rep(.UP) do next = max(cur - 1, 0)
	if hit_rep(.PAGE_DOWN) do next = cur + page
	if hit_rep(.PAGE_UP) do next = max(cur - page, 0)
	if hit(.HOME) do next = 0
	if hit(.END) do next = len(P.rows) - 1
	if next != cur {
		next = clamp(next, 0, len(P.rows) - 1)
		select_pid(A.snap.procs[P.rows[next]].pid, P.detail_open)
		body_h := table.height - HEAD_H - 2
		top := f32(next) * ROW_H
		if top < P.scroll do P.scroll = top
		if top + ROW_H > P.scroll + body_h do P.scroll = top + ROW_H - body_h
	}
	if P.selected != 0 && (hit(.ENTER) || hit(.KP_ENTER)) do select_pid(P.selected)
	if P.selected != 0 && hit(.DELETE) do ask(P.selected, .SIGKILL if hit_shift(.DELETE) else .SIGTERM)
}
