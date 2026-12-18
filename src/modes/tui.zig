//! TUI mode — a multiplexer UI rendered as ANSI to a remote or
//! local terminal. Connects to a running teru daemon over a Unix
//! socket; works over SSH; the daemon's session persists after the
//! TUI detaches.
//!
//! Entry: `run(allocator, io, sock)`. Takes ownership of `sock` and
//! closes it on exit.
//!
//! SIGWINCH plumbing: the signal fires on a self-pipe; the main
//! poll loop drains it and resends a resize message to the daemon.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const compat = @import("../compat.zig");
const common = @import("common.zig");
const Multiplexer = @import("../core/Multiplexer.zig");
const TuiScreen = @import("../render/TuiScreen.zig");
const TuiRenderer = @import("../render/TuiRenderer.zig");
const TuiInput = @import("../input/TuiInput.zig");
const Config = @import("../config/Config.zig");
const LeaderDefs = @import("../config/LeaderDefs.zig");
const Compositor = @import("../render/Compositor.zig");
const daemon_proto = @import("../server/protocol.zig");
const mouse_report = @import("../input/mouse_report.zig");

// SIGWINCH self-pipe — set by run() before installing the handler.
var g_sigwinch_pipe: posix.fd_t = -1;

/// Snapshot the input state the renderer needs. One helper so the initial
/// render and the loop's renders can never drift apart — they did once, and a
/// newly-added opt silently applied to only one of them.
fn renderOpts(ti: *const TuiInput) TuiRenderer.RenderOpts {
    return .{
        .nested = ti.isNested(),
        .nested_bar = ti.isNestedBar(),
        .prefix_active = ti.isPrefixActive(),
        .leader = &ti.leader,
        .rename_active = ti.rename.active,
        .rename_ws = ti.rename.ws,
        .rename_text = ti.rename.text(),
    };
}

fn sigwinchHandler(_: posix.SIG) callconv(.c) void {
    if (g_sigwinch_pipe != -1) {
        _ = std.c.write(g_sigwinch_pipe, "W", 1);
    }
}

