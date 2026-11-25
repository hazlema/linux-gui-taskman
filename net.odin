#+feature dynamic-literals
package remote_tasks

// Remotes page: sockets from /proc/net/{tcp,tcp6,udp,udp6}, matched to processes through the
// socket inodes in /proc/<pid>/fd, shown as an animated constellation plus a filterable table.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import rl "vendor:raylib"

Conn :: struct {
	proto:  string, // tcp tcp6 udp udp6
	local:  string,
	lport:  int,
	peer:   string,
	pport:  int,
	state:  string,
	pid:    int, // 0 = owned by another user (fd links unreadable)
	inode:  u64,
	hay:    string, // lowercased search text
}

Net_Sort :: enum { Proto, Port, Local, Remote, State, Process }

Node :: struct {
	key:    string,
	kind:   enum { Proc, Host },
	pid:    int,
	name:   string,
	listen: [dynamic]string, // "8080" or "53/u"
	est:    int,
	hosts:  map[string]bool, // proc: peer addresses; host: proc keys
	n:      int,             // host: connection count
	angle:  f32,
	ring:   f32,
	r:      f32,
}

Net_Page :: struct {
	arena:     virtual.Arena,
	conns:     [dynamic]Conn,
	n_listen, n_est, n_hosts, n_procs, n_hidden: int,
	search:    Text_Field,
	state_f:   int, // 0 listening, 1 established, 2 all
	proto_f:   int, // 0 any, 1 tcp, 2 udp
	hide_loop: bool,
	sort:      Net_Sort,
	desc:      bool,
	rows:      [dynamic]int,
	scroll:    f32,
	bar_drag:  bool,
	bar_grab:  f32,
	selected:  u64, // inode of the selected row
	// constellation
	nodes:     [dynamic]Node,     // rebuilt per sample (in arena)
	pos:       map[string][2]f32, // persistent eased positions, keyed by node key (heap strings)
	hover:     string,
	scan_ms:   f64,
}

N: Net_Page

SERVICES := map[int]string{
	20 = "ftp-data", 21 = "ftp", 22 = "ssh", 25 = "smtp", 53 = "dns", 67 = "dhcp", 68 = "dhcp", 80 = "http",
	110 = "pop3", 123 = "ntp", 137 = "netbios", 138 = "netbios", 139 = "smb", 143 = "imap", 443 = "https",
	445 = "smb", 465 = "smtps", 587 = "smtp", 631 = "cups", 993 = "imaps", 995 = "pop3s", 1433 = "mssql",
	1883 = "mqtt", 3000 = "dev", 3306 = "mysql", 3389 = "rdp", 4000 = "dev", 5000 = "dev", 5173 = "vite",
	5353 = "mdns", 5432 = "postgres", 5900 = "vnc", 6379 = "redis", 8000 = "http-alt", 8080 = "http-alt",
	8443 = "https-alt", 8888 = "jupyter", 9000 = "dev", 9090 = "prometheus", 9200 = "elastic",
	11434 = "ollama", 27017 = "mongo",
}

svc :: proc(port: int) -> string { return SERVICES[port] or_else "" }

TCP_STATES := [?]string{
	"", "ESTABLISHED", "SYN_SENT", "SYN_RECV", "FIN_WAIT1", "FIN_WAIT2", "TIME_WAIT",
	"CLOSE", "CLOSE_WAIT", "LAST_ACK", "LISTEN", "CLOSING",
}

is_udp :: proc(c: ^Conn) -> bool { return c.proto[0] == 'u' }
is_listen :: proc(c: ^Conn) -> bool { return c.state == "LISTEN" || (is_udp(c) && c.state != "ESTABLISHED") }
is_loopback :: proc(a: string) -> bool {
	return strings.has_prefix(a, "127.") || a == "::1" || strings.has_prefix(a, "::ffff:127.")
}
is_wildcard :: proc(a: string) -> bool { return a == "" || a == "0.0.0.0" || a == "::" }

// ---------------------------------------------------------------- sampling

