# Architecture

Two binaries (`teru`, `teruwm`), one source tree, one library (`libteru`).
This doc is the map. For user-facing behavior see
[KEYBINDINGS.md](KEYBINDINGS.md) and [CONFIGURATION.md](CONFIGURATION.md);
for the JSON-RPC surface see [MCP-API.md](MCP-API.md).

```
┌────────────────────────┐        ┌─────────────────────────┐
│  teru  (terminal/mux)  │        │  teruwm  (compositor)   │
│  src/main.zig          │        │  src/compositor/main.zig│
│                        │        │                         │
│  - windowed / --raw    │        │  - wlroots root comp    │
│  - session daemon      │        │  - hosts teru panes     │
│  - MCP 22 tools        │        │    + XDG + XWayland     │
│                        │        │  - MCP 42 tools         │
└──────┬─────────────────┘        └──────┬──────────────────┘
       │                                  │
       │     both link libteru (src/lib.zig)
       │                                  │
       v                                  v
┌──────────────────────────────────────────────────────────┐
│ libteru (static library, Zig-only, no GPU, no libc-uses  │
│ that aren't in compat.zig)                               │
│                                                          │
│  core/      Grid · VtParser · Pane · Multiplexer · …     │
│  render/    SoftwareRenderer · FontAtlas · BarRenderer · │
│             PushWidget · BarWidget                       │
│  tiling/    LayoutEngine · 8 layout algorithms           │
│  agent/     McpServer · OSC 9999 · PaneBackend · hooks   │
│  graph/     ProcessGraph (DAG)                           │
│  persist/   Session · Scrollback compression             │
│  config/    Config · Keybinds · ConfigWatcher · themes   │
│  server/    daemon · IPC · wire protocol                 │
│  pty/       PosixPty · WinPty · RemotePty                │
│  platform/  X11 · Wayland · AppKit · Win32               │
└──────────────────────────────────────────────────────────┘
```

## libteru — the shared core

Pure Zig. No system libs beyond what `compat.zig` wraps (libc file I/O,
clock, fork+exec). Both binaries link this and add their own platform
integrations on top.

| Subsystem | What lives here | Notable constraints |
|---|---|---|
| `core/Grid.zig` | Character grid, cursor, scroll region, alt screen, dirty-row tracking | Cursor is always in bounds. All mutations bump `dirty_row_min/max` so the renderer only repaints what changed. |
| `core/VtParser.zig` | VT100/xterm state machine | Pure function over bytes → Grid mutations. Zero allocations. Zero I/O. CSI params capped at 16; OSC bounded — overflow truncates, never crashes. |
| `core/Pane.zig` | PTY + Grid + VtParser per pane | Backend-polymorphic (`.local` = real PTY; `.remote` = daemon-backed). |
| `core/Multiplexer.zig` | Multi-pane orchestrator for standalone `teru` | Owns pane list, active pane, workspaces, key dispatch. |
| `core/Selection.zig` · `ViMode.zig` · `Clipboard.zig` | Text selection, copy mode, xclip/wl-clipboard/pbcopy/Win32 CF_UNICODETEXT | Selection coords are absolute (scrollback-aware). |
| `render/software.zig` | `@Vector(4, u32)` SIMD alpha-blended renderer | Zero allocations in the hot path. `renderDirty` only touches rows inside `grid.dirty_row_min..=max`. |
| `render/FontAtlas.zig` | stb_truetype rasterization | 607 glyph slots cached at startup. No fontconfig. |
| `render/BarRenderer.zig` | Bar compositor shared by teru and teruwm | Widget dispatch, color thresholds, class → palette resolution. |
| `render/BarWidget.zig` · `PushWidget.zig` | Widget parsing and push-widget storage | Fixed-size arrays; no heap. |
| `render/Keycaps.zig` | Keycap painter for teruwm's keystroke overlay | Pure pixels; one bitmap allocation, glyphs rasterized on first use. |
| `tiling/` | Layout engine | 8 pure functions (rect-in → rects-out). Workspace state + layout cycling. |
| `agent/McpServer.zig` · `McpDispatch.zig` | 22-tool MCP server for teru | Line-delimited JSON-RPC over Unix socket (since v0.4.14). Dispatch table + schemas assembled at compile time. |
| `agent/McpBridge.zig` | `--mcp-server` stdio proxy | Line-JSON proxy between stdin/stdout and the Unix socket. |
| `agent/in_band.zig` | OSC 9999 in-band MCP | Agents inside a teru pane call tools over the PTY — zero socket, zero subprocess. |
| `agent/protocol.zig` | OSC 9999 parser | Parses `agent:start` / `status` / `stop` events + `query` (in-band MCP); updates ProcessGraph. |
| `agent/PaneBackend.zig` | Claude Code `CustomPaneBackend` protocol | 7-op JSON-RPC wire format. |
| `graph/ProcessGraph.zig` | DAG of processes/agents | Per-pane + per-agent nodes, lifecycle tracking, MCP-queryable. |
| `persist/Session.zig` | Binary (re)serialization of multiplexer state | Survives across daemon restarts. |
| `persist/Scrollback.zig` | Command-stream compression | Keyframe+delta; ~20–50× vs expanded cell buffers. |
| `config/` | Config parse, hot-reload, keybinds | inotify/kqueue/poll; `include` directive. |
| `server/` | Session daemon, wire protocol, cross-platform IPC | Unix sockets on POSIX, named pipes on Windows. Same framing. |
| `pty/` | `PosixPty` + `WinPty` (ConPTY) + `RemotePty` (daemon client) | `pty.zig` is comptime dispatch to the right backend. |
| `platform/` | Windowing/input for each OS | X11 (pure XCB), Wayland (xdg-shell, hand-declared), AppKit, Win32. |

