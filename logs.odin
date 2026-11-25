package remote_tasks

// Logs page. A reader thread follows `journalctl -f -o json` (or `tail -F /var/log/syslog` when
// there is no journal) into a pending queue; the UI thread drains it into a ring each frame.
// Enter in the search box runs a deep search over the whole journal (`journalctl -g`).

import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import os "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import "core:thread"
import "core:time"
import rl "vendor:raylib"

LOG_MAX     :: 10000
LOG_BACKLOG :: "1500"
LOG_ROW     :: 24
RATE_SECS   :: 120
JOURNAL_FIELDS :: "MESSAGE,PRIORITY,SYSLOG_IDENTIFIER,_COMM,_PID,SYSLOG_PID,_SYSTEMD_UNIT,_TRANSPORT,_UID"

PRI_LABEL := [8]string{"EMERG", "ALERT", "CRIT", "ERR", "WARN", "NOTICE", "INFO", "DEBUG"}
LEVEL_COLORS := [5]rl.Color{DANGER, AMBER, MEM, CPU, DIM} // err, warn, notice, info, debug
LEVEL_NAMES  := [5]string{"Error", "Warning", "Notice", "Info", "Debug"}
level_of :: proc(pri: u8) -> int { return 0 if pri <= 3 else min(4, int(pri) - 3) }

Log_Entry :: struct {
	id:   u64,
	t:    i64, // unix ms
	pri:  u8,
	pid:  int,
	uid:  int, // -1 unknown
	src:  string,
	unit: string,
	msg:  string,
	hay:  string, // lowercased "src msg unit pid"
	mem:  []u8,   // single allocation backing the strings above
}

Logs_Page :: struct {
	// shared with the reader thread
	mu:        sync.Mutex,
	pending:   [dynamic]Log_Entry,
	deep_in:   [dynamic]Log_Entry,
	deep_done: bool,
	deep_err:  string,
	seq:       u64,
	status:    string,
	source:    string, // "journal", a file path, or ""
	proc_:     os.Process,
	running:   bool,
	// UI thread
	all:       [dynamic]Log_Entry,
	deep:      [dynamic]Log_Entry,
	in_deep:   bool,
	deep_busy: bool,
	deep_q:    string,
	search:    Text_Field,
	level:     int, // max priority shown: 3..7
	src_f:     string,
	follow:    bool,
	rows:      [dynamic]int,
	dirty:     bool,
	scroll:    f32,
	bar_drag:  bool,
	bar_grab:  f32,
	selected:  u64,
	detail:    bool,
	unseen:    int, // new lines while not following
	center_on: u64, // entry id to scroll to on next draw
	strs:      virtual.Arena, // src_f / deep_q / status strings
	det_scroll: f32,
	deep_wait: bool,
	deep_at:   time.Tick,
}

L: Logs_Page

// ---------------------------------------------------------------- reader thread

logs_start :: proc() {
	L.level, L.follow = 7, true
	L.dirty = true
	if !has_journal_access() {
		L.status = "Only your own logs are visible. Add yourself to the systemd-journal group to see system logs."
	}
	r, w, err := os.pipe()
	if err != nil { L.status = "Couldn't create a pipe for the log reader"; return }
	cmd := []string{"journalctl", "-f", "-o", "json", "-n", LOG_BACKLOG, "--no-pager", "--output-fields=" + JOURNAL_FIELDS}
	p, perr := os.process_start({command = cmd, stdout = w})
	if perr == nil {
		L.source = "journal"
	} else {
		file := ""
		for f in ([2]string{"/var/log/syslog", "/var/log/messages"}) do if os.exists(f) { file = f; break }
		if file == "" { L.status = "No journalctl and no syslog file found"; os.close(r); os.close(w); return }
		p, perr = os.process_start({command = {"tail", "-n", LOG_BACKLOG, "-F", file}, stdout = w})
		if perr != nil { L.status = "Couldn't start tail"; os.close(r); os.close(w); return }
		L.source = file
	}
	os.close(w) // the child owns the write end now
	L.proc_ = p
	L.running = true
	thread.create_and_start_with_data(r, reader, self_cleanup = true)
}

logs_stop :: proc() {
	if L.running do _ = os.process_kill(L.proc_)
}

reader :: proc(data: rawptr) {
	r := cast(^os.File)data
	journal := L.source == "journal"
	buf: [64 * 1024]u8
	line := make([dynamic]u8)
	last_wake := time.tick_now()
	for !sync.atomic_load(&quit) {
		n, err := os.read(r, buf[:])
		if n <= 0 || err != nil do break
		batch := make([dynamic]Log_Entry, context.temp_allocator)
		for b in buf[:n] {
			if b != '\n' { append(&line, b); continue }
			e: Log_Entry
			ok: bool
			if journal do e, ok = parse_journal(string(line[:]))
			else do e, ok = parse_syslog(string(line[:]))
			clear(&line)
			if ok do append(&batch, e)
		}
		if len(batch) > 0 {
			sync.mutex_lock(&L.mu)
			for &e in batch { L.seq += 1; e.id = L.seq; append(&L.pending, e) }
			sync.mutex_unlock(&L.mu)
			// wake the UI at most ~8x/s so a log storm doesn't pin a core
			if time.tick_since(last_wake) > 120 * time.Millisecond {
				glfwPostEmptyEvent()
				last_wake = time.tick_now()
			}
		}
		free_all(context.temp_allocator)
	}
	glfwPostEmptyEvent()
}

