# Remote Tasks — Odin port

Remote Tasks in Odin + raylib: Processes, Remotes and Logs, as a single ~1.6 MB static binary.

![Overview](docs/title.png)
![Remote](docs/remote.png)
![Processes](docs/processes.png)
![Logs](docs/logs.png)



This branch holds only the Odin port. The original Electron app is on the [`main`](https://github.com/hazlema/linux-gui-taskman/tree/main) branch.

```sh
odin build . -out:remote-tasks -o:speed && ./remote-tasks
```

Needs only the Odin compiler (raylib ships in `vendor:raylib`, statically linked). Linux only: data
comes straight from `/proc`.

## Pages

**Overview** — a grid of monitor cards with bar charts (2 or 3 columns by width, masonry layout):
- CPU: per-thread usage bars, total history, load average, clock speed
- System: host, OS, kernel, session, CPU, cores/threads, memory, GPUs, board, firmware, boot time,
  uptime (click a row to copy it)
- Memory: used / cache / free bar, swap, history
- GPUs: busy %, VRAM, temperature, power, fan, history. AMD via sysfs; NVIDIA via NVML, which is
  loaded at runtime from the driver's `libnvidia-ml.so.1` when present (no build or link dependency)
- Temperatures: every hwmon sensor grouped as CPU / GPU / NVMe / RAM / network, coloured against the
  sensor's own high/critical limits (marked on the bar); fans when the board exposes them
- Drives: local filesystems from `/proc/self/mounts` with free space (network mounts are skipped so a
  dead server can't stall the UI)
- Disk activity and Network: mirrored read/write and down/up history from `/proc/diskstats` and
  `/proc/net/dev` (physical NICs only, so bridges and tunnels aren't double-counted)

Hover any bar for its value. To add a monitor, write a sample proc, a draw proc and a height proc in
`overview.odin` and append them to `MONITORS`.

**Processes**
- Process table: sort by any column, search (name/PID/user/command), hide kernel threads,
  scrolling + draggable scrollbar, selection, ↑ ↓ PgUp PgDn Home End, row order held while hovering
- Per-process CPU sparkline, CPU and memory meters, total CPU/memory history charts
- Right-click menu: copy PID/command, suspend/resume, end/force kill (with confirm), toasts
- Details drawer (click a row, Enter, or menu → Details): CPU/memory history, process, memory,
  files & I/O (exe, cwd, open files, disk I/O, ctx switches, OOM score, cgroup), full command,
  children (click to jump), environment (collapsible). Click any value to copy it; "Copy all"
  copies everything as sectioned text. Fields the kernel hides from other users show "no permission".

**Remotes** — sockets from `/proc/net/{tcp,tcp6,udp,udp6}`, matched to processes through the
`socket:[inode]` links in `/proc/<pid>/fd` (sockets of other users' processes show as hidden unless
run as root, same as `ss`/`lsof`).
- Stat cards: listening ports, established connections, unique remote hosts, processes with sockets
- Animated constellation: processes on the inner ring, remote hosts on the outer, packets travelling
  along live links, listening ports orbiting their process; hover for details, click to filter,
  right-click for process actions
- Table: Listening / Established / All, TCP / UDP, hide loopback, search, sort; right-click to copy
  addresses, jump to the process, or kill it; double-click a row to open its process

**Logs** — a reader thread follows `journalctl -f -o json` (falls back to `tail -F /var/log/syslog`).
- Activity chart (last 2 min, stacked by level) and busiest sources (last 10 min, click to filter)
- Level filter, source filter, follow / jump to latest, live filter with `-word` excludes and match
  highlighting
- Enter in the search box searches the whole journal (`journalctl -g`) in the background
- Details drawer and right-click menu: copy message/line, only this source, surrounding lines,
  show/kill the logging process

**Everywhere**: sidebar with "Currently" CPU/memory gauges (threads busy, GB used), badges (CPU temperature, process count, listening
ports, errors in the last 5 min); Ctrl+1/2/3/4 switch pages; `/` or Ctrl+F search; Space pause; Esc backs out. Ctrl +/−/0 (or the sidebar "Text size" control) zooms the whole UI from 90% to 150%; fonts are re-rasterised at each size so text stays sharp, and the choice is saved to `~/.config/remote-tasks/odin.conf`.

## Cost
Idle CPU on this machine: Processes ~1%, Logs ~1% (while streaming the journal), Remotes ~4% (the
constellation animates at 30 fps). The socket scan (~15 ms) runs every sample only while Remotes is
open.

## Notes
- Redraws only on input, once per sample, or when log lines arrive (`EnableEventWaiting` + a ticker thread that calls
  `glfwPostEmptyEvent`), so it idles near 0% CPU.
- raylib detects clicks by diffing button state between frames, which drops presses that start and
  end inside one poll (touchpad taps, while event-waiting). `main.odin` hooks the GLFW mouse/key
  callbacks to latch them.
- With an input method (ibus) running, typed characters arrive a keystroke or two after their key
  events, so Esc or Enter can overtake them. Search fields keep accepting late characters for a short,
  sliding window after losing focus, and the full-journal search waits 150 ms after Enter.
- raygui ended up unused: its widgets read the same per-frame state (missed taps) and its text box
  takes one character per frame, so typing/pastes lost characters. Widgets here are hand-drawn.
