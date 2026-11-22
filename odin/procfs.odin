package remote_tasks

// Direct /proc sampling: no helper processes, no per-sample heap churn beyond the snapshot arena.

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"
import "core:sys/linux"

Proc :: struct {
	pid, ppid: int,
	name:      string,
	user:      string,
	state:     u8, // R S D T Z I ...
	cpu:       f32, // share of total CPU across all cores, 0..100
	rss:       u64, // bytes
	started:   i64, // unix seconds
	command:   string,
	kernel:    bool,
	hay:       string, // lowercased "name pid user command", for search
	ticks:     u64, // utime + stime, for the next delta
}

Snapshot :: struct {
	arena:       virtual.Arena,
	procs:       [dynamic]Proc,
	cpu_total:   f32, // 0..100
	mem_total:   u64,
	mem_used:    u64,
	jiffies:     u64, // sum of all /proc/stat cpu fields
	kernel_hidden: int,
}

HZ :: 100 // USER_HZ; 100 on every mainstream Linux build

@(private = "file") boot_time: i64
@(private = "file") page_size: u64 = 4096 // x86_64 / most arm64; fine for the slice
@(private = "file") users: map[u32]string

procfs_init :: proc() {
	buf: [64 * 1024]u8
	if data, ok := read_small("/etc/passwd", buf[:]); ok {
		for line in strings.split_lines_iterator(&data) {
			parts := strings.split_n(line, ":", 4, context.temp_allocator)
			if len(parts) < 3 do continue
			uid, uok := strconv.parse_uint(parts[2])
			if uok do users[u32(uid)] = strings.clone(parts[0])
		}
	}
	if data, ok := read_small("/proc/stat", buf[:]); ok {
		for line in strings.split_lines_iterator(&data) {
			if strings.has_prefix(line, "btime ") {
				v, _ := strconv.parse_i64(strings.trim_space(line[6:]))
				boot_time = v
			}
		}
	}
	free_all(context.temp_allocator)
}

// Reads a small pseudo-file into `buf` without allocating. Returns the bytes read as a string.
read_small :: proc(path: string, buf: []u8) -> (string, bool) {
	pbuf: [128]u8
	if len(path) >= len(pbuf) do return "", false
	copy(pbuf[:], path)
	fd, err := linux.open(cstring(&pbuf[0]), {})
	if err != nil do return "", false
	defer linux.close(fd)
	total := 0
	for total < len(buf) {
		n, rerr := linux.read(fd, buf[total:])
		if rerr != nil || n <= 0 do break
		total += n
	}
	return string(buf[:total]), true
}

@(private = "file")
read_jiffies :: proc() -> u64 {
	buf: [4096]u8
	data, ok := read_small("/proc/stat", buf[:])
	if !ok do return 0
	line, _ := strings.split_lines_iterator(&data)
	fields := strings.fields(line, context.temp_allocator) // "cpu" user nice system idle iowait irq softirq steal
	total: u64
	for f in fields[1:min(len(fields), 9)] {
		v, _ := strconv.parse_u64(f)
		total += v
	}
	return total
}

@(private = "file")
read_idle :: proc() -> u64 {
	buf: [4096]u8
	data, _ := read_small("/proc/stat", buf[:])
	line, _ := strings.split_lines_iterator(&data)
	fields := strings.fields(line, context.temp_allocator)
	if len(fields) < 6 do return 0
	idle, _ := strconv.parse_u64(fields[4])
	iow, _ := strconv.parse_u64(fields[5])
	return idle + iow
}

@(private = "file") prev_idle: u64

// Builds a new snapshot. `prev` (may be nil) supplies per-process tick counts for CPU deltas.
sample :: proc(prev: ^Snapshot) -> ^Snapshot {
	s := new(Snapshot)
	_ = virtual.arena_init_growing(&s.arena)
	alloc := virtual.arena_allocator(&s.arena)
	s.procs = make([dynamic]Proc, 0, 1024, alloc)

	s.jiffies = read_jiffies()
	idle := read_idle()
	dj: u64 = 0
	if prev != nil && s.jiffies > prev.jiffies do dj = s.jiffies - prev.jiffies
	if dj > 0 && idle >= prev_idle {
		s.cpu_total = 100 * (1 - f32(idle - prev_idle) / f32(dj))
	}
	prev_idle = idle

	// Previous ticks by pid, for the CPU delta.
	prev_ticks: map[int]u64
	prev_ticks.allocator = context.temp_allocator
	if prev != nil {
		reserve(&prev_ticks, len(prev.procs))
		for p in prev.procs do prev_ticks[p.pid] = p.ticks
	}

	// Memory.
	{
		buf: [4096]u8
		data, _ := read_small("/proc/meminfo", buf[:])
		avail: u64
		for line in strings.split_lines_iterator(&data) {
			if strings.has_prefix(line, "MemTotal:") do s.mem_total = meminfo_kb(line) * 1024
			else if strings.has_prefix(line, "MemAvailable:") do avail = meminfo_kb(line) * 1024
		}
		s.mem_used = s.mem_total - min(avail, s.mem_total)
	}

	dir_fd, derr := linux.open("/proc", {.DIRECTORY})
	if derr != nil do return s
	defer linux.close(dir_fd)

	dents: [32 * 1024]u8
	for {
		n, err := linux.getdents(dir_fd, dents[:])
		if err != nil || n <= 0 do break
		off := 0
		for d in linux.dirent_iterate_buf(dents[:n], &off) {
			name := linux.dirent_name(d)
			pid, ok := strconv.parse_int(name, 10)
			if !ok do continue
			p, pok := read_proc(pid, alloc)
			if !pok do continue
			if pt, had := prev_ticks[pid]; had && dj > 0 && p.ticks >= pt {
				p.cpu = 100 * f32(p.ticks - pt) / f32(dj)
			}
			append(&s.procs, p)
		}
	}
	free_all(context.temp_allocator)
	return s
}