make_entry :: proc(t: i64, pri: u8, pid, uid: int, src, unit, msg: string) -> Log_Entry {
	hay_src := fmt.tprintf("%s %s %s %d", src, msg, unit, pid)
	mem := make([]u8, len(src) + len(unit) + len(msg) + len(hay_src))
	o := 0
	put :: proc(mem: []u8, o: ^int, s: string) -> string {
		copy(mem[o^:], s)
		out := string(mem[o^:o^ + len(s)])
		o^ += len(s)
		return out
	}
	e := Log_Entry{t = t, pri = pri, pid = pid, uid = uid, mem = mem}
	e.src = put(mem, &o, src)
	e.unit = put(mem, &o, unit)
	e.msg = put(mem, &o, msg)
	hay := mem[o:o + len(hay_src)]
	for c, i in transmute([]u8)hay_src do hay[i] = c + 32 if c >= 'A' && c <= 'Z' else c
	e.hay = string(hay)
	return e
}

free_entry :: proc(e: ^Log_Entry) { delete(e.mem) }

parse_journal :: proc(line: string) -> (Log_Entry, bool) {
	v, err := json.parse_string(line, allocator = context.temp_allocator)
	if err != nil do return {}, false
	obj, ok := v.(json.Object)
	if !ok do return {}, false
	str :: proc(o: json.Object, k: string) -> string {
		if s, sok := o[k].(json.String); sok do return s
		return ""
	}
	num :: proc(o: json.Object, k: string, def: int) -> int {
		n, ok := strconv.parse_int(str(o, k))
		return n if ok else def
	}
	msg := str(obj, "MESSAGE")
	if arr, aok := obj["MESSAGE"].(json.Array); aok { // non-UTF-8 messages arrive as byte arrays
		b := make([]u8, len(arr), context.temp_allocator)
		for x, i in arr do if f, fok := x.(json.Float); fok do b[i] = u8(f)
		msg = string(b)
	}
	us, _ := strconv.parse_i64(str(obj, "__REALTIME_TIMESTAMP"))
	src := str(obj, "SYSLOG_IDENTIFIER")
	if src == "" do src = str(obj, "_COMM")
	if src == "" do src = "kernel" if str(obj, "_TRANSPORT") == "kernel" else "unknown"
	pid := num(obj, "_PID", 0)
	if pid == 0 do pid = num(obj, "SYSLOG_PID", 0)
	return make_entry(us / 1000, u8(num(obj, "PRIORITY", 6)), pid, num(obj, "_UID", -1), src, str(obj, "_SYSTEMD_UNIT"), msg), true
}

// "Nov  5 13:46:01 host ident[123]: message" or "2026-11-05T13:46:01.123+00:00 host ident[123]: msg"
parse_syslog :: proc(line: string) -> (Log_Entry, bool) {
	rest := line
	ts: i64
	if len(rest) > 20 && rest[4] == '-' && rest[10] == 'T' {
		sp := strings.index_byte(rest, ' ')
		if sp < 0 do return {}, false
		ts = parse_rfc3339_ms(rest[:sp])
		rest = rest[sp + 1:]
	} else if len(rest) > 16 {
		ts = parse_bsd_ms(rest[:15])
		rest = rest[16:]
	} else do return {}, false
	sp := strings.index_byte(rest, ' ') // host
	if sp < 0 do return {}, false
	rest = rest[sp + 1:]
	colon := strings.index(rest, ": ")
	if colon < 0 do return {}, false
	tag := rest[:colon]
	msg := rest[colon + 2:]
	pid := 0
	if lb := strings.index_byte(tag, '['); lb >= 0 && strings.has_suffix(tag, "]") {
		pid, _ = strconv.parse_int(tag[lb + 1:len(tag) - 1])
		tag = tag[:lb]
	}
	return make_entry(ts if ts != 0 else time.time_to_unix(time.now()) * 1000, guess_priority(msg), pid, -1, tag, "", msg), true
}

guess_priority :: proc(msg: string) -> u8 {
	m := strings.to_lower(msg, context.temp_allocator)
	for w in ([3]string{"fatal", "panic", "critical"}) do if strings.contains(m, w) do return 2
	for w in ([3]string{"error", "failed", "failure"}) do if strings.contains(m, w) do return 3
	if strings.contains(m, "warn") do return 4
	return 6
}

parse_rfc3339_ms :: proc(s: string) -> i64 {
	t, _, consumed := time.rfc3339_to_time_and_offset(s)
	return time.time_to_unix_nano(t) / 1e6 if consumed > 0 else 0
}