/// TUI multiplexer mode: full pane/workspace/layout rendered as ANSI
/// to a terminal. Connects to a daemon over Unix socket. POSIX-only.
pub fn run(allocator: std.mem.Allocator, io: std.Io, sock: posix.fd_t) !void {
    // TUI daemon mode talks to a daemon over a Unix socket and
    // toggles termios for raw keystroke input. Windows never reaches
    // this path (Daemon.connectToSession only exists on POSIX), but
    // the function must still type-check because posix.fd_t is
    // *anyopaque on Windows and stdin fd `0` is comptime_int.
    if (builtin.os.tag == .windows) return error.Unsupported;

    defer _ = posix.system.close(sock);

    common.out("[teru] TUI mode \xe2\x80\x94 attached to session\r\n");

    // Enter raw terminal mode
    var orig_termios: posix.termios = undefined;
    const stdin_fd: posix.fd_t = if (builtin.os.tag == .windows) undefined else 0;
    _ = std.c.tcgetattr(stdin_fd, &orig_termios);
    var raw = orig_termios;
    raw.iflag.ICRNL = false;
    raw.iflag.IXON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ICANON = false;
    raw.lflag.ISIG = false;
    raw.lflag.IEXTEN = false;
    _ = std.c.tcsetattr(0, .FLUSH, &raw);
    defer _ = std.c.tcsetattr(0, .FLUSH, &orig_termios);

    // Terminal size
    var ws: posix.winsize = undefined;
    const ws_rc = std.c.ioctl(1, posix.T.IOCGWINSZ, &ws);
    // Fall back to 24x80 if the ioctl fails OR reports a 0 dimension (some
    // terminals report 0x0 transiently on first connect). A 0 size would
    // otherwise propagate a resize-to-0 to the daemon and a 0-width render here.
    const term_rows: u16 = if (ws_rc == 0 and ws.row > 0) ws.row else 24;
    const term_cols: u16 = if (ws_rc == 0 and ws.col > 0) ws.col else 80;

    // Non-blocking socket + stdin
    const sock_flags = std.c.fcntl(sock, posix.F.GETFL);
    if (sock_flags >= 0) _ = std.c.fcntl(sock, posix.F.SETFL, sock_flags | compat.O_NONBLOCK);
    const stdin_flags = std.c.fcntl(0, posix.F.GETFL);
    if (stdin_flags >= 0) _ = std.c.fcntl(0, posix.F.SETFL, stdin_flags | compat.O_NONBLOCK);
    defer _ = std.c.fcntl(0, posix.F.SETFL, stdin_flags);

    // Multiplexer for remote panes
    var mux = Multiplexer.init(allocator);
    defer mux.deinit();

    // Send resize to daemon (subtract 1 for status bar)
    const content_rows = if (term_rows > 1) term_rows - 1 else term_rows;
    const resize_payload = daemon_proto.encodeResize(content_rows, term_cols);
    _ = daemon_proto.sendMessage(sock, .resize, &resize_payload);

    // Wait for state_sync from daemon
    {
        var sync_attempts: u32 = 0;
        while (sync_attempts < 100) : (sync_attempts += 1) {
            var hdr: daemon_proto.Header = undefined;
            var recv_buf: [daemon_proto.max_payload]u8 = undefined;
            var poll_fds = [1]posix.pollfd{
                .{ .fd = sock, .events = 0x001, .revents = 0 },
            };
            _ = posix.poll(&poll_fds, 10) catch continue;
            if (poll_fds[0].revents & 0x001 != 0) {
                while (daemon_proto.recvMessage(sock, &hdr, &recv_buf)) |payload| {
                    switch (hdr.tag) {
                        .state_sync => {
                            common.parseDaemonStateSync(sock, &mux, payload);
                            sync_attempts = 100;
                        },
                        .workspace_names => common.parseWorkspaceNames(&mux, payload),
                        .output => {
                            if (daemon_proto.decodePanePayload(payload)) |pp| {
                                if (mux.getPaneById(pp.pane_id)) |pane| {
                                    if (pp.data.len > 0) {
                                        pane.vt.feed(pp.data);
                                        pane.grid.dirty = true;
                                    }
                                }
                            }
                        },
                        else => {},
                    }
                }
            }
        }
    }

    // Resize + clear all panes to match content area
    {
        const cr = if (term_rows > 1) term_rows - 1 else term_rows;
        for (mux.panes.items) |*pane| {
            var rbuf: [12]u8 = undefined;
            std.mem.writeInt(u64, rbuf[0..8], pane.id, .little);
            const rd = daemon_proto.encodeResize(cr, term_cols);
            @memcpy(rbuf[8..12], &rd);
            _ = daemon_proto.sendMessage(sock, .resize, &rbuf);
            // resize() is non-destructive (it blanks only newly-uncovered cells
            // and clamps the cursor), so the content just replayed by the
            // attach-time grid-sync SURVIVES. Do NOT clearScreen(2)/reset the
            // cursor here — that erased exactly what was replayed, leaving every
            // pane blank until new output arrived (idle/non-active panes stayed
            // empty forever). That was the "reattach shows nothing" bug.
            pane.grid.resize(allocator, cr, term_cols) catch |e| std.log.warn("pane grid resize failed: {s}", .{@errorName(e)});
        }
    }

    // TUI screen + renderer
    var screen = TuiScreen.init(allocator, term_rows, term_cols) catch {
        common.out("[teru] Failed to init TUI screen\r\n");
        return;
    };
    defer screen.deinit(allocator);

    var renderer = TuiRenderer.init(&screen, allocator, sock);
    var tui_input = TuiInput.initAutoDetect();

    // Load teru.conf so the nested multiplexer is configurable (previously the
    // TUI client ignored config entirely — gap/bar were hardcoded). Failure to
    // load is non-fatal: keep the built-in defaults. Kept alive for the whole
    // session: the leader tree's entry labels point into config.leader's fixed
    // buffers, so config must outlive the leader.
    var config_opt: ?Config = if (Config.load(allocator, io)) |c| c else |_| null;
    defer if (config_opt) |*c| c.deinit();
    var leader_tree: LeaderDefs.Tree = .{};
    if (config_opt) |*config| {
        renderer.pane_gap = config.tui_pane_gap;
        renderer.pane_border = config.tui_pane_border;
        // nested_bar: config OR the TERU_NESTED_BAR env (env still works).
        if (config.tui_nested_bar) tui_input.nested_bar = true;
        // Config-driven leader tree ([leader] sections) — overrides MuxLeader's
        // default; null (unconfigured / empty root) keeps the default.
        if (leader_tree.build(&config.leader)) |root| tui_input.leader.root = root;
    }

    // Enter alt screen, hide cursor, enable SGR mouse
    // ?1002h (not 1000): button-event tracking reports drag-motion while a
    // button is held, which the mouse selection needs. teruwm forwards motion
    // only in 1002/1003. ?1006h = SGR coordinates (no 223-column cap).
    const enter_tui = "\x1b[?1049h\x1b[?25l\x1b[2J\x1b[H\x1b[?1002h\x1b[?1006h";
    _ = std.c.write(1, enter_tui.ptr, enter_tui.len);
    const leave_tui = "\x1b[?1002l\x1b[?1000l\x1b[?1006l\x1b[?25h\x1b[?1049l";
    defer _ = std.c.write(1, leave_tui.ptr, leave_tui.len);

    // Nested: announce to the outer teru that it should forward Alt+key to this
    // pane (OSC 9998;1), so the remote multiplexer is driven with the same Alt
    // shortcuts as the local one. Released on detach (;0). No-op in a non-teru
    // terminal (the OSC is just ignored).
    if (tui_input.isNested()) {
        const claim = "\x1b]9998;1\x07";
        _ = std.c.write(1, claim.ptr, claim.len);
    }
    defer if (tui_input.isNested()) {
        const release = "\x1b]9998;0\x07";
        _ = std.c.write(1, release.ptr, release.len);
    };

    // SIGWINCH wiring
    var sigwinch_fds: [2]posix.fd_t = .{ -1, -1 };
    {
        var pipe_fds: [2]c_int = undefined;
        if (std.c.pipe(&pipe_fds) == 0) {
            sigwinch_fds[0] = pipe_fds[0];
            sigwinch_fds[1] = pipe_fds[1];
            const pf = std.c.fcntl(sigwinch_fds[1], posix.F.GETFL);
            if (pf >= 0) _ = std.c.fcntl(sigwinch_fds[1], posix.F.SETFL, pf | compat.O_NONBLOCK);
            g_sigwinch_pipe = sigwinch_fds[1];
            const sa = posix.Sigaction{
                .handler = .{ .handler = sigwinchHandler },
                .mask = posix.sigemptyset(),
                .flags = posix.SA.RESTART, // arch-portable (differs on sparc/alpha)
            };
            posix.sigaction(posix.SIG.WINCH, &sa, null);
        }
    }
    defer {
        if (sigwinch_fds[0] != -1) _ = posix.system.close(sigwinch_fds[0]);
        if (sigwinch_fds[1] != -1) _ = posix.system.close(sigwinch_fds[1]);
    }

    // Initial render
    renderer.renderWithOpts(&mux, 1, renderOpts(&tui_input));

    // Main poll loop
    var in_buf: [4096]u8 = undefined;
    // Mouse text selection over the remote panes. One selection at a time; it
    // lives here (not per-pane) because a drag belongs to whichever pane it
    // started in. `dragging` gates motion + release handling.
    const Selection = @import("../core/Selection.zig");
    var selection: Selection = .{};
    var sel_pane_id: u64 = 0;
    var dragging: bool = false;
    const POLLIN: i16 = 0x001;
    const POLLHUP: i16 = 0x010;
    const POLLERR: i16 = 0x008;

    while (true) {
        var fds = [3]posix.pollfd{
            .{ .fd = 0, .events = POLLIN, .revents = 0 },
            .{ .fd = sock, .events = POLLIN, .revents = 0 },
            .{ .fd = sigwinch_fds[0], .events = POLLIN, .revents = 0 },
        };
        const nfds: usize = if (sigwinch_fds[0] != -1) 3 else 2;
        // Deadline-driven: only the in-progress escape sequence (50 ms)
        // and prefix timeout window need a timer wake. Otherwise block
        // forever — formerly fixed at 50 ms which was 20 Hz idle wakeups.
        const timeout_ms = tui_input.nextTimeoutMs();
        const poll_result = posix.poll(fds[0..nfds], timeout_ms) catch continue;

        var needs_render = false;

        if (poll_result == 0) {
            tui_input.checkTimeout(sock);
            continue;
        }

        // stdin → TuiInput
        if (fds[0].revents & POLLIN != 0) {
            const n = posix.read(0, &in_buf) catch break;
            if (n == 0) break;
            // Fresh mouse queue per read: feed() appends events, and last_mouse
            // reflects only this read (the keyboard-vs-mouse check below reads it).
            tui_input.mouse_count = 0;
            tui_input.last_mouse = null;
            if (tui_input.feed(in_buf[0..n], sock)) {
                common.out("[teru] Detached\r\n");
                return;
            }
            // Typing jumps back to the live bottom — a mouse event (wheel/drag)
            // leaves last_mouse set and is handled below; anything else is a
            // keystroke, and a shell you're typing into should show your input.
            if (tui_input.last_mouse == null) {
                if (mux.getActivePane()) |pane| {
                    if (pane.scroll_offset != 0) {
                        pane.scroll_offset = 0;
                        needs_render = true;
                    }
                }
            }
            // Leader/which-key state changed (opened, descended, dismissed) →
            // repaint locally even without daemon output. screen.clear() each
            // frame erases the band cleanly on dismiss.
            if (tui_input.consumeRenderDirty()) needs_render = true;
            // Keyboard copy: prefix+y, the leader's copy entry, or teruwm's
            // forwarded Ctrl+Shift+C. Same OSC 52 path a mouse-release copy
            // takes — it is the only clipboard route that crosses the SSH hop,
            // since the daemon's own clipboard lives on the far side of it.
            if (tui_input.consumeCopyRequest()) {
                const has_sel = selection.active and
                    (selection.start_row != selection.end_row or selection.start_col != selection.end_col);
                if (has_sel) {
                    if (mux.getPaneById(sel_pane_id)) |pane| copySelectionOsc52(&selection, pane);
                }
            }
            // Keyboard rename (prefix+R): the parser can't know which
            // workspace is active, so it raises a request and we answer it.
            if (tui_input.consumeRenameRequest()) {
                const aw = mux.active_workspace;
                tui_input.beginRename(aw, mux.layout_engine.workspaces[aw].label());
                needs_render = true;
            }
            // Mouse events from TuiInput
            // Drain the whole mouse queue in order — a batched read can carry a
            // full press → drag → release gesture, and each event must run.
            for (tui_input.mouse_events[0..tui_input.mouse_count]) |mouse| {
                // Release ends a drag and copies the selection, wherever the
                // cursor happens to be (it may have left the pane), so handle it
                // before the hit-test.
                if (mouse.release) {
                    if (dragging) {
                        dragging = false;
                        selection.finish();
                        const has_range = selection.active and
                            (selection.start_row != selection.end_row or selection.start_col != selection.end_col);
                        if (has_range) {
                            if (mux.getPaneById(sel_pane_id)) |pane| {
                                copySelectionOsc52(&selection, pane);
                            }
                        }
                        needs_render = true;
                    }
                } else if (renderer.statusBarRow(renderOpts(&tui_input)) == mouse.row) {
                    // Status bar. Handled ahead of the pane hit-test because the
                    // bar row sits OUTSIDE every pane rect: without this a click
                    // here matched nothing and silently did nothing. Hit zones
                    // come from the renderer's last frame, so a click always
                    // targets the label the user is actually looking at rather
                    // than a width this loop recomputed and got wrong.
                    if (mouse.button == 0) {
                        var claimed = false;
                        for (renderer.ws_hit, 0..) |zone, wi| {
                            if (!zone.contains(mouse.col)) continue;
                            const payload = [2]u8{ @intFromEnum(daemon_proto.Command.switch_workspace), @intCast(wi) };
                            _ = daemon_proto.sendMessage(sock, .command, &payload);
                            claimed = true;
                            break;
                        }
                        // The layout name is the other thing on the bar worth a
                        // click: it already names what cycling changes.
                        if (!claimed and renderer.layout_hit.contains(mouse.col)) {
                            const cmd = [1]u8{@intFromEnum(daemon_proto.Command.cycle_layout)};
                            _ = daemon_proto.sendMessage(sock, .command, &cmd);
                        }
                        needs_render = true;
                    } else if (mouse.button == 2) {
                        // Right-click a workspace: rename it in place.
                        for (renderer.ws_hit, 0..) |zone, wi| {
                            if (!zone.contains(mouse.col)) continue;
                            tui_input.beginRename(@intCast(wi), mux.layout_engine.workspaces[wi].label());
                            needs_render = true;
                            break;
                        }
                    }
                } else {
                    // Resolve which pane is under the cursor and the cell within
                    // its content area. Geometry MUST mirror TuiRenderer exactly —
                    // same gap, frame inset, and bar row — or clicks near pane
                    // edges / in the gaps land in the wrong coordinate space.
                    const active_ws = &mux.layout_engine.workspaces[mux.active_workspace];
                    const pane_ids = active_ws.node_ids.items;
                    const LE_Rect = @import("../tiling/LayoutEngine.zig").Rect;
                    const multi_pane = pane_ids.len > 1;
                    const g: u16 = if (multi_pane) renderer.pane_gap else 0;
                    const show_bar = !tui_input.isNested() or tui_input.isNestedBar();
                    const content_h = if (show_bar)
                        (if (screen.height > 1) screen.height - 1 else screen.height)
                    else
                        screen.height;
                    const sr = LE_Rect{ .x = g, .y = g, .width = screen.width -| (2 *| g), .height = content_h -| (2 *| g) };
                    const rects = mux.layout_engine.calculate(mux.active_workspace, sr) catch null;
                    if (rects) |rs| {
                        defer allocator.free(rs);
                        for (rs, 0..) |raw_rect, idx| {
                            const rect = Compositor.insetRect(raw_rect, g);
                            if (idx >= pane_ids.len) break;
                            if (!(mouse.col >= rect.x and mouse.col < rect.x + rect.width and
                                mouse.row >= rect.y and mouse.row < rect.y + rect.height)) continue;
                            const pid = pane_ids[idx];
                            const frame = TuiRenderer.paneFrame(renderer.pane_border, multi_pane, rs[idx], sr);
                            const inset = TuiRenderer.insetByFrame(rect, frame);
                            // Cursor cell within the pane's content area, clamped.
                            const lcol: u16 = @min(mouse.col -| inset.x, inset.width -| 1);
                            const lrow: u16 = @min(mouse.row -| inset.y, inset.height -| 1);
                            const pane = mux.getPaneById(pid);
                            const so: u32 = if (pane) |p| p.scroll_offset else 0;
                            const sbl: u32 = if (pane) |p| (if (p.grid.scrollback) |sb| @intCast(sb.lineCount()) else 0) else 0;

                            if (mouse.button == 64 or mouse.button == 65) {
                                // Wheel. If the pane's app owns the wheel (mouse
                                // tracking, or alt screen + alternate-scroll) hand it
                                // over — Claude Code's fullscreen TUI scrolls its own
                                // transcript on the alt screen, and scrolling OUR
                                // scrollback there showed pre-launch shell history
                                // glued above the live viewport. Same routing as
                                // teruwm (mouse_report.classifyWheel). Otherwise scroll
                                // this pane's own scrollback: 64 = up = toward older
                                // history; cell_height is 1, so delta is lines.
                                if (pane) |p| {
                                    const wheel_lines = 3; // per notch: scrollback step and arrow repeat
                                    const up = mouse.button == 64;
                                    const d = mouse_report.classifyWheel(
                                        p.vt.mouse_tracking != .none,
                                        p.vt.alt_screen,
                                        p.vt.alt_scroll,
                                        if (up) -1 else 1,
                                        120, // the outer terminal reports whole notches
                                        &p.wheel_report_accum,
                                    );
                                    switch (d.action) {
                                        .scrollback => {
                                            const step: i32 = if (up) wheel_lines else -wheel_lines;
                                            if (p.scrollBy(step, 1, sbl)) needs_render = true;
                                        },
                                        .swallow => {},
                                        .report => {
                                            var rb: [32]u8 = undefined;
                                            const btn: u8 = if (up) mouse_report.BTN_WHEEL_UP else mouse_report.BTN_WHEEL_DOWN;
                                            if (mouse_report.encodePress(p.vt.mouse_sgr, btn, lcol, lrow, &rb)) |seq|
                                                sendPaneInput(sock, pid, seq);
                                        },
                                        .arrows => {
                                            const seq: []const u8 = if (p.vt.app_cursor_keys)
                                                (if (up) "\x1bOA" else "\x1bOB")
                                            else
                                                (if (up) "\x1b[A" else "\x1b[B");
                                            // One message, so the repeats can't interleave with typing.
                                            var rep: [wheel_lines * 3]u8 = undefined;
                                            for (0..wheel_lines) |k| @memcpy(rep[k * seq.len ..][0..seq.len], seq);
                                            sendPaneInput(sock, pid, rep[0 .. wheel_lines * seq.len]);
                                        },
                                    }
                                    // Leaving a stale history offset on an app-owned
                                    // pane would keep the old text composited on top.
                                    if (d.action != .scrollback and p.scroll_offset != 0) {
                                        p.scroll_offset = 0;
                                        needs_render = true;
                                    }
                                }
                            } else if (mouse.button == 0) {
                                // Left press → focus + start a selection anchored
                                // at this cell. A bare click leaves start==end, so
                                // it just clears the previous selection.
                                var cmd_buf: [9]u8 = undefined;
                                cmd_buf[0] = @intFromEnum(daemon_proto.Command.focus_pane);
                                std.mem.writeInt(u64, cmd_buf[1..9], pid, .little);
                                _ = daemon_proto.sendMessage(sock, .command, &cmd_buf);
                                selection.begin(lrow, lcol, so, sbl);
                                sel_pane_id = pid;
                                dragging = true;
                                needs_render = true;
                            } else if (mouse.button == 32 and dragging and pid == sel_pane_id) {
                                // Left-drag motion → extend the selection. Near the
                                // top/bottom edge, autoscroll so a drag can run past
                                // the viewport, exactly like a desktop terminal.
                                if (pane) |p| {
                                    if (lrow == 0 and p.scroll_offset < sbl) {
                                        _ = p.scrollBy(2, 1, sbl);
                                    } else if (lrow + 1 >= inset.height and p.scroll_offset > 0) {
                                        _ = p.scrollBy(-2, 1, sbl);
                                    }
                                    const so2: u32 = p.scroll_offset;
                                    selection.update(lrow, lcol, so2, sbl);
                                }
                                needs_render = true;
                            }
                            break;
                        }
                    }
                }
            }

            // Hand the live selection to the renderer for highlight painting.
            renderer.selection = if (selection.active) &selection else null;
            renderer.selection_pane_id = sel_pane_id;
        }

        // daemon → render
        if (fds[1].revents & POLLIN != 0) {
            var hdr: daemon_proto.Header = undefined;
            var recv_buf: [daemon_proto.max_payload]u8 = undefined;
            while (daemon_proto.recvMessage(sock, &hdr, &recv_buf)) |payload| {
                switch (hdr.tag) {
                    .output => {
                        if (daemon_proto.decodePanePayload(payload)) |pp| {
                            if (mux.getPaneById(pp.pane_id)) |pane| {
                                if (pp.data.len > 0) {
                                    // Pin the scroll position across new output: if
                                    // scrolled into history, grow scroll_offset by the
                                    // number of lines that just scrolled off, so the
                                    // same content stays put instead of the view
                                    // snapping to the live bottom while claude streams.
                                    const before: u32 = if (pane.scroll_offset > 0)
                                        (if (pane.grid.scrollback) |sb| @intCast(sb.lineCount()) else 0)
                                    else
                                        0;
                                    pane.vt.feed(pp.data);
                                    if (pane.scroll_offset > 0) {
                                        const after: u32 = if (pane.grid.scrollback) |sb| @intCast(sb.lineCount()) else 0;
                                        if (after > before) pane.scroll_offset = @min(pane.scroll_offset + (after - before), after);
                                    }
                                    pane.grid.dirty = true;
                                    needs_render = true;
                                }
                            }
                        }
                    },
                    .workspace_names => {
                        common.parseWorkspaceNames(&mux, payload);
                        needs_render = true;
                    },
                    .state_sync => {
                        // parseDaemonStateSync now resolves active_node→active_index
                        // itself (after node_ids is populated), so every sync caller
                        // — here, the initial attach, and pollDaemonOutput — seeds
                        // the highlight from the daemon's authoritative focus.
                        common.parseDaemonStateSync(sock, &mux, payload);
                        needs_render = true;
                    },
                    .pane_event => {
                        if (payload.len >= 9) {
                            const pane_id = std.mem.readInt(u64, payload[0..8], .little);
                            const event = payload[8];
                            if (event == 1) {
                                mux.closePane(pane_id);
                                needs_render = true;
                            }
                        }
                    },
                    else => {},
                }
            }
        }

        // SIGWINCH → resize
        if (nfds >= 3 and fds[2].revents & POLLIN != 0) {
            var sig_drain: [16]u8 = undefined;
            _ = posix.read(sigwinch_fds[0], &sig_drain) catch {};
            var new_ws: posix.winsize = undefined;
            if (std.c.ioctl(1, posix.T.IOCGWINSZ, &new_ws) == 0 and new_ws.row > 0 and new_ws.col > 0) {
                const new_rows: u16 = new_ws.row;
                const new_cols: u16 = new_ws.col;
                if (new_rows != screen.height or new_cols != screen.width) {
                    screen.resize(allocator, new_rows, new_cols) catch {};
                    renderer.invalidate();
                    const new_resize = daemon_proto.encodeResize(new_rows, new_cols);
                    _ = daemon_proto.sendMessage(sock, .resize, &new_resize);
                    needs_render = true;
                }
            }
        }

        // Daemon disconnected
        if (fds[1].revents & (POLLHUP | POLLERR) != 0) {
            common.out("[teru] Session ended\r\n");
            return;
        }

        if (needs_render) {
            renderer.renderWithOpts(&mux, 1, renderOpts(&tui_input));
        }
    }
}