net_sample :: proc() {
	t0 := rl.GetTime()
	virtual.arena_destroy(&N.arena)
	_ = virtual.arena_init_growing(&N.arena)
	alloc := virtual.arena_allocator(&N.arena)
	N.conns = make([dynamic]Conn, 0, 256, alloc)

	owners := socket_owners(alloc)
	for f in ([4]string{"tcp", "tcp6", "udp", "udp6"}) do read_net_table(f, owners, alloc)

	listen := make(map[string]bool, allocator = context.temp_allocator)
	hosts := make(map[string]bool, allocator = context.temp_allocator)
	pids := make(map[int]bool, allocator = context.temp_allocator)
	N.n_est, N.n_hidden = 0, 0
	for &c in N.conns {
		if is_listen(&c) do listen[fmt.tprintf("%s%d", c.proto, c.lport)] = true
		if c.state == "ESTABLISHED" {
			N.n_est += 1
			if !is_loopback(c.peer) && !is_wildcard(c.peer) do hosts[c.peer] = true
		}
		if c.pid != 0 do pids[c.pid] = true
		else do N.n_hidden += 1
		name := proc_name(c.pid) if c.pid != 0 else "other user"
		c.hay = strings.to_lower(fmt.tprintf("%s %s:%d %s:%d %s %s %d %s %s",
			c.proto, c.local, c.lport, c.peer, c.pport, c.state, name, c.pid, svc(c.lport), svc(c.pport)), alloc)
	}
	N.n_listen, N.n_hosts, N.n_procs = len(listen), len(hosts), len(pids)
	build_constellation(alloc)
	N.scan_ms = (rl.GetTime() - t0) * 1000
}

// inode -> pid, from the "socket:[inode]" links in /proc/<pid>/fd (only readable for our own
// processes unless root, same limit as ss/lsof).
socket_owners :: proc(alloc: mem.Allocator) -> map[u64]int {
	owners := make(map[u64]int, 1024, alloc)
	path: [64]u8
	link: [64]u8
	dents: [16 * 1024]u8
	for p in A.snap.procs {
		if p.kernel do continue
		s := fmt.bprintf(path[:48], "/proc/%d/fd", p.pid)
		path[len(s)] = 0
		fd, err := linux.open(cstring(&path[0]), {.DIRECTORY})
		if err != nil do continue
		for {
			n, gerr := linux.getdents(fd, dents[:])
			if gerr != nil || n <= 0 do break
			off := 0
			for d in linux.dirent_iterate_buf(dents[:n], &off) {
				name := linux.dirent_name(d)
				if len(name) == 0 || name[0] == '.' do continue
				lp := fmt.bprintf(path[:63], "/proc/%d/fd/%s", p.pid, name)
				path[len(lp)] = 0
				ln, lerr := linux.readlink(cstring(&path[0]), link[:])
				if lerr != nil || ln < 9 do continue
				l := string(link[:ln])
				if !strings.has_prefix(l, "socket:[") do continue
				ino, ok := strconv.parse_u64(l[8:len(l) - 1])
				if ok do owners[ino] = p.pid
			}
		}
		linux.close(fd)
	}
	return owners
}

read_net_table :: proc(proto: string, owners: map[u64]int, alloc: mem.Allocator) {
	buf := make([]u8, 1 << 20, context.temp_allocator)
	data, ok := read_small(fmt.tprintf("/proc/net/%s", proto), buf)
	if !ok do return
	first := true
	v6 := proto[len(proto) - 1] == '6'
	udp := proto[0] == 'u'
	for line in strings.split_lines_iterator(&data) {
		if first { first = false; continue }
		f := strings.fields(line, context.temp_allocator)
		if len(f) < 10 do continue
		c: Conn
		c.proto = proto
		c.local, c.lport = parse_addr(f[1], v6, alloc)
		c.peer, c.pport = parse_addr(f[2], v6, alloc)
		st, _ := strconv.parse_int(f[3], 16)
		if udp do c.state = "ESTABLISHED" if st == 1 else "UDP"
		else do c.state = TCP_STATES[st] if st > 0 && st < len(TCP_STATES) else "?"
		c.inode, _ = strconv.parse_u64(f[9])
		c.pid = owners[c.inode] or_else 0
		if c.inode == 0 && c.state == "TIME_WAIT" do c.pid = 0 // kernel-owned leftovers
		append(&N.conns, c)
	}
}