## `teru` — the terminal / multiplexer

`src/main.zig` entry. Event loop owns the window, reads PTYs, drives
VtParser → Grid, then renders on demand. Four modes:

| Mode | Invocation | What it does |
|---|---|---|
| **windowed** | `teru` | Opens an X11 / Wayland / AppKit / Win32 window. |
| **raw TTY** | `teru --raw` | Uses the host TTY directly; no window. SSH/container use. |
| **named session** | `teru -n NAME` | Auto-starts or attaches to a headless daemon (`src/server/daemon.zig`). PTYs survive window close. |
| **stdio MCP proxy** | `teru --mcp-server` (alias `--mcp-bridge`) | Pipes stdin/stdout JSON-RPC to a running teru's socket; for embedding as an MCP subprocess (Claude Code, agent workflows). |

### Session daemon

A single daemon process per `-n NAME`. Owns all PTY master fds; clients
(windows) connect over a Unix socket (named pipe on Windows) and subscribe
to frame updates. Wire protocol: a 5-byte header per message, then
binary payload. Clients can disconnect and reconnect; PTYs keep running.

### MCP server (22 tools)

`src/agent/McpServer.zig`. See [MCP-API.md](MCP-API.md#teru-terminal-mcp--22-tools)
for the tool list. Socket path: `$XDG_RUNTIME_DIR/teru-mcp-$PID.sock`.

## `teruwm` — the Wayland compositor

`src/compositor/main.zig`. Wraps [wlroots 0.18](https://gitlab.freedesktop.org/wlroots/wlroots).
Not a terminal — it's a display server. You launch it from a TTY and it
owns the keyboard, cursor, and display. Hosts native terminal panes
(libteru `Pane`s rendered into scene buffers) and arbitrary
Wayland/XWayland clients side by side.

### Multi-output — the three-rule model (v0.4.20)

Workspace/output relationships follow three rules that eliminate
entire classes of multi-monitor bugs:

1. **Rule 1 — `Node.workspace` is *identity*.** Every node has a home
   workspace (`0..9` or `HIDDEN_WS` for parked scratchpads). The only
   function that mutates it is `moveNodeToWorkspace`.
2. **Rule 2 — `Output.workspace` is a *viewport*.** Each connected
   output declares which workspace it's currently showing. The only
   function that mutates it is `focusWorkspace`, which implements
   xmonad's pull-swap: if another output is showing the target, that
   output takes the focused output's previous workspace.
3. **Rule 3 — visibility is *derived*, never toggled.** A node
   renders iff some output shows its workspace. `recomputeVisibility`
   walks the registry after any R1 or R2 mutation.

All four workspace-switch cases — equal-return, no-collision,
collision-pull, first-show — live in one 15-line function. The old
`setWorkspaceVisibility(ws, bool)` toggle is gone; single-output
behavior is the degenerate case of the multi-output loop.

New actions: `focus_output_next` (Mod+O), `move_to_output_next`
(Mod+Shift+O). Workspace actions (`workspace_1..0`,
`pane_move_to_1..0`) are unchanged — they always target the focused
output, so single-monitor muscle memory is preserved.

```
         TTY / libinput / DRM
                │
                v
    ┌───────────────────────┐
    │   wlroots backend     │
    │   scene graph         │
    └───────┬───────────────┘
            │
            v
┌────────────────────────────────────────────────────────────┐
│  Server                src/compositor/Server.zig           │
│                                                            │
│  ├─ Bar (top + bottom)    compositor/Bar.zig               │
│  ├─ NodeRegistry[256]     compositor/Node.zig              │
│  ├─ TerminalPane[]        compositor/TerminalPane.zig      │
│  │   (libteru Pane in a wlr_scene_buffer)                  │
│  ├─ XdgView / XwaylandView  (wlroots client surfaces)      │
│  ├─ LayoutEngine          (libteru/tiling)                 │
│  ├─ push_widgets[32]      (libteru/render/PushWidget)      │
│  ├─ active_keymap_name                                     │
│  └─ WmMcpServer           compositor/WmMcpServer.zig       │
└────────────────────────────────────────────────────────────┘
```

### XDG and XWayland

`XdgView` creates a `wlr_scene_xdg_surface` and listens for `map` /
`unmap` / `destroy` / `commit`. On the client's first commit we send
`wlr_xdg_toplevel_set_size(0, 0)` to satisfy the protocol's initial-
configure requirement — without this, Chromium/Electron/foot time out
and destroy the surface (was a real bug, fixed in commit 03f8c7e).

XWayland is lazy: `wlr_xwayland_create(display, compositor, true)` reserves
a display socket at startup, spawns the Xwayland process on first
connection. We export `DISPLAY=:N` into the compositor env so child
processes find it.

### Rendering pipeline

```
PTY byte → ptyReadable() → readAndProcess() → grid.dirty = true
                                                (coalesced)
vsync → handleFrame() → renderIfDirty() → SoftwareRenderer.renderDirty()
                     → wlr_scene_buffer_set_buffer_with_damage()
```

Rendering only happens in the frame callback. PTY reads mark the grid
dirty and are coalesced — 100 reads between two vblanks produce one
paint. This is how the compositor keeps event-loop lag below libinput's
threshold even during `yes > /dev/null`.

The terminal pane framebuffer is sized to the **full allocated rect**,
not the integer cell grid, so leftover pixels (less than one cell) fall
outside the grid loop but are bg-filled by `renderRange`. Consequence:
inter-pane gaps are always exactly `wm_config.gap` — no visual
asymmetry from rounding.

### Presentation — vsync, tearing, and VRR

A page flip normally lands only on a vblank tick. On a 165 Hz panel that is
one every 6.06 ms, so a frame finishing a hair past the deadline is not shown
late — it is shown a **whole refresh** late. Measured on eDP-1 (2560x1600,
165 Hz) with a fullscreen game, flip intervals were quantised to exact vblank
multiples with nothing in between:

| interval | share |
|---|---|
| 1x vblank (6.06 ms) | 77.3% |
| 2x vblank (12.12 ms) | 21.8% |
| 3x+ | 0.9% |

Mean 7.49 ms = 133 fps, from a workload that clears 165 fps three frames out of
four. Neither CPU nor GPU was saturated (GPU 38-63% util, `GpuIdle` as the
active clock-throttle reason).

Two mechanisms attack this, and **which one applies depends on the machine**:

- **`wp_tearing_control_v1`** (`Server.tearingWanted()`) — needs the client to
  opt in via the protocol *and* a fullscreen node. It requests an async page
  flip, which the DRM backend only performs on a **directly scanned-out client
  buffer**.
- **VRR / adaptive sync** (`Server.vrrWanted()`) — gated on a fullscreen node
  only, since VRR is invisible to the client and needs no opt-in. It is a CRTC
  property that applies to **ordinary composited flips**.

On a hybrid-GPU (PRIME) laptop, tearing is dead code. `startt` pins scanout and
render to the iGPU so the dGPU can suspend, so a dGPU-rendered frame must be
copied into iGPU memory before scanout — direct scanout never happens and the
async flip is refused every time. The tell is a primary plane whose fb is
`allocated by = teruwm` with `modifier=0x0` (LINEAR), plus one
`i915_gem_object_destroy` per frame. **VRR is the only mechanism that works
there**, which covers every NVIDIA Optimus machine.

Both are applied in `miozu_scene_output_commit_ex()`. When neither is wanted it
delegates to `wlr_scene_output_commit()` unchanged, so the desktop path is
byte-identical. Adaptive sync is written only on frames where the desired state
*changes* — toggling it can force a modeset, so it must not be set per frame —
and a `wlr_output_test_state()` probe drops the request rather than lose the
frame if the driver refuses.

VRR is gated on fullscreen rather than always-on because some panels flicker
when the refresh rate swings while the screen is mostly static, which is the
desktop's normal condition. Verify with:

```bash
modetest -M i915 -c | grep -A3 vrr_capable   # panel capability
modetest -M i915 -p | grep -A3 VRR_ENABLED   # 1 only while fullscreen
```

To measure real presented frame rate — not what the app claims — count page
flips: enable `drm:drm_vblank_event_delivered` in `/sys/kernel/tracing` and
histogram the timestamp deltas. (`i915:intel_crtc_flip_done` never fires on
this hardware.)

### Hot restart

`teruwm_restart` MCP tool → sets `restart_pending = true` → next frame
callback calls `execRestart()`:

1. Serialize to `$XDG_RUNTIME_DIR/teruwm-restart.bin`: pane count, active
   workspace, per-workspace layouts, per-pane
   `{workspace, pty_fd, rows, cols, pid}` — followed by the v2
   **display-memory section** (`TWMG` magic): one VT replay snapshot per
   pane (`VtParser.dumpReplaySnapshot` — visible cells with colors/attrs,
   cursor, pen, scroll region, alt-screen flag, and the interaction modes:
   mouse tracking, bracketed paste, DECCKM, cursor visibility).
2. Clear `FD_CLOEXEC` on every PTY master so the fds survive `exec()`.
3. Re-resolve the on-disk binary path (`readlink /proc/self/exe`,
   stripping the kernel's `" (deleted)"` suffix) and
   `execve(<resolved path>, ["teruwm", "--restore"])`. Re-resolving — vs.
   exec'ing the bare `/proc/self/exe` symlink — is what lets a restart
   load a **freshly rebuilt** binary: once the file is replaced on disk
   (a `make` + `install`), the running process's `/proc/self/exe` points
   at the now-deleted old inode, so exec'ing it would re-run the *old*
   code. Falls back to the symlink if the path can't be resolved. This is
   the `xmonad --restart` workflow: rebuild, then `$mod+'` (or
   the `teruwm_restart` MCP tool) picks up the new binary with PTYs intact.

New binary's `restoreSession()` reads the file, reconstructs the
`TerminalPane`s via `Pane.attach(fd)`, then **feeds each pane's replay
snapshot through its fresh parser** — the screen comes back exactly as it
was, without waiting for the app to repaint. (Before v2, restored panes
rendered blank until the app next drew something; a same-size SIGWINCH
nudge didn't help Node/Ink TUIs like claude-code, which swallow it.)
Shells never notice — their stdin/stdout are unchanged. A pane with no
usable snapshot (old-writer blob, snapshot alloc failure) instead gets a
TIOCSWINSZ jiggle (cols−1, then back): two *real* size changes that force
even WINCH-immune apps to re-layout and repaint.

Intentionally NOT persisted through restart:
- Scrollback history (separate persistence project) and the inactive
  alt/main screen backup — leaving an alt-screen app after a restart
  falls back to an empty main screen, not a corrupt one
- Push widgets (daemons re-register on reconnect)
- Scene graph positions (recomputed by `arrangeworkspace`)
- Focus (resets to first terminal)

### Gap arithmetic

Every gap in the compositor is one value, `wm_config.gap` (default 4).
`arrangeworkspace` pre-insets the screen rect by `gap/2`, passes it to
the layout engine, then post-insets each returned rect by `gap/2` again.
Result:

```
edge gap    = pre-inset hg + post-inset hg = gap
between gap = post-inset hg + post-inset hg = gap
bar gap     = pre-inset hg + post-inset hg = gap
```

All identical. See `src/compositor/Server.zig:arrangeworkspace`.

### Mod+drag → floating

`Super+LeftClick` on a tiled pane: `Server.processCursorButton`
detects the modifier, calls `nodeAtPoint(cx, cy)` to find the pane
under the cursor, detaches it from the layout engine, marks
`nodes.floating[slot] = true`, keeps its tile rect (`autoFloatRect` in
`ServerCursor.zig`: float in place), then sets `cursor_mode = .move` and
stores the grab offset. Subsequent motion events translate the pane.
Release returns to `.normal`. `Super+RightClick` does the same with
`cursor_mode = .resize`, which resizes from the pane's top-left corner.

The E2E test synthesizes this via `teruwm_test_drag` — the same code
path a real mouse click takes.

### Bar widgets

`BarRenderer` + `BarWidget` are in libteru. The compositor's
`Server.push_widgets[32]` array holds external-daemon-pushed entries
referenced via `{widget:name}` tokens. `BarData.push_widgets` points
into it on every render. Class-based coloring (`warning`, `critical`,
`success`, etc.) resolves to palette indices via `classColor`.

Threshold-based color ramps for numeric widgets (`{cpu}`, `{mem}`,
`{battery}`, `{watts}`, `{cputemp}`, `{perf}`) use `rampColor(value,
warning, critical, inverted)`. Thresholds come from
`~/.config/teruwm/config [bar.thresholds]`.

### MCP server (42 tools)

`src/compositor/WmMcpServer.zig`. Socket
`$XDG_RUNTIME_DIR/teruwm-mcp-$PID.sock`. Protocol mirrors
`teru-mcp-*.sock`. See [MCP-API.md](MCP-API.md#teruwm-compositor-mcp--42-tools).
Count verified from source: 42 distinct `"teruwm_*"` tool names.

### E2E test surface

Two MCP tools exist solely to let test scripts script the compositor
without synthesizing keyboard/mouse events at the wayland-protocol
level:

- `teruwm_test_drag` → `Server.processCursorButton(super=true)`
- `teruwm_test_key` → `Server.executeAction(action)`

Both dispatch into the same code paths a real input event takes.

## Data flow — unified view

```
Input          : X/Wayland/AppKit/Win32/libinput → main/Server → Keybinds → PTY write
Output         : PTY read → VtParser → Grid → SoftwareRenderer → framebuffer → display
Agents         : OSC 9999 → VtParser → ProcessGraph
                 Hook events → HookListener → ProcessGraph
                 Claude Code `spawn`/`status` → PaneBackend → Multiplexer
MCP (terminal) : Client → McpServer → Multiplexer/ProcessGraph/Pane
MCP (compos.)  : Client → WmMcpServer → Server (windows, workspaces, bars, widgets)
Push widgets   : External daemon → WmMcpServer.teruwm_set_widget → Server.push_widgets
                                                                   → Bar renders on next vsync
```

## Invariants the code enforces

Mechanically, via tests and assertions:

- **Grid**: cursor always `0 ≤ row < rows`, `0 ≤ col < cols`. Every mutator clamps before returning.
- **Render hot path**: zero allocations. `renderDirty` only touches `dirty_row_min..=max` + the cursor rows.
- **VtParser**: pure computation. No I/O, no allocation. CSI params capped at 16; OSC bounded at 256 — overflow silently truncates, never panics.
- **MCP protocol**: max request 64 KiB, max response 64 KiB, one request per connection (`Connection: close`). No session, no auth beyond socket fs perms.
- **Widget storage**: fixed-size arrays (`PushWidget.max_widgets = 32`, 128-byte text). No heap.
- **Color**: every pixel comes from `ColorScheme` or an ANSI palette entry. Theme swaps take effect on next render.
- **I/O threading**: any function that does file/network/timer I/O takes `io: std.Io`. Threaded top-down from `main(init)`.
- **wlroots surface lifetime** *(since v0.4.24)*: any `wlr_surface*` passed to `wlr_seat_pointer_notify_enter`, `wlr_seat_keyboard_notify_enter`, or `wlr_cursor_set_surface` must pass `miozu_surface_is_live` first — checks `resource != NULL && mapped`. Scene nodes can out-live their surface briefly during unmap → destroy; without the guard, `wl_resource_get_client` aborts the compositor.
- **Seat-focused cursor** *(since v0.4.25)*: `request_set_cursor` is ignored unless the event's `seat_client` matches the seat's current pointer focus. Prevents defocused clients from poking cursor state (the trigger for coredumps after a modifier like `Shift+Alt`) and closes a minor hostile-client attack surface.
- **Grab clearing on close**: every path that frees a pane or view (`closeNode`, `closeFocused`, `handleTerminalExit`, `XdgView.handleUnmap/handleDestroy`) nulls `focused_terminal`, `focused_view`, and `grab_node_id` *before* the free. Otherwise cursor-grab state chases a freed heap object.

## Binary size, at a glance

Run `make size` for current numbers, or see [BENCHMARKS.md](BENCHMARKS.md).

Measured 2026-10-31 on Zig 0.17.0-dev.2122, `-Dcompositor=true`, x86_64 Linux:

| Build | teru | teruwm | teruwmctl |
|---|---:|---:|---:|
| ReleaseFast (`-Doptimize=ReleaseFast`) | 1.9 MB | 1.6 MB | 0.4 MB |
| Debug (`zig build`) | 33.8 MB | 58.3 MB | 12.7 MB |

The release binaries are stripped by `build.zig`. The debug figures include
full DWARF and are not representative of runtime memory.

## Dependencies

**Runtime** (system libs, dynamically linked — verified with `readelf -d` on the ReleaseFast binaries):
- `teru`: `libxkbcommon`, `libxcb`, `libxcb-shm`, `libwayland-client`, `libc`.
- `teruwm`: `libwlroots-0.18`, `libwayland-server`, `libxkbcommon`, `libpixman-1`, `libinput`, `libc`. It does not link `libxcb` directly; XWayland runs as a separate process.
- `teruwmctl`: `libc` only.
- macOS: AppKit, CoreGraphics, Carbon (frameworks).
- Windows: user32, gdi32, kernel32, shell32, imm32.

Full map of every dependency, its version pin, and why it is there:
[DEPENDENCIES.md](DEPENDENCIES.md).

**Runtime** (exec'd as subprocess):
- `xclip` / `wl-clipboard` on Linux; `pbcopy`/`pbpaste` on macOS; Win32 API on Windows.
- `xdg-open` / `open` / `ShellExecuteW` for URL handling.

**Vendored** (compiled into the binaries; see DEPENDENCIES.md for origins):
- `stb_truetype.h` / `stb_truetype.c` — font rasterization (199 KB single-header, public domain).
- `xdg-shell-protocol.c` / `.h` — Wayland xdg-shell protocol (generated, 6 KB + 82 KB header).
- `miozu-wlr-glue.c` — teruwm's C accessors for wlroots struct fields (69 KB).
- `tearing-control-v1`, `pointer-constraints-unstable-v1`, `cursor-shape-v1`, `wlr-output-power-management-unstable-v1` protocol headers — generated client headers for protocol extensions teruwm speaks.
- `vendor/klava/` — keystroke-display engine, copied from its upstream repo (see `vendor/klava/VENDORED.md`).

**No** FreeType. **No** fontconfig. **No** OpenGL. **No** EGL. **No** GTK.

Build flags to drop deps:
- `-Dx11=false` — Wayland-only teru (no libxcb).
- `-Dwayland=false` — X11-only teru (no libwayland).
- teruwm is Linux + wlroots only.