parse_bsd_ms :: proc(s: string) -> i64 { // "Nov  5 13:46:01", current year, local time
	MONTHS :: "JanFebMarAprMayJunJulAugSepOctNovDec"
	mi := strings.index(MONTHS, s[:3])
	if mi < 0 do return 0
	day, _ := strconv.parse_int(strings.trim_space(s[4:6]))
	h, _ := strconv.parse_int(s[7:9]); m, _ := strconv.parse_int(s[10:12]); sec, _ := strconv.parse_int(s[13:15])
	now := posix.time(nil)
	tm: posix.tm
	posix.localtime_r(&now, &tm)
	tm.tm_mon, tm.tm_mday, tm.tm_hour, tm.tm_min, tm.tm_sec = i32(mi / 3), i32(day), i32(h), i32(m), i32(sec)
	tm.tm_isdst = -1
	return i64(posix.mktime(&tm)) * 1000
}

has_journal_access :: proc() -> bool {
	if linux.getuid() == 0 do return true
	buf: [64 * 1024]u8
	data, ok := read_small("/etc/group", buf[:])
	if !ok do return false
	gid := u32(linux.getgid())
	for line in strings.split_lines_iterator(&data) {
		f := strings.split(line, ":", context.temp_allocator)
		if len(f) < 4 do continue
		if f[0] != "adm" && f[0] != "systemd-journal" && f[0] != "wheel" do continue
		g, _ := strconv.parse_uint(f[2])
		if u32(g) == gid do return true
		for m in strings.split(f[3], ",", context.temp_allocator) do if m == A.me do return true
	}
	return false
}

// ---------------------------------------------------------------- deep search (whole journal)

Deep_Req :: struct { q: string, pri: int, ident: string }

logs_deep_search :: proc() {
	q := strings.trim_space(field_text(&L.search))
	if L.source != "journal" { show_toast("Deep search needs the systemd journal", true); return }
	if L.deep_busy do return
	L.deep_busy = true
	a := virtual.arena_allocator(&L.strs)
	L.deep_q = strings.clone(q, a)
	req := new(Deep_Req)
	req^ = {strings.clone(q), L.level, strings.clone(L.src_f)}
	thread.create_and_start_with_data(req, deep_worker, self_cleanup = true)
}

deep_worker :: proc(data: rawptr) {
	req := cast(^Deep_Req)data
	defer { delete(req.q); delete(req.ident); free(req) }
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "journalctl", "-o", "json", "--no-pager", "-r", "--output-fields=" + JOURNAL_FIELDS, "-n", "2000")
	// Plain words are a case-insensitive grep; "-word" excludes aren't journalctl syntax, so they
	// are applied afterwards by the normal live filter.
	inc := make([dynamic]string, context.temp_allocator)
	for w in strings.fields(req.q, context.temp_allocator) do if !strings.has_prefix(w, "-") do append(&inc, w)
	if len(inc) > 0 do append(&args, "-g", strings.join(inc[:], " ", context.temp_allocator), "--case-sensitive=false")
	if req.pri < 7 do append(&args, "-p", fmt.tprintf("%d", req.pri))
	if req.ident != "" do append(&args, "-t", req.ident)
	_, out, errb, err := os.process_exec({command = args[:]}, context.temp_allocator)
	entries := make([dynamic]Log_Entry)
	s := string(out)
	for line in strings.split_lines_iterator(&s) {
		if e, ok := parse_journal(line); ok do append(&entries, e)
	}
	msg := ""
	if err != nil do msg = "Couldn't run journalctl"
	else if len(entries) == 0 {
		e := strings.trim_space(string(errb))
		if e != "" && !strings.contains(e, "No entries") do msg = strings.clone(e)
	}
	sync.mutex_lock(&L.mu)
	for i := len(entries) - 1; i >= 0; i -= 1 { // -r gave newest first; show oldest first like live
		L.seq += 1
		entries[i].id = L.seq
		append(&L.deep_in, entries[i])
	}
	L.deep_done, L.deep_err = true, msg
	sync.mutex_unlock(&L.mu)
	delete(entries)
	glfwPostEmptyEvent()
}

// ---------------------------------------------------------------- UI thread

// Moves reader output into the ring. Called once per frame.
logs_pump :: proc() {
	sync.mutex_lock(&L.mu)
	added := len(L.pending)
	if added > 0 {
		append(&L.all, ..L.pending[:])
		clear(&L.pending)
	}
	if L.deep_done {
		for &e in L.deep do free_entry(&e)
		clear(&L.deep)
		append(&L.deep, ..L.deep_in[:])
		clear(&L.deep_in)
		L.deep_done, L.deep_busy, L.in_deep, L.dirty = false, false, true, true
		L.follow = false
		L.scroll = 1e9 // newest match at the bottom
		if L.deep_err != "" { show_toast(L.deep_err, true); delete(L.deep_err); L.deep_err = "" }
	}
	sync.mutex_unlock(&L.mu)
	if added > 0 {
		if len(L.all) > LOG_MAX {
			drop := len(L.all) - LOG_MAX + 500 // trim in chunks
			for &e in L.all[:drop] do free_entry(&e)
			copy(L.all[:], L.all[drop:])
			resize(&L.all, len(L.all) - drop)
		}
		if !L.in_deep {
			L.dirty = true
			if !L.follow do L.unseen += added
		}
	}
}

logs_recent_errors :: proc() -> int {
	since := time.time_to_unix(time.now()) * 1000 - 5 * 60 * 1000
	n := 0
	#reverse for e in L.all {
		if e.t < since do break
		if e.pri <= 3 do n += 1
	}
	return n
}