// "0100007F:0277" -> ("127.0.0.1", 631). IPv6 is four little-endian u32 words.
parse_addr :: proc(s: string, v6: bool, alloc: mem.Allocator) -> (string, int) {
	colon := strings.index_byte(s, ':')
	if colon < 0 do return "", 0
	port, _ := strconv.parse_int(s[colon + 1:], 16)
	hex := s[:colon]
	b: [16]u8
	n := 16 if v6 else 4
	for w in 0 ..< n / 4 {
		word, _ := strconv.parse_u64(hex[w * 8:w * 8 + 8], 16)
		for k in 0 ..< 4 do b[w * 4 + k] = u8(word >> (8 * uint(k)))
	}
	if !v6 do return fmt.aprintf("%d.%d.%d.%d", b[0], b[1], b[2], b[3], allocator = alloc), int(port)
	// v4-mapped
	mapped := true
	for i in 0 ..< 10 do if b[i] != 0 { mapped = false; break }
	if mapped && b[10] == 0xff && b[11] == 0xff {
		return fmt.aprintf("::ffff:%d.%d.%d.%d", b[12], b[13], b[14], b[15], allocator = alloc), int(port)
	}
	g: [8]u16
	for i in 0 ..< 8 do g[i] = u16(b[i * 2]) << 8 | u16(b[i * 2 + 1])
	// longest run of zero groups (len >= 2) becomes "::"
	best, best_len, run_start, run_len := -1, 0, -1, 0
	for i in 0 ..< 8 {
		if g[i] == 0 {
			if run_start < 0 do run_start = i
			run_len += 1
			if run_len > best_len { best, best_len = run_start, run_len }
		} else { run_start, run_len = -1, 0 }
	}
	sb := strings.builder_make(alloc)
	if best_len < 2 do best = -1
	i := 0
	for i < 8 {
		if i == best {
			strings.write_string(&sb, "::")
			i += best_len
			continue
		}
		if i > 0 && i != best + best_len do strings.write_byte(&sb, ':')
		fmt.sbprintf(&sb, "%x", g[i])
		i += 1
	}
	return strings.to_string(sb), int(port)
}

// ---------------------------------------------------------------- constellation model

build_constellation :: proc(alloc: mem.Allocator) {
	context.allocator = alloc
	N.nodes = make([dynamic]Node)
	pidx := make(map[string]int, allocator = context.temp_allocator)
	hidx := make(map[string]int, allocator = context.temp_allocator)
	for &c in N.conns {
		key := fmt.aprintf("p%d", c.pid) if c.pid != 0 else "hidden"
		pi, ok := pidx[key]
		if !ok {
			append(&N.nodes, Node{key = key, kind = .Proc, pid = c.pid, name = strings.clone(proc_name(c.pid)) if c.pid != 0 else "other users"})
			pi = len(N.nodes) - 1
			pidx[key] = pi
			N.nodes[pi].hosts = make(map[string]bool)
		}
		pn := &N.nodes[pi]
		if is_listen(&c) {
			l := fmt.aprintf("%d/u", c.lport) if is_udp(&c) else fmt.aprintf("%d", c.lport)
			if !slice.contains(pn.listen[:], l) do append(&pn.listen, l)
		} else if c.state == "ESTABLISHED" {
			pn.est += 1
			if !is_loopback(c.peer) && !is_wildcard(c.peer) {
				pn.hosts[c.peer] = true
				hk := strings.concatenate({"h", c.peer})
				hi, hok := hidx[hk]
				if !hok {
					append(&N.nodes, Node{key = hk, kind = .Host, name = c.peer})
					hi = len(N.nodes) - 1
					hidx[hk] = hi
					N.nodes[hi].hosts = make(map[string]bool)
				}
				N.nodes[hi].hosts[key] = true
				N.nodes[hi].n += 1
			}
		}
	}
	// processes round the inner ring (alphabetical, "other users" last); hosts round the outer ring
	// in the order of their owning processes, so links stay short.
	procs := make([dynamic]int, context.temp_allocator)
	hostv := make([dynamic]int, context.temp_allocator)
	for n, i in N.nodes do append(&procs if n.kind == .Proc else &hostv, i)
	slice.sort_by(procs[:], proc(a, b: int) -> bool {
		na, nb := &N.nodes[a], &N.nodes[b]
		if (na.key == "hidden") != (nb.key == "hidden") do return nb.key == "hidden"
		return strings.compare(na.name, nb.name) < 0
	})
	for ni, i in procs {
		N.nodes[ni].angle = f32(i) / f32(len(procs)) * math.TAU - math.PI / 2
		N.nodes[ni].ring = 0.55
	}
	want := make(map[int]f32, allocator = context.temp_allocator)
	for hi in hostv {
		sx, sy: f32
		for k in N.nodes[hi].hosts do if pi, ok := pidx[k]; ok { sx += math.cos(N.nodes[pi].angle); sy += math.sin(N.nodes[pi].angle) }
		want[hi] = math.atan2(sy, sx)
	}
	@(static) wantp: ^map[int]f32
	wantp = &want
	slice.sort_by(hostv[:], proc(a, b: int) -> bool { return wantp[a] < wantp[b] })
	if len(hostv) > 0 {
		base := want[hostv[0]]
		for hi, i in hostv {
			N.nodes[hi].angle = base + f32(i) * math.TAU / f32(len(hostv))
			N.nodes[hi].ring = 0.9
		}
	}
	// prune eased positions of vanished nodes
	alive := make(map[string]bool, allocator = context.temp_allocator)
	for n in N.nodes do alive[n.key] = true
	dead := make([dynamic]string, context.temp_allocator)
	for k in N.pos do if k not_in alive do append(&dead, k)
	for k in dead {
		key, _ := delete_key(&N.pos, k)
		delete(key, runtime.heap_allocator())
	}
}