/// Write `data` to one specific pane's PTY on the daemon (`.input` is
/// pane_id-tagged, unlike `.active_input`) — the wheel targets the pane under
/// the cursor, which need not be the focused one.
fn sendPaneInput(sock: posix.fd_t, pane_id: u64, data: []const u8) void {
    var buf: [64]u8 = undefined;
    const payload = daemon_proto.encodePanePayload(pane_id, data, &buf) orelse return;
    _ = daemon_proto.sendMessage(sock, .input, payload);
}

/// Copy the selection to the SYSTEM clipboard via OSC 52. The bytes travel to
/// whatever terminal hosts this session (teruwm, or any OSC-52-aware emulator),
/// which writes them to the real clipboard — the only clipboard path that
/// crosses the SSH boundary, since the daemon's own clipboard lives on the
/// server. Silently no-ops on an empty selection or an over-long copy.
fn copySelectionOsc52(selection: *const @import("../core/Selection.zig"), pane: anytype) void {
    const VtParser = @import("../core/VtParser.zig");
    // One byte past the receiver's limit, so an over-long selection is
    // DETECTED rather than quietly clipped: getText returns exactly buf.len
    // when it ran out of room, and half a selection on the clipboard is worse
    // than none — the user pastes truncated text with nothing to warn them.
    var text_buf: [VtParser.MAX_OSC52_TEXT + 1]u8 = undefined;
    const n = selection.getText(&pane.grid, pane.grid.scrollback, &text_buf);
    if (n == 0 or n > VtParser.MAX_OSC52_TEXT) return;

    const Enc = std.base64.standard.Encoder;
    const enc_len = Enc.calcSize(n);
    var b64: [((VtParser.MAX_OSC52_TEXT + 2) / 3) * 4]u8 = undefined;
    const encoded = Enc.encode(b64[0..enc_len], text_buf[0..n]);

    // ESC ] 52 ; c ; <base64> ESC \
    _ = std.c.write(1, "\x1b]52;c;", 7);
    _ = std.c.write(1, encoded.ptr, encoded.len);
    _ = std.c.write(1, "\x1b\\", 2);
}