logs_set_source :: proc(src: string) {
	a := virtual.arena_allocator(&L.strs)
	L.src_f = strings.clone(src, a)
	L.dirty = true
}

logs_show_nearby :: proc(id: u64) {
	L.search.n = 0
	L.level, L.src_f = 7, ""
	if L.in_deep {
		// the entry may only exist in the deep results; stay there but clear filters
	}
	L.follow = false
	L.dirty = true
	L.center_on = id
	L.selected = id
}

logs_escape :: proc() {
	if L.detail do L.detail = false
	else if L.in_deep do logs_back_to_live()
	else if L.src_f != "" || L.level != 7 || L.search.n > 0 { L.src_f, L.level, L.search.n = "", 7, 0; L.dirty = true }
	else do L.selected = 0
}

logs_back_to_live :: proc() {
	L.in_deep = false
	L.follow = true
	L.dirty = true
	L.unseen = 0
}

view :: proc() -> ^[dynamic]Log_Entry { return &L.deep if L.in_deep else &L.all }

find_log :: proc(id: u64) -> ^Log_Entry {
	v := view()
	// ids increase monotonically within a list: binary search
	lo, hi := 0, len(v) - 1
	for lo <= hi {
		mid := (lo + hi) / 2
		if v[mid].id == id do return &v[mid]
		if v[mid].id < id do lo = mid + 1
		else do hi = mid - 1
	}
	return nil
}

Query :: struct { inc, exc: []string }

log_query :: proc() -> Query {
	q := strings.to_lower(strings.trim_space(field_text(&L.search)), context.temp_allocator)
	inc := make([dynamic]string, context.temp_allocator)
	exc := make([dynamic]string, context.temp_allocator)
	for w in strings.fields(q, context.temp_allocator) {
		if len(w) > 1 && w[0] == '-' do append(&exc, w[1:])
		else do append(&inc, w)
	}
	return {inc[:], exc[:]}
}

build_log_rows :: proc() {
	@(static) last_q: [256]u8
	@(static) last_n: int
	qs := field_text(&L.search)
	if qs != string(last_q[:last_n]) { L.dirty = true; last_n = copy(last_q[:], qs) }
	if !L.dirty do return
	L.dirty = false
	clear(&L.rows)
	q := log_query()
	v := view()
	outer: for &e, i in v {
		if int(e.pri) > L.level do continue
		if L.src_f != "" && e.src != L.src_f do continue
		for t in q.inc do if !strings.contains(e.hay, t) do continue outer
		for t in q.exc do if strings.contains(e.hay, t) do continue outer
		append(&L.rows, i)
	}
}

// ---------------------------------------------------------------- page

draw_logs :: proc(area: rl.Rectangle, live: bool) {
	build_log_rows()
	mouse := rl.GetMousePosition()

	src_label := "systemd journal" if L.source == "journal" else L.source
	sub := fmt.tprintf("%s · %d lines loaded · %s", src_label, len(L.all), "following" if L.follow else "paused scroll")
	if L.source == "" do sub = L.status if L.status != "" else "Starting…"
	page_head(area, "Logs", sub)
	if field_draw(&L.search, {area.x + area.width - 440, area.y + 2, 440, 36}, "Filter live logs…  -word excludes · Enter searches full journal", live) {
		// Input-method chars trail their key events; give the rest of the query a moment to land.
		L.deep_at = time.tick_now()
		L.deep_wait = true
		thread.create_and_start(proc() { time.sleep(170 * time.Millisecond); glfwPostEmptyEvent() }, self_cleanup = true)
	}
	if L.deep_wait && time.tick_since(L.deep_at) >= 150 * time.Millisecond {
		L.deep_wait = false
		logs_deep_search()
	}

	// top cards
	ty := area.y + 60
	th: f32 = 150
	aw := area.width * 0.6
	draw_activity({area.x, ty, aw, th})
	draw_sources({area.x + aw + 16, ty, area.width - aw - 16, th}, live)

	// filter row
	fy := ty + th + 14
	fx := area.x
	level_idx := clamp(L.level - 3, 0, 4)
	if p, w := chips(fx, fy, {"Errors", "Warnings+", "Notice+", "Info+", "Everything"}, level_idx, live); true {
		if p >= 0 { L.level = p + 3; L.dirty = true }
		fx += w + 12
	}
	if L.src_f != "" {
		if c, w := pill(fx, fy, fmt.tprintf("Source: %s", L.src_f), CPU, live); true {
			if c { L.src_f = ""; L.dirty = true }
			fx += w + 12
		}
	}
	if toggle({fx, fy + 3, 0, 24}, "Follow", L.follow) {
		L.follow = !L.follow
		if L.follow do L.unseen = 0
	}
	fx += toggle_w("Follow") + 16
	deep_label := "Searching…" if L.deep_busy else "Search full journal"
	dw := measure(F.sans, deep_label) + 28
	if button({fx, fy, dw, 30}, deep_label, false) do logs_deep_search()
	fx += dw + 8
	if button({fx, fy, 64, 30}, "Clear", false) {
		for &e in L.all do free_entry(&e)
		clear(&L.all)
		L.dirty, L.selected, L.detail = true, 0, false
	}

	// banner
	ly := fy + 42
	banner := ""
	if L.in_deep do banner = fmt.tprintf("Full-journal results for “%s” · %d entries (newest at the bottom)", L.deep_q, len(L.deep))
	else if L.status != "" && L.source != "" do banner = L.status
	if banner != "" {
		br := rl.Rectangle{area.x, ly, area.width, 34}
		col := MEM if L.in_deep else AMBER
		rl.DrawRectangleRounded(br, 0.3, 6, rl.Fade(col, 0.1))
		rl.DrawRectangleRoundedLinesEx(br, 0.3, 6, 1, rl.Fade(col, 0.35))
		text_mid(F.sans, fit(F.sans, banner, br.width - 160), br.x + 14, br.y, br.height, TEXT)
		if L.in_deep && button({br.x + br.width - 132, br.y + 4, 124, 26}, "Back to live  (Esc)", false) do logs_back_to_live()
		ly += 44
	}

	list := rl.Rectangle{area.x, ly, area.width - (DRAWER_W + 16 if L.detail else 0), area.y + area.height - ly}
	draw_log_list(list, live)
	if L.detail do draw_log_detail({area.x + area.width - DRAWER_W, ly, DRAWER_W, list.height}, live)
	if live && focus_field == nil do logs_keys(list)
	_ = mouse
}