// ---------------------------------------------------------------- page

net_escape :: proc() {
	if N.selected != 0 do N.selected = 0
	else if N.search.n > 0 do N.search.n = 0
}

draw_remotes :: proc(area: rl.Rectangle, live: bool) {
	page_head(area, "Remotes", fmt.tprintf("Open ports and live connections, by process · scan %.1f ms", N.scan_ms))
	field_draw(&N.search, {area.x + area.width - 380, area.y + 2, 380, 36}, "Search port, address, process, PID…  ( / )", live)

	// stat cards
	sy := area.y + 60
	sw := (area.width - 3 * 16) / 4
	hidden_hint := fmt.tprintf("%d sockets owned by other users", N.n_hidden) if N.n_hidden > 0 else "with sockets"
	stat_card({area.x, sy, sw, 84}, "Listening", fmt.tprintf("%d", N.n_listen), "open ports", NET)
	stat_card({area.x + (sw + 16), sy, sw, 84}, "Established", fmt.tprintf("%d", N.n_est), "active connections", CPU)
	stat_card({area.x + (sw + 16) * 2, sy, sw, 84}, "Remote hosts", fmt.tprintf("%d", N.n_hosts), "unique peers", MEM)
	stat_card({area.x + (sw + 16) * 3, sy, sw, 84}, "Processes", fmt.tprintf("%d", N.n_procs), hidden_hint, AMBER)

	by := sy + 100
	bh := area.y + area.height - by
	cw := clamp(area.width * 0.36, 340, 600)
	draw_constellation({area.x, by, cw, bh}, live)
	draw_net_table({area.x + cw + 16, by, area.width - cw - 16, bh}, live)
}

// ---------------------------------------------------------------- constellation drawing