snapshot_free :: proc(s: ^Snapshot) {
	if s == nil do return
	virtual.arena_destroy(&s.arena)
	free(s)
}

@(private = "file")
meminfo_kb :: proc(line: string) -> u64 {
	f := strings.fields(line, context.temp_allocator)
	if len(f) < 2 do return 0
	v, _ := strconv.parse_u64(f[1])
	return v
}

@(private = "file")
read_proc :: proc(pid: int, alloc: mem.Allocator) -> (p: Proc, ok: bool) {
	path: [64]u8
	buf: [4096]u8

	stat := read_small(fmt.bprintf(path[:], "/proc/%d/stat", pid), buf[:]) or_return
	// "pid (comm) state ppid ..." — comm may contain spaces or parens, so split on the last ')'.
	lp := strings.index_byte(stat, '(')
	rp := strings.last_index_byte(stat, ')')
	if lp < 0 || rp < lp || rp + 2 >= len(stat) do return
	p.pid = pid
	p.name = strings.clone(stat[lp + 1:rp], alloc)
	rest := stat[rp + 2:]
	// Fields after comm, 0-based: 0 state, 1 ppid, 11 utime, 12 stime, 19 starttime, 21 rss
	i := 0
	for f in strings.fields_iterator(&rest) {
		switch i {
		case 0:  p.state = f[0]
		case 1:  p.ppid, _ = strconv.parse_int(f)
		case 11: v, _ := strconv.parse_u64(f); p.ticks += v
		case 12: v, _ := strconv.parse_u64(f); p.ticks += v
		case 19: v, _ := strconv.parse_i64(f); p.started = boot_time + v / HZ
		case 21: v, _ := strconv.parse_u64(f); p.rss = v * page_size
		}
		i += 1
		if i > 21 do break
	}
	p.kernel = p.pid == 2 || p.ppid == 2

	st: linux.Stat
	if linux.stat(proc_dir_cstr(&path, pid), &st) == nil {
		uid := u32(st.uid)
		if u, found := users[uid]; found do p.user = u
		else do p.user = fmt.aprintf("%d", uid, allocator = alloc)
	}

	if cmd, cok := read_small(fmt.bprintf(path[:], "/proc/%d/cmdline", pid), buf[:]); cok && len(cmd) > 0 {
		b := transmute([]u8)strings.clone(strings.trim_right(cmd, "\x00"), alloc)
		for &c in b do if c < ' ' do c = ' ' // NULs between args; also flatten newlines/tabs in -e scripts
		p.command = string(b)
		// comm is capped at 15 chars; recover the full name from argv[0] when it extends it.
		if len(p.name) == 15 {
			argv0 := p.command
			if sp := strings.index_byte(argv0, ' '); sp >= 0 do argv0 = argv0[:sp]
			if sl := strings.last_index_byte(argv0, '/'); sl >= 0 do argv0 = argv0[sl + 1:]
			if len(argv0) > 15 && strings.has_prefix(argv0, p.name) do p.name = argv0
		}
	} else {
		p.command = fmt.aprintf("[%s]", p.name, allocator = alloc)
	}
	p.hay = strings.to_lower(fmt.tprintf("%s %d %s %s", p.name, p.pid, p.user, p.command), alloc)
	return p, true
}

@(private = "file")
proc_dir_cstr :: proc(path: ^[64]u8, pid: int) -> cstring {
	s := fmt.bprintf(path[:63], "/proc/%d", pid)
	path[len(s)] = 0
	return cstring(&path[0])
}

current_user :: proc() -> string {
	return users[u32(linux.getuid())] or_else ""
}

send_signal :: proc(pid: int, sig: linux.Signal) -> bool {
	return linux.kill(linux.Pid(pid), sig) == nil
}