draw_activity :: proc(r: rl.Rectangle) {
	card(r)
	text(F.semi_l, "Activity · last 2 minutes", r.x + 16, r.y + 12, TEXT)
	lx := r.x + r.width - 16
	#reverse for name, i in LEVEL_NAMES {
		lx -= measure(F.sans, name)
		text(F.sans, name, lx, r.y + 14, MUTED)
		lx -= 14
		rl.DrawRectangleRounded({lx, r.y + 17, 9, 9}, 0.4, 4, LEVEL_COLORS[i])
		lx -= 12
	}
	plot := rl.Rectangle{r.x + 16, r.y + 40, r.width - 32, r.height - 54}
	now := time.time_to_unix(time.now())
	counts: [RATE_SECS][5]int
	#reverse for e in L.all {
		s := now - e.t / 1000
		if s >= RATE_SECS do break
		if s < 0 do continue
		counts[RATE_SECS - 1 - s][level_of(e.pri)] += 1
	}
	peak := 1
	for c in counts { t := 0; for v in c do t += v; peak = max(peak, t) }
	bw := plot.width / RATE_SECS
	for c, i in counts {
		y := plot.y + plot.height
		x := plot.x + f32(i) * bw
		for lvl := 4; lvl >= 0; lvl -= 1 { // debug at the bottom, errors on top
			if c[lvl] == 0 do continue
			h := plot.height * f32(c[lvl]) / f32(peak)
			y -= h
			rl.DrawRectangleRec({x + 0.5, y, max(bw - 1, 1), h}, LEVEL_COLORS[lvl])
		}
	}
	rl.DrawLineV({plot.x, plot.y + plot.height}, {plot.x + plot.width, plot.y + plot.height}, LINE_SOFT)
	text(F.mono_s, fmt.tprintf("peak %d/s", peak), plot.x, plot.y - 2, DIM)
}

draw_sources :: proc(r: rl.Rectangle, live: bool) {
	card(r)
	text(F.semi_l, "Busiest sources", r.x + 16, r.y + 12, TEXT)
	hint := "last 10 min · click to filter"
	text(F.sans, hint, r.x + r.width - 16 - measure(F.sans, hint), r.y + 14, MUTED)
	since := time.time_to_unix(time.now()) * 1000 - 10 * 60 * 1000
	counts := make(map[string]int, allocator = context.temp_allocator)
	#reverse for e in L.all {
		if e.t < since do break
		counts[e.src] += 1
	}
	Pair :: struct { s: string, n: int }
	top := make([dynamic]Pair, context.temp_allocator)
	for s, n in counts do append(&top, Pair{s, n})
	for i in 0 ..< len(top) do for j in i + 1 ..< len(top) do if top[j].n > top[i].n do top[i], top[j] = top[j], top[i]
	rows := min(len(top), 5)
	if rows == 0 { text(F.sans, "Nothing in the last 10 minutes", r.x + 16, r.y + 50, DIM); return }
	mouse := rl.GetMousePosition()
	for i in 0 ..< rows {
		y := r.y + 40 + f32(i) * 21
		rr := rl.Rectangle{r.x + 8, y, r.width - 16, 20}
		hot := live && rl.CheckCollisionPointRec(mouse, rr)
		if hot do rl.DrawRectangleRounded(rr, 0.3, 4, rl.Fade(CPU, 0.08))
		name_w: f32 = 130
		text_mid(F.sans, fit(F.sans, top[i].s, name_w), rr.x + 8, y, 20, CPU if top[i].s == L.src_f else TEXT)
		bar := rl.Rectangle{rr.x + name_w + 16, y + 7, (rr.width - name_w - 70) * f32(top[i].n) / f32(top[0].n), 6}
		rl.DrawRectangleRounded(bar, 1, 4, rl.Fade(CPU, 0.7))
		text_right(F.mono_s, fmt.tprintf("%d", top[i].n), rr.x + rr.width - 8, y, 20, MUTED)
		if hot {
			rl.SetMouseCursor(.POINTING_HAND)
			if clicked(.LEFT) do logs_set_source("" if L.src_f == top[i].s else top[i].s)
		}
	}
}