draw_constellation :: proc(r: rl.Rectangle, live: bool) {
	card(r)
	text(F.semi_l, "Constellation", r.x + 16, r.y + 14, TEXT)
	lx := r.x + r.width - 16
	for item in ([3]struct{ s: string, c: rl.Color }{{"Remote host", MEM}, {"Established", CPU}, {"Listening", NET}}) {
		lx -= measure(F.sans, item.s)
		text(F.sans, item.s, lx, r.y + 16, MUTED)
		lx -= 14
		rl.DrawRectangleRounded({lx, r.y + 19, 9, 9}, 0.4, 4, item.c)
		lx -= 14
	}
	plot := rl.Rectangle{r.x + 10, r.y + 44, r.width - 20, r.height - 54}
	cx, cy := plot.x + plot.width / 2, plot.y + plot.height / 2
	Rx := max(60, plot.width / 2 - 90)
	Ry := max(60, min(plot.height / 2 - 24, Rx * 1.9))
	t := f32(rl.GetTime())
	mouse := rl.GetMousePosition()

	scissor(plot)
	defer rl.EndScissorMode()

	// soft glow + dashed orbit rings
	for i in 0 ..< 6 {
		f := f32(i) / 6
		rl.DrawCircleV({cx, cy}, min(Rx, Ry) * (1 - f), rl.Fade(CPU, 0.018))
	}
	for ring in ([2]f32{0.55, 0.9}) {
		segs := 120
		for i := 0; i < segs; i += 2 {
			a0 := f32(i) / f32(segs) * math.TAU
			a1 := f32(i + 1) / f32(segs) * math.TAU
			rl.DrawLineV({cx + math.cos(a0) * ring * Rx, cy + math.sin(a0) * ring * Ry},
				{cx + math.cos(a1) * ring * Rx, cy + math.sin(a1) * ring * Ry}, rl.Fade(DIM, 0.45))
		}
	}

	// ease node positions toward their targets
	P_ :: proc(n: ^Node, cx, cy, Rx, Ry: f32) -> rl.Vector2 {
		p := N.pos[n.key] or_else {0, 0}
		return {cx + p[0] * Rx, cy + p[1] * Ry}
	}
	dt := clamp(rl.GetFrameTime(), 0, 0.1)
	k := 1 - math.pow(f32(0.92), dt * 60)
	for &n in N.nodes {
		tx, ty := math.cos(n.angle) * n.ring, math.sin(n.angle) * n.ring
		p, ok := N.pos[n.key]
		if !ok {
			N.pos[strings.clone(n.key, runtime.heap_allocator())] = {0, 0}
			p = {0, 0}
		}
		p[0] += (tx - p[0]) * k
		p[1] += (ty - p[1]) * k
		N.pos[n.key] = p
	}

	// hover detection (nearest node within 16px)
	hov: ^Node
	if live && rl.CheckCollisionPointRec(mouse, plot) {
		best: f32 = 16
		for &n in N.nodes {
			d := rl.Vector2Distance(mouse, P_(&n, cx, cy, Rx, Ry))
			if d < max(best, n.r + 4) { best = d; hov = &n }
		}
	}
	related :: proc(n, hov: ^Node) -> bool {
		if hov == nil || n == hov do return true
		if hov.kind == .Proc do return n.kind == .Host && n.name in hov.hosts
		return n.kind == .Proc && n.key in hov.hosts
	}

	// spokes hub -> processes
	for &n in N.nodes {
		if n.kind != .Proc do continue
		rl.DrawLineV({cx, cy}, P_(&n, cx, cy, Rx, Ry), rl.Fade(DIM, 0.35 if related(&n, hov) else 0.08))
	}
	// links process -> host, with packets travelling both ways
	for &h in N.nodes {
		if h.kind != .Host do continue
		b := P_(&h, cx, cy, Rx, Ry)
		for key in h.hosts {
			pn := find_node(key)
			if pn == nil do continue
			a := P_(pn, cx, cy, Rx, Ry)
			on := hov == nil || hov == pn || hov == &h
			rl.DrawLineEx(a, b, 1.8 if on && hov != nil else 1, rl.Fade(CPU, 0.45 if on else 0.07))
			if on {
				seed := f32(avatar_hash(h.key) % 1000) / 1000
				f := math.mod(t / 2.2 + seed, 1)
				rl.DrawCircleV(a + (b - a) * f, 2, CPU)
				g := math.mod(t / 2.2 + seed + 0.5, 1)
				rl.DrawCircleV(b + (a - b) * g, 2, UP)
			}
		}
	}

	// hub
	pulse := 16 + math.sin(t * 2) * 6
	for i in 0 ..< 5 do rl.DrawCircleV({cx, cy}, 22 + pulse * f32(i) / 5, rl.Fade(CPU, 0.05))
	rl.DrawCircleV({cx, cy}, 22, PANEL)
	rl.DrawRing({cx, cy}, 21, 23, 0, 360, 48, CPU)
	hub := A.host[:min(7, len(A.host))]
	text(F.mono_s, hub, cx - measure(F.mono_s, hub) / 2, cy - 6, TEXT)

	n_procs := 0
	for n in N.nodes do if n.kind == .Proc do n_procs += 1
	n_hosts := len(N.nodes) - n_procs
	for &n in N.nodes {
		pos := P_(&n, cx, cy, Rx, Ry)
		alpha: f32 = 1 if related(&n, hov) else 0.25
		if n.kind == .Proc {
			n.r = 5 + min(9, math.sqrt(f32(len(n.listen) + n.est)) * 2)
			col := DIM if n.key == "hidden" else (CPU if n.est > 0 else NET)
			for i in 0 ..< min(len(n.listen), 10) {
				a := t / 1.8 + f32(i) / f32(min(len(n.listen), 10)) * math.TAU
				rl.DrawCircleV(pos + {math.cos(a), math.sin(a)} * (n.r + 6), 2, rl.Fade(NET, alpha))
			}
			rl.DrawCircleV(pos, n.r, rl.Fade(col, 0.25 * alpha))
			rl.DrawRing(pos, n.r - 1, n.r + 1, 0, 360, 32, rl.Fade(col, alpha))
			if n_procs <= 36 || &n == hov {
				label := n.name[:min(16, len(n.name))]
				text(F.sans, label, pos.x - measure(F.sans, label) / 2, pos.y + n.r + 4, rl.Fade(rl.Color{0xc9, 0xcd, 0xea, 255}, alpha))
			}
		} else {
			n.r = 5
			rl.DrawCircleV(pos, 9, rl.Fade(MEM, 0.12 * alpha))
			rl.DrawPoly(pos, 4, 5.5, 0, rl.Fade(MEM, alpha))
			if n_hosts <= 18 || &n == hov {
				out := math.cos(n.angle) >= 0
				w := measure(F.mono_s, n.name)
				text(F.mono_s, n.name, pos.x + 9 if out else pos.x - 9 - w, pos.y - 6, rl.Fade(rl.Color{0x9b, 0x93, 0xc9, 255}, alpha))
			}
		}
	}

	if hov != nil {
		N.hover = hov.key
		rl.SetMouseCursor(.POINTING_HAND)
		node_tooltip(hov, P_(hov, cx, cy, Rx, Ry), plot)
		if clicked(.LEFT) {
			field_set(&N.search, fmt.tprintf("%d", hov.pid) if hov.kind == .Proc && hov.pid != 0 else hov.name)
			N.state_f = 2
		}
		if clicked(.RIGHT) && hov.kind == .Proc && hov.pid != 0 do proc_menu(hov.pid)
	} else {
		N.hover = ""
	}
	if len(N.nodes) == 0 do text(F.sans, "No sockets", cx - measure(F.sans, "No sockets") / 2, cy + 36, MUTED)
}

