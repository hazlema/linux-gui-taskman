# Remote Tasks — Odin slice

A thin vertical slice of Remote Tasks in Odin + raylib, to judge whether a native rewrite keeps the
functionality while cutting the weight.

```sh
odin build . -out:remote-tasks -o:speed && ./remote-tasks
```

Needs only the Odin compiler (raylib ships in `vendor:raylib`, statically linked). Linux only: data
comes straight from `/proc`.

## In the slice
- Process table: sort by any column, search (name/PID/user/command), hide kernel threads,
  scrolling + draggable scrollbar, selection, ↑ ↓ PgUp PgDn Home End, row order held while hovering
- Per-process CPU sparkline, CPU and memory meters, total CPU/memory history charts
- Right-click menu: copy PID/command, suspend/resume, end/force kill (with confirm), toasts
- Keys: `/` or Ctrl+F search, Esc, Space pause, Delete / Shift+Delete

## Notes
- Redraws only on input or once per sample (`EnableEventWaiting` + a ticker thread that calls
  `glfwPostEmptyEvent`), so it idles near 0% CPU.
- raylib detects clicks by diffing button state between frames, which drops presses that start and
  end inside one poll (touchpad taps, while event-waiting). `main.odin` hooks the GLFW mouse/key
  callbacks to latch them.
- raygui ended up unused: its widgets read the same per-frame state (missed taps) and its text box
  takes one character per frame, so typing/pastes lost characters. Widgets here are hand-drawn.