LOG_COLS := [?]struct{ title: string, w: f32 }{{"TIME", 96}, {"LEVEL", 70}, {"SOURCE", 170}, {"PID", 70}, {"MESSAGE", 0}}

draw_log_list :: proc(r: rl.Rectangle, live: bool) {
	card(r)
	mouse := rl.GetMousePosition()
	inner := rl.Rectangle{r.x + 1, r.y + 1, r.width - 12, r.height - 2}
	ws: [len(LOG_COLS)]f32
	fixed: f32 = 0
	for c, i in LOG_COLS { ws[i] = c.w; fixed += c.w }
	ws[4] = max(inner.width - 16 - fixed, 200)
	x := inner.x + 8
	for c, i in LOG_COLS {
		if i == 3 do text_right(F.mono_s, c.title, x + ws[i] - 8, inner.y, HEAD_H, MUTED)
		else do text_mid(F.mono_s, c.title, x + 8, inner.y, HEAD_H, MUTED)
		x += ws[i]
	}
	rl.DrawLineV({inner.x, inner.y + HEAD_H}, {inner.x + inner.width + 10, inner.y + HEAD_H}, LINE_SOFT)

	body := rl.Rectangle{inner.x, inner.y + HEAD_H, inner.width, inner.height - HEAD_H}
	content := f32(len(L.rows)) * LOG_ROW
	max_scroll := max(content - body.height, 0)
	if live && rl.CheckCollisionPointRec(mouse, r) {
		wheel := rl.GetMouseWheelMove()
		if wheel != 0 {
			L.scroll -= wheel * LOG_ROW * 3
			if wheel > 0 && L.follow { L.follow = false; L.unseen = 0 }
		}
	}
	if L.center_on != 0 {
		for ri, i in L.rows do if view()[ri].id == L.center_on { L.scroll = f32(i) * LOG_ROW - body.height / 2; break }
		L.center_on = 0
	}
	if L.follow do L.scroll = max_scroll
	L.scroll = clamp(L.scroll, 0, max_scroll)
	if L.scroll >= max_scroll - 1 && !L.follow && !L.in_deep && L.unseen > 0 { L.follow = true; L.unseen = 0 } // scrolled back to the bottom

	if len(L.rows) == 0 {
		msg := "No log lines match." if len(view()) > 0 else ("Loading…" if L.source != "" else L.status)
		text(F.sans, msg, body.x + (body.width - measure(F.sans, msg)) / 2, body.y + 40, MUTED)
	}

	q := log_query()
	v := view()
	scissor({body.x, body.y, body.width + 10, body.height})
	first := int(L.scroll / LOG_ROW)
	last := min(len(L.rows), first + int(body.height / LOG_ROW) + 2)
	for ri in first ..< last {
		e := &v[L.rows[ri]]
		y := body.y + f32(ri) * LOG_ROW - L.scroll
		rr := rl.Rectangle{body.x, y, body.width + 10, LOG_ROW}
		hot := live && !L.bar_drag && rl.CheckCollisionPointRec(mouse, rr) && rl.CheckCollisionPointRec(mouse, body)
		lvl := level_of(e.pri)
		if e.id == L.selected {
			rl.DrawRectangleRec(rr, rl.Fade(CPU, 0.12))
			rl.DrawRectangleRec({rr.x, rr.y, 3, rr.height}, CPU)
		} else if hot {
			rl.DrawRectangleRec(rr, rl.Fade(CPU, 0.05))
		} else if lvl == 0 {
			rl.DrawRectangleRec(rr, rl.Fade(DANGER, 0.06))
		}
		cx := inner.x + 16
		text_mid(F.mono, fmt_log_time(e.t, false), cx, y, LOG_ROW, DIM)
		cx += ws[0]
		lc := LEVEL_COLORS[lvl]
		label := PRI_LABEL[min(int(e.pri), 7)]
		text_mid(F.mono_s, label, cx, y, LOG_ROW, lc)
		cx += ws[1]
		text_mid(F.sans, fit(F.sans, e.src, ws[2] - 16), cx, y, LOG_ROW, CPU if e.src == L.src_f else TEXT)
		cx += ws[2]
		if e.pid != 0 do text_right(F.mono, fmt.tprintf("%d", e.pid), cx + ws[3] - 16, y, LOG_ROW, DIM)
		cx += ws[3]
		msg := first_line(e.msg)
		shown := fit(F.mono, msg, ws[4] - 16)
		highlight_terms(F.mono, shown, q.inc, cx, y, LOG_ROW)
		text_mid(F.mono, shown, cx, y, LOG_ROW, TEXT if lvl <= 1 else MUTED)
		if hot && clicked(.LEFT) { L.selected = e.id; L.detail = true; L.det_scroll = 0 }
		if hot && clicked(.RIGHT) { L.selected = e.id; log_menu(e) }
	}
	rl.EndScissorMode()

	before := L.scroll
	L.scroll = scrollbar({r.x + r.width - 10, body.y + 4, 6, body.height - 8}, L.scroll, content, body.height, &L.bar_drag, &L.bar_grab, live)
	if L.bar_drag && L.scroll < before && L.follow do L.follow = false

	// jump-to-latest
	if !L.follow && !L.in_deep {
		label := fmt.tprintf("Jump to latest · %d new", L.unseen) if L.unseen > 0 else "Jump to latest"
		w := measure(F.sans, label) + 28
		if button({r.x + r.width - w - 22, r.y + r.height - 44, w, 30}, label, false) {
			L.follow = true
			L.unseen = 0
		}
	}
}