find_node :: proc(key: string) -> ^Node {
	for &n in N.nodes do if n.key == key do return &n
	return nil
}

avatar_hash :: proc(s: string) -> u32 {
	h: u32 = 2166136261
	for c in transmute([]u8)s do h = (h ~ u32(c)) * 16777619
	return h
}

node_tooltip :: proc(n: ^Node, at: rl.Vector2, clip: rl.Rectangle) {
	lines := make([dynamic]string, context.temp_allocator)
	if n.kind == .Proc {
		append(&lines, fmt.tprintf("%s  (%d)", n.name, n.pid) if n.pid != 0 else n.name)
		if len(n.listen) > 0 {
			ports := strings.join(n.listen[:min(6, len(n.listen))], ", ", context.temp_allocator)
			append(&lines, fmt.tprintf("listening: %s%s", ports, "…" if len(n.listen) > 6 else ""))
		} else do append(&lines, "no listening ports")
		append(&lines, fmt.tprintf("%d established · %d remote hosts", n.est, len(n.hosts)))
		if n.pid != 0 do append(&lines, "click: filter · right-click: actions")
	} else {
		append(&lines, n.name)
		append(&lines, fmt.tprintf("%d connection%s", n.n, "s" if n.n != 1 else ""))
		append(&lines, "click: filter table")
	}
	w: f32 = 0
	for l, i in lines do w = max(w, measure(F.semi if i == 0 else F.mono_s, l))
	w += 20
	h := f32(len(lines)) * 16 + 12
	bx := min(clip.x + clip.width - w - 6, at.x + 14)
	by := max(clip.y + 6, at.y - h - 10)
	r := rl.Rectangle{bx, by, w, h}
	rl.DrawRectangleRounded(r, 8 / h, 6, rl.Fade(BG, 0.94))
	rl.DrawRectangleRoundedLinesEx(r, 8 / h, 6, 1, LINE)
	for l, i in lines do text(F.semi if i == 0 else F.mono_s, l, bx + 10, by + 8 + f32(i) * 16, TEXT if i == 0 else MUTED)
}

// ---------------------------------------------------------------- table

NET_COLS := [?]struct{ title: string, key: Net_Sort, w: f32, right: bool }{
	{"PROTO", .Proto, 76, false},
	{"PORT", .Port, 112, true},
	{"LOCAL ADDRESS", .Local, 0, false},
	{"REMOTE", .Remote, 0, false},
	{"STATE", .State, 118, false},
	{"PROCESS", .Process, 0, false},
}

net_rows :: proc() {
	clear(&N.rows)
	q := strings.to_lower(strings.trim_space(field_text(&N.search)), context.temp_allocator)
	terms := strings.fields(q, context.temp_allocator)
	for &c, i in N.conns {
		if N.state_f == 0 && !is_listen(&c) do continue
		if N.state_f == 1 && c.state != "ESTABLISHED" do continue
		if N.proto_f == 1 && is_udp(&c) do continue
		if N.proto_f == 2 && !is_udp(&c) do continue
		if N.hide_loop && is_loopback(c.local) && (is_listen(&c) || is_loopback(c.peer)) do continue
		if !match_terms(c.hay, terms) do continue
		append(&N.rows, i)
	}
	slice.sort_by(N.rows[:], proc(ai, bi: int) -> bool {
		a, b := &N.conns[ai], &N.conns[bi]
		c: int
		switch N.sort {
		case .Proto:   c = strings.compare(a.proto, b.proto)
		case .Port:    c = cmp(a.lport, b.lport)
		case .Local:   c = strings.compare(a.local, b.local)
		case .Remote:  c = strings.compare(a.peer, b.peer); if c == 0 do c = cmp(a.pport, b.pport)
		case .State:   c = strings.compare(a.state, b.state)
		case .Process:
			na := proc_name(a.pid) if a.pid != 0 else "~"
			nb := proc_name(b.pid) if b.pid != 0 else "~"
			c = strings.compare(na, nb)
		}
		if c == 0 do return a.lport < b.lport
		return c > 0 if N.desc else c < 0
	})
}