// Draws a soft highlight behind each case-insensitive occurrence of `terms` in `s` at (x, y).
highlight_terms :: proc(f: rl.Font, s: string, terms: []string, x, y, h: f32) {
	if len(terms) == 0 do return
	low := strings.to_lower(s, context.temp_allocator)
	for t in terms {
		if len(t) == 0 do continue
		off := 0
		for {
			i := strings.index(low[off:], t)
			if i < 0 do break
			a := off + i
			b := a + len(t)
			x0 := x + measure(f, s[:a])
			w := measure(f, s[a:b])
			rl.DrawRectangleRounded({x0 - 1, y + 4, w + 2, h - 8}, 0.3, 4, rl.Fade(AMBER, 0.32))
			off = b
		}
	}
}

first_line :: proc(s: string) -> string {
	if i := strings.index_any(s, "\r\n"); i >= 0 do return s[:i]
	return s
}

fmt_log_time :: proc(ms: i64, full: bool) -> string {
	t := posix.time_t(ms / 1000)
	tm, now_tm: posix.tm
	posix.localtime_r(&t, &tm)
	now := posix.time(nil)
	posix.localtime_r(&now, &now_tm)
	MON := [12]string{"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}
	if full {
		return fmt.tprintf("%04d-%02d-%02d %02d:%02d:%02d.%03d", tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday, tm.tm_hour, tm.tm_min, tm.tm_sec, ms % 1000)
	}
	if tm.tm_yday != now_tm.tm_yday || tm.tm_year != now_tm.tm_year {
		return fmt.tprintf("%s %d %02d:%02d", MON[tm.tm_mon], tm.tm_mday, tm.tm_hour, tm.tm_min)
	}
	return fmt.tprintf("%02d:%02d:%02d", tm.tm_hour, tm.tm_min, tm.tm_sec)
}

log_line :: proc(e: ^Log_Entry) -> string {
	if e.pid != 0 do return fmt.tprintf("%s %s[%d]: %s", fmt_log_time(e.t, true), e.src, e.pid, e.msg)
	return fmt.tprintf("%s %s: %s", fmt_log_time(e.t, true), e.src, e.msg)
}

log_menu :: proc(e: ^Log_Entry) {
	_, running := proc_by_pid(e.pid)
	menu_begin(fmt.tprintf("%s · %s", e.src, fmt_log_time(e.t, false)))
	menu_add("Copy message", .Copy, s = e.msg)
	menu_add("Copy line", .Copy, s = log_line(e))
	menu_add(fmt.tprintf("Only “%s”", e.src), .Log_Source, s = e.src, sep = true)
	menu_add("Show surrounding lines", .Log_Nearby, n = int(e.id))
	if e.pid != 0 {
		menu_add(fmt.tprintf("Show process %s (%d)", proc_name(e.pid), e.pid) if running else "Process not running", .Show_Process, n = e.pid, disabled = !running, sep = true)
		if running {
			menu_add("End process", .End, n = e.pid, danger = true)
			menu_add("Force kill", .Kill, n = e.pid, danger = true)
		}
	}
}

logs_keys :: proc(list: rl.Rectangle) {
	if len(L.rows) == 0 do return
	v := view()
	cur := -1
	if L.selected != 0 do for ri, i in L.rows do if v[ri].id == L.selected { cur = i; break }
	next := cur
	page := int((list.height - HEAD_H) / LOG_ROW) - 1
	if hit_rep(.DOWN) do next = cur + 1 if cur >= 0 else len(L.rows) - 1
	if hit_rep(.UP) do next = max(cur - 1, 0) if cur >= 0 else len(L.rows) - 1
	if hit_rep(.PAGE_DOWN) do next = cur + page
	if hit_rep(.PAGE_UP) do next = max(cur - page, 0)
	if hit(.HOME) { next = 0; L.follow = false }
	if hit(.END) { L.follow = true; L.unseen = 0; return }
	if next != cur {
		next = clamp(next, 0, len(L.rows) - 1)
		L.selected = v[L.rows[next]].id
		L.follow = false
		body_h := list.height - HEAD_H - 2
		top := f32(next) * LOG_ROW
		if top < L.scroll do L.scroll = top
		if top + LOG_ROW > L.scroll + body_h do L.scroll = top + LOG_ROW - body_h
	}
	if L.selected != 0 && (hit(.ENTER) || hit(.KP_ENTER)) { L.detail = true; L.det_scroll = 0 }
}

draw_log_detail :: proc(r: rl.Rectangle, live: bool) {
	e := find_log(L.selected)
	if e == nil { L.detail = false; return }
	card(r)
	mouse := rl.GetMousePosition()
	x, w := r.x + 18, r.width - 36
	lvl := level_of(e.pri)
	lc := LEVEL_COLORS[lvl]
	label := PRI_LABEL[min(int(e.pri), 7)]
	br := rl.Rectangle{x, r.y + 18, measure(F.mono_s, label) + 14, 20}
	rl.DrawRectangleRounded(br, 1, 6, rl.Fade(lc, 0.18))
	text_mid(F.mono_s, label, br.x + 7, br.y, br.height, lc)
	text(F.semi_l, fit(F.semi_l, e.src, w - br.width - 50), br.x + br.width + 10, r.y + 18, TEXT)
	text(F.sans, fmt_log_time(e.t, true), x, r.y + 46, MUTED)
	xr := rl.Rectangle{r.x + r.width - 40, r.y + 14, 24, 24}
	if live && rl.CheckCollisionPointRec(mouse, xr) {
		text_mid(F.sans, "✕", xr.x + 6, xr.y, xr.height, TEXT)
		rl.SetMouseCursor(.POINTING_HAND)
		if clicked(.LEFT) { L.detail = false; return }
	} else do text_mid(F.sans, "✕", xr.x + 6, xr.y, xr.height, MUTED)

	// actions
	by := r.y + 74
	bw := (w - 8) / 2
	if live {
		if button({x, by, bw, 30}, "Copy message", false) { rl.SetClipboardText(cstr(e.msg)); show_toast("Copied message", false) }
		if button({x + bw + 8, by, bw, 30}, "Copy line", false) { rl.SetClipboardText(cstr(log_line(e))); show_toast("Copied line", false) }
		if button({x, by + 38, bw, 30}, "Only this source", false) do logs_set_source(e.src)
		if button({x + bw + 8, by + 38, bw, 30}, "Surrounding lines", false) do logs_show_nearby(e.id)
	}

	body := rl.Rectangle{r.x + 1, by + 82, r.width - 2, r.y + r.height - (by + 82) - 1}
	rl.DrawLineV({r.x + 1, body.y - 1}, {r.x + r.width - 1, body.y - 1}, LINE_SOFT)
	in_body := live && rl.CheckCollisionPointRec(mouse, body)
	if in_body do L.det_scroll -= rl.GetMouseWheelMove() * 48
	scissor(body)
	defer rl.EndScissorMode()
	y := body.y + 14 - L.det_scroll
	top := y

	section_title("Message", x, y); y += 24
	lines := wrap_message(e.msg, w - 20)
	mh := f32(len(lines)) * 17 + 16
	mr := rl.Rectangle{x, y, w, mh}
	mhot := in_body && rl.CheckCollisionPointRec(mouse, mr)
	rl.DrawRectangleRounded(mr, 8 / mh, 6, BG)
	rl.DrawRectangleRoundedLinesEx(mr, 8 / mh, 6, 1, CPU if mhot else LINE_SOFT)
	for l, i in lines do text(F.mono, l, x + 10, y + 8 + f32(i) * 17, TEXT)
	if mhot {
		rl.SetMouseCursor(.POINTING_HAND)
		if clicked(.LEFT) { rl.SetClipboardText(cstr(e.msg)); show_toast("Copied message", false) }
	}
	y += mh + 18

	section_title("Fields", x, y); y += 24
	p, running := proc_by_pid(e.pid)
	fields := [?]Field{
		{"Time", fmt_log_time(e.t, true)},
		{"Level", fmt.tprintf("%s (%d)", PRI_LABEL[min(int(e.pri), 7)], e.pri)},
		{"Source", e.src},
		{"PID", fmt.tprintf("%d", e.pid) if e.pid != 0 else "—"},
		{"Unit", e.unit if e.unit != "" else "—"},
		{"UID", fmt.tprintf("%d", e.uid) if e.uid >= 0 else "—"},
	}
	for f in fields {
		row := rl.Rectangle{x - 8, y, w + 16, 26}
		copyable_row(row, in_body, f.label, f.value)
		text(F.sans, f.label, x, y + 5, MUTED)
		text(F.mono, fit(F.mono, f.value, w - 100), x + 92, y + 6, TEXT)
		y += 26
	}
	if e.pid != 0 {
		y += 10
		label := fmt.tprintf("Show process %s", p.name) if running else "Process no longer running"
		if live && running && button({x, y, w, 30}, label, false) do show_process(e.pid)
		else if !running do text(F.sans, label, x, y + 6, DIM)
		y += 40
	}
	content := y - top + 14
	L.det_scroll = clamp(L.det_scroll, 0, max(content - body.height, 0))
}

wrap_message :: proc(s: string, w: f32) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	rest := s
	for len(rest) > 0 || len(out) == 0 {
		line := rest
		if i := strings.index_byte(rest, '\n'); i >= 0 { line = rest[:i]; rest = rest[i + 1:] } else do rest = ""
		for l in wrap_mono(F.mono, line, w) do append(&out, l)
		if len(rest) == 0 do break
	}
	return out[:]
}