draw_net_table :: proc(r: rl.Rectangle, live: bool) {
	card(r)
	mouse := rl.GetMousePosition()
	fx := r.x + 14
	fy := r.y + 12
	if p, w := chips(fx, fy, {"Listening", "Established", "All"}, N.state_f, live); true {
		if p >= 0 do N.state_f = p
		fx += w + 10
	}
	if p, w := chips(fx, fy, {"TCP+UDP", "TCP", "UDP"}, N.proto_f, live); true {
		if p >= 0 do N.proto_f = p
		fx += w + 14
	}
	if toggle({fx, fy + 3, 0, 24}, "Hide loopback", N.hide_loop) do N.hide_loop = !N.hide_loop

	net_rows()
	inner := rl.Rectangle{r.x + 1, r.y + 52, r.width - 12, r.height - 53}
	total := inner.width - 16
	fixed: f32 = 0
	for c in NET_COLS do fixed += c.w
	flex := max(total - fixed, 240)
	ws: [len(NET_COLS)]f32
	for c, i in NET_COLS do ws[i] = c.w
	ws[2], ws[3], ws[5] = flex * 0.30, flex * 0.36, flex * 0.34

	x := inner.x + 8
	for c, i in NET_COLS {
		if head_cell({x, inner.y, ws[i], HEAD_H}, c.title, N.sort == c.key, N.desc, c.right, live) {
			if N.sort == c.key do N.desc = !N.desc
			else { N.sort = c.key; N.desc = false }
		}
		x += ws[i]
	}
	rl.DrawLineV({inner.x, inner.y + HEAD_H}, {inner.x + inner.width + 10, inner.y + HEAD_H}, LINE_SOFT)

	RH :: 30
	body := rl.Rectangle{inner.x, inner.y + HEAD_H, inner.width, inner.height - HEAD_H}
	content := f32(len(N.rows)) * RH
	if live && rl.CheckCollisionPointRec(mouse, body) do N.scroll -= rl.GetMouseWheelMove() * RH * 3
	N.scroll = clamp(N.scroll, 0, max(content - body.height, 0))
	if len(N.rows) == 0 {
		msg := "No sockets match those filters."
		text(F.sans, msg, body.x + (body.width - measure(F.sans, msg)) / 2, body.y + 40, MUTED)
	}

	scissor({body.x, body.y, body.width + 10, body.height})
	first := int(N.scroll / RH)
	last := min(len(N.rows), first + int(body.height / RH) + 2)
	for ri in first ..< last {
		c := &N.conns[N.rows[ri]]
		y := body.y + f32(ri) * RH - N.scroll
		rr := rl.Rectangle{body.x, y, body.width + 10, RH}
		hot := live && !N.bar_drag && rl.CheckCollisionPointRec(mouse, rr) && rl.CheckCollisionPointRec(mouse, body)
		lit := N.hover != "" && (N.hover == fmt.tprintf("p%d", c.pid) || N.hover == fmt.tprintf("h%s", c.peer))
		if c.inode == N.selected && c.inode != 0 {
			rl.DrawRectangleRec(rr, rl.Fade(CPU, 0.12))
			rl.DrawRectangleRec({rr.x, rr.y, 3, rr.height}, CPU)
		} else if hot || lit {
			rl.DrawRectangleRec(rr, rl.Fade(CPU, 0.06))
		}
		rl.DrawLineV({rr.x, y + RH}, {rr.x + rr.width, y + RH}, rl.Fade(LINE_SOFT, 0.6))
		net_row(c, inner.x + 8, y, RH, ws)
		if hot && clicked(.LEFT) {
			N.selected = c.inode
			if double_click() && c.pid != 0 do show_process(c.pid)
		}
		if hot && clicked(.RIGHT) { N.selected = c.inode; conn_menu(c) }
	}
	rl.EndScissorMode()
	N.scroll = scrollbar({r.x + r.width - 10, body.y + 4, 6, body.height - 8}, N.scroll, content, body.height, &N.bar_drag, &N.bar_grab, live)
}

net_row :: proc(c: ^Conn, x0, y, h: f32, ws: [len(NET_COLS)]f32) {
	x := x0
	for col, i in NET_COLS {
		cx, cw := x + 8, ws[i] - 16
		switch col.key {
		case .Proto:
			udp := is_udp(c)
			label := strings.to_upper(c.proto, context.temp_allocator)
			pc := AMBER if udp else MEM
			pr := rl.Rectangle{cx, y + 7, measure(F.mono_s, label) + 12, 16}
			rl.DrawRectangleRounded(pr, 0.35, 4, rl.Fade(pc, 0.16))
			text_mid(F.mono_s, label, pr.x + 6, pr.y, pr.height, pc)
		case .Port:
			s := svc(c.lport)
			right := cx + cw
			if s != "" {
				text_right(F.mono_s, s, right, y, h, DIM)
				right -= measure(F.mono_s, s) + 6
			}
			text_right(F.semi, fmt.tprintf("%d", c.lport), right, y, h, TEXT)
		case .Local:
			text_mid(F.mono, fit(F.mono, c.local, cw), cx, y, h, DIM if is_loopback(c.local) else TEXT)
		case .Remote:
			if is_listen(c) || is_wildcard(c.peer) {
				text_mid(F.sans, "—", cx, y, h, DIM)
			} else {
				s := svc(c.pport)
				addr := fmt.tprintf("%s:%d", c.peer, c.pport)
				sw := measure(F.mono_s, s) + 8 if s != "" else 0
				shown := fit(F.mono, addr, cw - sw)
				text_mid(F.mono, shown, cx, y, h, TEXT)
				if s != "" do text_mid(F.mono_s, s, cx + measure(F.mono, shown) + 6, y, h, DIM)
			}
		case .State:
			sc := MUTED
			bg := PANEL2
			switch c.state {
			case "LISTEN":                    sc, bg = NET, rl.Fade(NET, 0.15)
			case "ESTABLISHED":               sc, bg = CPU, rl.Fade(CPU, 0.15)
			case "TIME_WAIT", "CLOSE_WAIT":   sc, bg = AMBER, rl.Fade(AMBER, 0.12)
			}
			sr := rl.Rectangle{cx, y + 7, measure(F.mono_s, c.state) + 14, 16}
			rl.DrawRectangleRounded(sr, 1, 6, bg)
			text_mid(F.mono_s, c.state, sr.x + 7, sr.y, sr.height, sc)
		case .Process:
			if c.pid != 0 {
				name := proc_name(c.pid)
				avatar(cx, y + 5, 20, name)
				pid := fmt.tprintf("%d", c.pid)
				nw := cw - 28 - measure(F.mono_s, pid) - 8
				shown := fit(F.sans, name, nw)
				text_mid(F.sans, shown, cx + 28, y, h, TEXT)
				text_mid(F.mono_s, pid, cx + 28 + measure(F.sans, shown) + 6, y, h, DIM)
			} else {
				text_mid(F.sans, "hidden · other user", cx, y, h, DIM)
			}
		}
		x += ws[i]
	}
}

conn_menu :: proc(c: ^Conn) {
	local := fmt.tprintf("%s:%d", c.local, c.lport)
	remote := "" if is_listen(c) || is_wildcard(c.peer) else fmt.tprintf("%s:%d", c.peer, c.pport)
	name := proc_name(c.pid) if c.pid != 0 else "other user"
	menu_begin(fmt.tprintf("%s · %s %s", name, strings.to_upper(c.proto, context.temp_allocator), local))
	menu_add("Show process", .Show_Process, n = c.pid, disabled = c.pid == 0)
	menu_add(fmt.tprintf("Only “%s”", name), .Net_Filter, s = fmt.tprintf("%d", c.pid), disabled = c.pid == 0)
	menu_add(fmt.tprintf("Copy %s", local), .Copy, s = local, sep = true)
	menu_add(fmt.tprintf("Copy %s", remote) if remote != "" else "Copy remote address", .Copy, s = remote, disabled = remote == "")
	menu_add("Copy PID", .Copy, s = fmt.tprintf("%d", c.pid), disabled = c.pid == 0)
	if c.pid != 0 do menu_add_proc_actions(c.pid)
}

// True on the second click within 350 ms (call only on a press).
double_click :: proc() -> bool {
	@(static) last: f64
	now := rl.GetTime()
	d := now - last
	last = now
	return d < 0.35
}
