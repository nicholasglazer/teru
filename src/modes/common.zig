//! Shared state + helpers for teru's top-level modes.
//!
//! Constants, CLI-parse globals, stdout helpers (`out`, `outFmt`),
//! daemon auto-start, template resolution, hook-event processing,
//! and the RestoreInfo struct used by --attach / restore flows.
//! Anything that was previously a free helper in main.zig but is
//! referenced from more than one mode module lives here.
//!
//! Mode modules (daemon.zig, tui.zig, windowed.zig, raw.zig) import
//! this as `common` and reach the shared state through `common.xxx`.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const compat = @import("../compat.zig");
const Multiplexer = @import("../core/Multiplexer.zig");
const ProcessGraph = @import("../graph/ProcessGraph.zig");
const Session = @import("../persist/Session.zig");
const SessionDef = @import("../config/SessionDef.zig");
const Config = @import("../config/Config.zig");
const Hooks = @import("../config/Hooks.zig");
const HookHandler = @import("../agent/HookHandler.zig");
const HookListener = @import("../agent/HookListener.zig");
const daemon_proto = @import("../server/protocol.zig");
const build_options = @import("build_options");

pub const version = build_options.version;

// ── Tunables ──────────────────────────────────────────────────

pub const DEFAULT_ROWS: u16 = 24;
pub const DEFAULT_COLS: u16 = 80;

pub const DOUBLE_CLICK_NS: i128 = 300_000_000; // 300 ms
pub const CURSOR_BLINK_NS: i128 = 530_000_000; // 530 ms on/off
pub const PERSIST_DEBOUNCE_NS: i128 = 100_000_000; // 100 ms

pub const DAEMON_RETRY_ATTEMPTS: u32 = 20;
pub const DAEMON_RETRY_DELAY_MS: u32 = 100;

/// Detached-session blob path — written by the Ctrl-B d "detach"
/// keybind, read by `--attach`. Lives under $XDG_RUNTIME_DIR (mode
/// 0700, cleaned on logout) instead of /tmp. The fallback to /tmp is
/// for systems without a runtime dir; it isn't safer there but the
/// alternative is "feature breaks for those users".
pub fn sessionPath(buf: *[256:0]u8) ?[:0]const u8 {
    return compat.runtimeFilePath(buf[0..], "teru-session.bin");
}

pub const setenv = if (builtin.os.tag == .windows) struct {
    fn f(_: [*:0]const u8, _: [*:0]const u8, _: c_int) c_int {
        return 0;
    }
}.f else struct {
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
}.setenv;

// ── CLI-parse shared state ────────────────────────────────────
//
// main.zig's arg loop writes these from argv; runWindowedModeImpl
// reads them when setting up the config / spawn_config. Pass-by-
// parameter would require threading through 4 modes — the pub-var
// approach mirrors the original single-file design at the cost of
// one module-level mutable.

pub var cli_no_bar: bool = false;
pub var cli_exec_argv_buf: [64]?[*:0]const u8 = @splat(null);
pub var cli_exec_argv: ?[*:null]const ?[*:0]const u8 = null;
/// -f or -e: a one-off window that must not overwrite the saved layout.
pub var cli_one_off: bool = false;

// ── Plain `teru` startup ──────────────────────────────────────

/// How plain `teru` (no -n, --daemon, --attach or --raw, with a display)
/// starts. `persist_session` attaches to the "default" daemon and
/// `restore_layout` reopens the saved layout. A one-off launch (-f/--fresh,
/// or -e CMD, which asks for one pane running CMD) skips both.
pub const Startup = enum { fresh, persistent, restore };

pub fn plainStartup(one_off: bool, persist_session: bool, restore_layout: bool) Startup {
    if (one_off) return .fresh;
    if (persist_session) return .persistent;
    if (restore_layout) return .restore;
    return .fresh;
}

test "plainStartup: -f overrides both persistence options" {
    try std.testing.expectEqual(Startup.fresh, plainStartup(false, false, false));
    try std.testing.expectEqual(Startup.restore, plainStartup(false, false, true));
    try std.testing.expectEqual(Startup.persistent, plainStartup(false, true, false));
    // persist_session wins; runPersistent falls back to the layout itself.
    try std.testing.expectEqual(Startup.persistent, plainStartup(false, true, true));
    try std.testing.expectEqual(Startup.fresh, plainStartup(true, false, true));
    try std.testing.expectEqual(Startup.fresh, plainStartup(true, true, false));
    try std.testing.expectEqual(Startup.fresh, plainStartup(true, true, true));
}

/// Whether a window writes sessions/default.bin. Only a plain local window
/// does: a window attached to a daemon leaves saving to the daemon (which
/// writes its own NAME.bin), and a one-off launch (-f, -e) must not replace
/// the layout the next plain launch restores.
pub fn layoutSaveEnabled(restore_layout: bool, persist_session: bool, attached: bool, one_off: bool) bool {
    return (restore_layout or persist_session) and !attached and !one_off;
}

test "layoutSaveEnabled: only a plain local window saves the layout" {
    try std.testing.expect(layoutSaveEnabled(true, false, false, false));
    try std.testing.expect(layoutSaveEnabled(false, true, false, false));
    // Neither option set: nothing to save.
    try std.testing.expect(!layoutSaveEnabled(false, false, false, false));
    // -f / -e keep the saved layout for the next plain launch.
    try std.testing.expect(!layoutSaveEnabled(true, false, false, true));
    try std.testing.expect(!layoutSaveEnabled(true, true, false, true));
    // Attached to a daemon (-n NAME, persist_session): the daemon saves.
    try std.testing.expect(!layoutSaveEnabled(true, false, true, false));
    try std.testing.expect(!layoutSaveEnabled(true, true, true, false));
}

// ── stdout helpers ────────────────────────────────────────────

pub fn out(msg: []const u8) void {
    compat.writeStdout(msg);
}

pub fn outFmt(buf: []u8, comptime fmt: []const u8, args: anytype) void {
    const msg = std.fmt.bufPrint(buf, fmt, args) catch return;
    out(msg);
}

/// Next scheduled wake deadline in ms. Picks the tightest of:
///   - the hard idle cap (lets maintenance polls run periodically)
///   - cursor-blink flip (when enabled + window focused)
///   - frame-rate cap (when a render is pending but throttled)
///   - persist debounce (layout save fires after quiescent period,
///     only when `restore_layout` or `persist_session` is on)
/// Prefix-mode timeout is intentionally skipped — its 500 ms default
/// already matches the hard cap, and PrefixState.timestamp_ns uses
/// the realtime clock which would mix badly with our monotonic now.
pub fn computeIdleTimeoutMs(
    now_ns: i128,
    last_blink_ns: i128,
    blink_enabled: bool,
    frame_cap_deadline_ns: i128,
    have_pending_render: bool,
    persist_enabled: bool,
    persist_dirty: bool,
    persist_dirty_since_ns: i128,
    cap_ms: i32,
) i32 {
    var t: i32 = cap_ms;
    const one_ms: i128 = 1_000_000;
    if (blink_enabled) {
        const wait = (last_blink_ns + CURSOR_BLINK_NS) - now_ns;
        const wait_ms: i32 = @intCast(@max(@as(i128, 0), @divTrunc(wait, one_ms)));
        if (wait_ms < t) t = wait_ms;
    }
    if (have_pending_render) {
        // Round up: truncating left a sub-millisecond remainder as poll(0),
        // and the loop spun until the frame came due.
        const wait = @max(@as(i128, 0), frame_cap_deadline_ns - now_ns);
        const wait_ms: i32 = @intCast(@min(@as(i128, cap_ms), @divTrunc(wait + one_ms - 1, one_ms)));
        if (wait_ms < t) t = wait_ms;
    }
    // The debounced layout save runs only when persistence is on, and only
    // that save clears `persist_dirty`. Counting the flag without the gate
    // kept the timeout at 0 forever and spun a whole core while idle.
    if (persist_enabled and persist_dirty) {
        const wait = (persist_dirty_since_ns + PERSIST_DEBOUNCE_NS) - now_ns;
        const wait_ms: i32 = @intCast(@max(@as(i128, 0), @divTrunc(wait, one_ms)));
        if (wait_ms < t) t = wait_ms;
    }
    return t;
}

// ── Session restore info ──────────────────────────────────────

pub const RestoreInfo = struct {
    pane_count: u16,
    workspace_panes: [10]u16 = @splat(0),
    workspace_layouts: [10]u8 = @splat(0),
    workspace_ratios: [10]f32 = @splat(0.55),
    active_workspace: u8 = 0,
};

// ── Daemon auto-start ─────────────────────────────────────────

/// Fork a teru daemon named `name` in the background, optionally
/// with a template. Returns true iff the fork succeeded.
pub fn autoStartNamedDaemon(name: []const u8, template: ?[]const u8) bool {
    const exe_path = "/proc/self/exe";
    var name_buf: [128:0]u8 = undefined;
    if (name.len >= name_buf.len) return false;
    @memcpy(name_buf[0..name.len], name);
    name_buf[name.len] = 0;

    // Build argv: teru --daemon NAME [--template TMPL]
    var tmpl_buf: [256:0]u8 = undefined;
    const has_tmpl = if (template) |t| blk: {
        if (t.len >= tmpl_buf.len) break :blk false;
        @memcpy(tmpl_buf[0..t.len], t);
        tmpl_buf[t.len] = 0;
        break :blk true;
    } else false;

    var argv: [6:null]?[*:0]const u8 = .{ null, null, null, null, null, null };
    argv[0] = @ptrCast(exe_path);
    argv[1] = @ptrCast("--daemon");
    argv[2] = @ptrCast(name_buf[0..name.len :0]);
    if (has_tmpl) {
        argv[3] = @ptrCast("--template");
        argv[4] = @ptrCast(tmpl_buf[0..template.?.len :0]);
    }

    const fork_pid = compat.posixFork();
    if (fork_pid < 0) return false;
    if (fork_pid == 0) {
        // ── Daemonize ────────────────────────────────────────────────
        // Detach from the controlling terminal BEFORE exec. A teru session
        // is meant to outlive the connection that started it — you ssh in,
        // run `teru -n work`, and your agents must keep running after you
        // close the laptop. The kernel SIGHUPs the login session's process
        // group when the ssh PTY hangs up; without setsid() the forked
        // daemon is in that group and dies with the connection, taking every
        // pane (every agent) with it. setsid() moves the daemon into a fresh
        // session with NO controlling terminal, so the hangup can't reach it.
        // The child is never a process-group leader here (the parent is), so
        // setsid() always succeeds.
        _ = posix.system.setsid();
        // Re-point std{in,out,err} off the about-to-die client PTY: stdin from
        // /dev/null, stdout/stderr appended to a per-session log file. This
        // keeps the daemon's diagnostics (including TERU_LOG=debug output)
        // captured and tailable after the client disconnects, instead of
        // writing into a dead terminal.
        redirectDaemonStdio(name);
        const envp: [*:null]const ?[*:0]const u8 = @ptrCast(std.c.environ);
        _ = std.c.execve(exe_path, @ptrCast(&argv), envp);
        compat.posixExit(1);
    }
    return true;
}

/// Per-session daemon log path: `$XDG_RUNTIME_DIR/teru-session-<name>.log`.
/// Tail this to watch a backgrounded daemon (see docs/DEBUGGING.md).
pub fn daemonLogPath(buf: []u8, name: []const u8) ?[:0]const u8 {
    const dir = compat.getenv("XDG_RUNTIME_DIR") orelse "/tmp";
    const path = std.fmt.bufPrint(buf, "{s}/teru-session-{s}.log", .{ dir, name }) catch return null;
    if (path.len + 1 > buf.len) return null;
    buf[path.len] = 0;
    return buf[0..path.len :0];
}

/// In the forked daemon child (post-setsid, pre-exec): redirect fd 0 ← /dev/null
/// and fd 1,2 ← the per-session log file, so the daemon no longer holds the
/// client's PTY. Best-effort — a failed open leaves that fd pointing at the old
/// PTY, which is harmless once setsid() has detached the session.
fn redirectDaemonStdio(name: []const u8) void {
    const devnull = posix.system.open("/dev/null", .{ .ACCMODE = .RDONLY }, @as(std.posix.mode_t, 0));
    if (devnull >= 0) {
        _ = std.c.dup2(devnull, 0);
        if (devnull > 2) _ = posix.system.close(devnull);
    }
    var path_buf: [256]u8 = undefined;
    if (daemonLogPath(&path_buf, name)) |log_path| {
        const flags = std.posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true };
        const logfd = std.c.open(log_path.ptr, flags, @as(std.posix.mode_t, 0o600));
        if (logfd >= 0) {
            _ = std.c.dup2(logfd, 1);
            _ = std.c.dup2(logfd, 2);
            if (logfd > 2) _ = posix.system.close(logfd);
        }
    }
}

/// Default-daemon variant of autoStartNamedDaemon (no template).
pub fn autoStartDaemon() bool {
    return autoStartNamedDaemon("default", null);
}

// ── Template resolution ───────────────────────────────────────

/// Resolve a template NAME to a file path. Search order:
///   1. exact path (contains "/" or ends with ".tsess")
///   2. ~/.config/teru/templates/NAME.tsess
///   3. ./examples/NAME.tsess
/// Returns null if not found.
pub fn resolveTemplatePath(io: std.Io, name: []const u8, buf: *[512]u8) ?[]const u8 {
    if (std.mem.find(u8, name, "/") != null or std.mem.endsWith(u8, name, ".tsess")) {
        if (name.len < buf.len) {
            @memcpy(buf[0..name.len], name);
            return buf[0..name.len];
        }
        return null;
    }

    const Dir = std.Io.Dir;
    const home = compat.getenv("HOME") orelse "/tmp";

    // Existence check via openFile + immediate close. Zig 0.16's
    // Dir.access has overlapping error sets (NotFound vs perm) that
    // don't help here — an open-and-close round-trip is simpler and
    // a few µs either way for a startup-time path resolver.
    if (std.fmt.bufPrint(buf, "{s}/.config/teru/templates/{s}.tsess", .{ home, name })) |path| {
        if (Dir.cwd().openFile(io, path, .{})) |file| {
            file.close(io);
            return path;
        } else |_| {}
    } else |_| {}

    if (std.fmt.bufPrint(buf, "examples/{s}.tsess", .{name})) |path| {
        if (Dir.cwd().openFile(io, path, .{})) |file| {
            file.close(io);
            return path;
        } else |_| {}
    } else |_| {}

    return null;
}

/// Apply a .tsess template: parse it, create workspaces and panes
/// as defined.
pub fn applyTemplate(allocator: std.mem.Allocator, mux: *Multiplexer, graph: *ProcessGraph, template: []const u8, io: std.Io) void {
    var path_buf: [512]u8 = undefined;
    const path = resolveTemplatePath(io, template, &path_buf) orelse {
        var msg: [128]u8 = undefined;
        outFmt(&msg, "[teru] Template '{s}' not found\n", .{template});
        return;
    };

    // Was: std.c.fopen + std.c.fread + std.c.fclose. Zig 0.16
    // prefers Io.Dir / Io.File — same reader, with proper slice
    // returns and error propagation instead of a stateful FILE*.
    const Dir = std.Io.Dir;
    const file = Dir.cwd().openFile(io, path, .{}) catch {
        var msg: [128]u8 = undefined;
        outFmt(&msg, "[teru] Cannot read template: {s}\n", .{path});
        return;
    };
    defer file.close(io);

    var file_buf: [SessionDef.max_file_size]u8 = undefined;
    const file_len = file.readPositionalAll(io, &file_buf, 0) catch |err| {
        var msg: [128]u8 = undefined;
        outFmt(&msg, "[teru] Template read failed: {s} ({s})\n", .{ path, @errorName(err) });
        return;
    };
    if (file_len == 0) return;

    var def = SessionDef.parse(allocator, file_buf[0..file_len]) catch {
        var msg: [128]u8 = undefined;
        outFmt(&msg, "[teru] Failed to parse template: {s}\n", .{path});
        return;
    };
    defer def.deinit();

    SessionDef.restore(&def, mux, graph, DEFAULT_ROWS, DEFAULT_COLS);

    var msg: [128]u8 = undefined;
    outFmt(&msg, "[teru] Applied template '{s}' ({d} workspaces)\n", .{ template, def.workspace_count });
}

// ── Session persistence ───────────────────────────────────────

pub fn persistSave(mux: *Multiplexer, graph: *const ProcessGraph, allocator: std.mem.Allocator, io: std.Io) void {
    const sess_dir = Session.getSessionDir(allocator) catch return;
    defer allocator.free(sess_dir);
    compat.ensureDirC(sess_dir);
    var path_buf: [512]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}.bin", .{ sess_dir, mux.persist_session_name }) catch return;
    mux.saveSession(graph, path, io) catch |err| {
        var ebuf: [128]u8 = undefined;
        outFmt(&ebuf, "[teru] session save failed: {s}\n", .{@errorName(err)});
    };
}

// ── Hook wiring ───────────────────────────────────────────────

/// Transfer hook commands from Config into the Hooks struct.
pub fn loadHooks(config: *const Config, hooks: *Hooks) void {
    if (config.hook_on_spawn) |cmd| hooks.setHook(.spawn, cmd);
    if (config.hook_on_close) |cmd| hooks.setHook(.close, cmd);
    if (config.hook_on_agent_start) |cmd| hooks.setHook(.agent_start, cmd);
    if (config.hook_on_session_save) |cmd| hooks.setHook(.session_save, cmd);
}

// ── Agent lifecycle helpers ───────────────────────────────────

/// Record an agent graph node under a workspace matching its group name.
/// Uses a simple hash of the group name to pick workspace 1-8.
///
/// Only the process graph is updated. `node_id` is a ProcessGraph id, not a
/// pane id, so it must never go into a layout workspace: that added a phantom
/// tile for every OSC 9999 agent:start (which any program output can send),
/// could collide with a real pane id, and nothing ever removed it.
pub fn autoAssignAgentWorkspace(mux: *Multiplexer, node_id: u64, group: []const u8) void {
    var hash: u32 = 0;
    for (group) |c| hash = hash *% 31 +% c;
    const ws: u8 = @truncate((hash % 8) + 1);

    if (mux.graph) |g| g.moveToWorkspace(node_id, ws);
}

/// Mark an agent finished by looking it up by name.
pub fn markAgentFinished(graph: *ProcessGraph, name: []const u8, exit_status: ?[]const u8) void {
    const node_id = graph.findAgentByName(name) orelse return;
    const exit_code: u8 = if (exit_status) |status| blk: {
        if (std.mem.eql(u8, status, "success") or std.mem.eql(u8, status, "0")) break :blk 0;
        break :blk 1;
    } else 1;
    graph.markFinished(node_id, exit_code);
}

/// Update an agent's task description + progress by name.
pub fn updateAgentStatusByName(graph: *ProcessGraph, name: []const u8, task: ?[]const u8, progress: ?f32) void {
    const node_id = graph.findAgentByName(name) orelse return;
    graph.updateAgentStatus(node_id, task, progress);
}

/// Update the most recently spawned running agent's task description.
pub fn updateLatestAgentTask(graph: *ProcessGraph, task: []const u8) void {
    var latest_id: ?ProcessGraph.NodeId = null;
    var latest_time: i128 = 0;
    var it = graph.nodes.iterator();
    while (it.next()) |entry| {
        const node = entry.value_ptr;
        if (node.kind == .agent and node.state == .running and node.started_at > latest_time) {
            latest_time = node.started_at;
            latest_id = node.id;
        }
    }
    if (latest_id) |id| graph.updateAgentStatus(id, task, null);
}

// ── Daemon wire helpers ───────────────────────────────────────
//
// Both runTuiDaemonMode and runWindowedDaemonMode talk to a daemon
// over a Unix socket using the daemon_proto format. These live here
// because both modes need them.

/// Poll daemon IPC socket for tagged PTY output and feed to each
/// pane's VtParser. Returns true if anything was processed.
pub fn pollDaemonOutput(fd: posix.fd_t, mux: *Multiplexer, buf: []u8) bool {
    var any = false;
    var hdr: daemon_proto.Header = undefined;
    var recv_buf: [daemon_proto.max_payload]u8 = undefined;
    _ = buf;

    while (daemon_proto.recvMessage(fd, &hdr, &recv_buf)) |payload| {
        switch (hdr.tag) {
            .output => {
                if (daemon_proto.decodePanePayload(payload)) |pp| {
                    if (mux.getPaneById(pp.pane_id)) |pane| {
                        if (pp.data.len > 0) {
                            pane.vt.feed(pp.data);
                            pane.grid.dirty = true;
                            any = true;
                        }
                    }
                }
            },
            .workspace_names => parseWorkspaceNames(mux, payload),
            .state_sync => {
                parseDaemonStateSync(fd, mux, payload);
                any = true;
            },
            .pane_event => {
                if (payload.len >= 9) {
                    const pane_id = std.mem.readInt(u64, payload[0..8], .little);
                    const event = payload[8];
                    if (event == 1) mux.closePane(pane_id);
                    // event == 0 (created) handled via state_sync
                }
                any = true;
            },
            else => {},
        }
    }
    return any;
}

/// Parse a `workspace_names` message: `[count:1]` then count x `[len:1][utf8]`.
/// A zero length clears the label back to the digit. Malformed / truncated
/// payloads stop at the last complete entry rather than erroring — the labels
/// are cosmetic and must never be able to kill an attach.
pub fn parseWorkspaceNames(mux: *Multiplexer, payload: []const u8) void {
    if (payload.len < 1) return;
    const count = @min(payload[0], 10);
    var pos: usize = 1;
    for (0..count) |wi| {
        if (pos >= payload.len) return;
        const len = payload[pos];
        pos += 1;
        if (pos + len > payload.len) return;
        mux.layout_engine.workspaces[wi].setLabel(payload[pos..][0..len]);
        pos += len;
    }
}

/// Parse state_sync from daemon and create/update remote panes.
/// Restores exact workspace position, active pane, layout, ratio.
/// Format: [active_ws:1][ws_count:1]
///   per-ws × N: [layout:1][pane_count:1][ratio_x100:1][reserved:1][active_pane_id:8]
///   per-pane (ordered by workspace position): [pane_id:8][rows:2][cols:2][ws_idx:1]
pub fn parseDaemonStateSync(daemon_fd: posix.fd_t, mux: *Multiplexer, payload: []const u8) void {
    if (payload.len < 2) return;
    const active_ws = payload[0];
    const ws_count = @min(payload[1], 10);
    var pos: usize = 2;

    const LE = @import("../tiling/LayoutEngine.zig");

    for (0..ws_count) |wi| {
        if (pos + 12 > payload.len) break;
        const layout_byte = payload[pos];
        pos += 1;
        _ = payload[pos]; // pane_count
        pos += 1;
        const ratio_x100 = payload[pos];
        pos += 1;
        pos += 1; // reserved
        const active_pane_id = std.mem.readInt(u64, payload[pos..][0..8], .little);
        pos += 8;

        if (wi < 10) {
            var ws = &mux.layout_engine.workspaces[wi];
            ws.layout = @enumFromInt(@min(layout_byte, @intFromEnum(LE.Layout.accordion)));
            // Pin: the daemon's layout is authoritative. Without this, the
            // per-pane addNode loop below re-runs autoSelectLayout and overwrites
            // the layout the daemon just told us (grid → master-stack on 4 panes).
            ws.layout_pinned = true;
            ws.active_node = if (active_pane_id != 0) active_pane_id else null;
            ws.master_ratio = LE.Workspace.clampRatio(@as(f32, @floatFromInt(ratio_x100)) / 100.0, ws.master_ratio);
        }
    }

    // Rebuild each workspace's pane order from the daemon's authoritative list.
    // The per-pane section lists panes per workspace IN node_ids order, so we
    // clear the local order and re-add in that order. Previously every existing
    // pane was skipped (`continue`), so a daemon-side reorder — swap-next/prev,
    // move-to-workspace — never reached the client and looked like a no-op.
    // master_id is a pane id (not an index) so it survives the clear;
    // active_index is re-resolved from active_node below; closed panes simply
    // don't reappear in the list so they drop out of the order too.
    for (&mux.layout_engine.workspaces) |*ws| ws.node_ids.clearRetainingCapacity();

    const Pane = @import("../core/Pane.zig");
    while (pos + 13 <= payload.len) {
        const pane_id = std.mem.readInt(u64, payload[pos..][0..8], .little);
        pos += 8;
        const rows = std.mem.readInt(u16, payload[pos..][0..2], .little);
        pos += 2;
        const cols = std.mem.readInt(u16, payload[pos..][0..2], .little);
        pos += 2;
        const ws_idx = payload[pos];
        pos += 1;

        if (mux.getPaneById(pane_id) == null) {
            const pane = Pane.initRemote(mux.allocator, rows, cols, pane_id, daemon_fd, mux.spawn_config) catch continue;
            if (pane_id >= mux.next_pane_id) mux.next_pane_id = pane_id + 1;
            mux.panes.append(mux.allocator, pane) catch continue;
            // append() may have reallocated mux.panes, moving every Pane struct
            // and dangling each pane's self-pointers (vt.grid, vt.response_ctx,
            // grid.scrollback). Re-link ALL panes, not just the new one — same
            // invariant Multiplexer.addPane upholds.
            for (mux.panes.items) |*p| p.linkVt(mux.allocator);
        }

        if (ws_idx < 10) {
            mux.layout_engine.workspaces[ws_idx].addNode(mux.allocator, pane_id) catch |err| {
                var ebuf: [128]u8 = undefined;
                outFmt(&ebuf, "[teru] layout addNode failed: {s}\n", .{@errorName(err)});
            };
        }
    }

    mux.switchWorkspace(active_ws);

    // Resolve the daemon's focus (shipped as active_node = getActiveNodeId())
    // into active_index now that node_ids is populated. The renderer highlights
    // by active_index, so without this the client's highlight + click-rect base
    // never tracked the daemon's real focus (S1/S2). Doing it HERE covers every
    // caller: initial attach (tui.zig), steady-state state_sync, and
    // pollDaemonOutput — the last two previously had no resolver / a duplicate.
    for (&mux.layout_engine.workspaces) |*wsp| {
        if (wsp.active_node) |node_id| {
            for (wsp.node_ids.items, 0..) |nid, idx| {
                if (nid == node_id) {
                    wsp.active_index = idx;
                    break;
                }
            }
        }
    }

    for (mux.panes.items) |*p| p.grid.dirty = true;
}

/// Send a command to the daemon (for windowed-daemon mode).
pub fn sendDaemonCommand(fd: posix.fd_t, cmd: daemon_proto.Command, arg: ?u8) void {
    var buf: [2]u8 = undefined;
    buf[0] = @intFromEnum(cmd);
    const len: usize = if (arg) |a| blk: {
        buf[1] = a;
        break :blk 2;
    } else 1;
    _ = daemon_proto.sendMessage(fd, .command, buf[0..len]);
}

/// Send keyboard input to the daemon's active pane.
pub fn sendDaemonInput(fd: posix.fd_t, data: []const u8) void {
    _ = daemon_proto.sendMessage(fd, .active_input, data);
}

/// Process a Claude Code hook event: update ProcessGraph and fire
/// hooks. Frees event + queued strings via the `defer` block.
pub fn processHookEvent(
    graph: *ProcessGraph,
    hooks: *Hooks,
    ev: HookListener.QueuedEvent,
    allocator: std.mem.Allocator,
) void {
    defer {
        var event = ev.event;
        HookHandler.freeHookEvent(&event, allocator);
        if (ev.session_id) |s| allocator.free(s);
        if (ev.tool_name) |s| allocator.free(s);
        if (ev.tool_input) |s| allocator.free(s);
    }

    switch (ev.event) {
        .subagent_start => |e| {
            _ = graph.spawn(.{
                .name = e.agent_type,
                .kind = .agent,
                .pid = null,
                .agent = .{
                    .group = "claude-code",
                    .role = e.agent_type,
                },
            }) catch return;
            hooks.fire(.agent_start);
        },
        .subagent_stop => |e| markAgentFinished(graph, e.agent_id, null),
        .teammate_idle => |e| {
            if (graph.findAgentByName(e.agent_id)) |node_id| {
                if (graph.nodes.getPtr(node_id)) |node| node.state = .paused;
            }
        },
        .task_created => |e| updateLatestAgentTask(graph, e.description),
        .task_completed => {},
        .pre_tool_use => |e| updateLatestAgentTask(graph, e.tool_name),
        .post_tool_use => {},
        .post_tool_use_failure => {},
        .session_start => {},
        .session_end => {},
        .stop => {},
        .stop_failure => {},
        .notification => {},
        .pre_compact, .post_compact => {},
        .unknown => {},
    }
}

test "parseDaemonStateSync: multi-pane attach re-links every pane's vt.grid" {
    // Regression: attaching a session with ≥2 panes (enough to grow mux.panes
    // past ArrayList capacity) used to SIGSEGV in vt.feed() during the
    // state-sync replay. parseDaemonStateSync appended each pane then linked
    // ONLY the new one, so a reallocating append left earlier panes' vt.grid
    // self-pointer dangling. Single-pane sessions never reallocate, so they
    // attached fine — which is exactly why it slipped through. Fix re-links
    // ALL panes after every append (same invariant as Multiplexer.addPane).
    const testing = std.testing;
    var mux = Multiplexer.init(testing.allocator);
    defer mux.deinit();

    const n_panes = 9; // 0→1→2→4→8→16 cap growth ⇒ several reallocations
    var payload: [2 + 12 + n_panes * 13]u8 = undefined;
    payload[0] = 0; // active_ws
    payload[1] = 1; // ws_count
    payload[2] = 0; // layout
    payload[3] = n_panes; // pane_count (informational)
    payload[4] = 50; // ratio_x100
    payload[5] = 0; // reserved
    std.mem.writeInt(u64, payload[6..14], 1, .little); // active_pane_id
    var pos: usize = 14;
    var pid: u64 = 1;
    while (pid <= n_panes) : (pid += 1) {
        std.mem.writeInt(u64, payload[pos..][0..8], pid, .little);
        pos += 8;
        std.mem.writeInt(u16, payload[pos..][0..2], 24, .little); // rows
        pos += 2;
        std.mem.writeInt(u16, payload[pos..][0..2], 80, .little); // cols
        pos += 2;
        payload[pos] = 0; // ws_idx
        pos += 1;
    }

    parseDaemonStateSync(-1, &mux, &payload);
    try testing.expectEqual(@as(usize, n_panes), mux.panes.items.len);

    // The invariant the bug violated: every parser points at its OWN grid.
    for (mux.panes.items) |*pane| {
        try testing.expectEqual(&pane.grid, pane.vt.grid);
    }

    // And feeding lands in the right grid for an early pane (would deref a
    // dangling pointer pre-fix). Printable byte ⇒ no PTY response triggered.
    mux.panes.items[0].vt.feed("X");
    try testing.expectEqual(@as(u16, 1), mux.panes.items[0].grid.cursor_col);
}

test "parseDaemonStateSync: truncated workspace-metadata → returns gracefully" {
    const testing = std.testing;
    var mux = Multiplexer.init(testing.allocator);
    defer mux.deinit();

    // Format: [active_ws:1][ws_count:1]
    //   per-ws × N: [layout:1][pane_count:1][ratio_x100:1][reserved:1][active_pane_id:8]
    // Payload claims 2 workspaces but only has 1 complete header + 3 bytes into the second
    var payload: [2 + 12 + 3]u8 = undefined;
    payload[0] = 0; // active_ws
    payload[1] = 2; // ws_count (claims 2)
    // First workspace: complete 12-byte header
    payload[2] = 0; // layout
    payload[3] = 0; // pane_count
    payload[4] = 50; // ratio_x100
    payload[5] = 0; // reserved
    std.mem.writeInt(u64, payload[6..14], 1, .little); // active_pane_id
    // Second workspace: incomplete (only 3 bytes, needs 12)
    payload[14] = 5; // layout (partial)
    payload[15] = 0; // pane_count (partial)
    payload[16] = 50; // ratio_x100 (partial, but still missing 9 bytes)

    // Should break cleanly at line 407: if (pos + 12 > payload.len) break;
    parseDaemonStateSync(-1, &mux, &payload);

    // First workspace should be processed, second should be skipped
    try testing.expectEqual(@as(u8, 0), @intFromEnum(mux.layout_engine.workspaces[0].layout));
    try testing.expectEqual(true, mux.layout_engine.workspaces[0].layout_pinned);
}

test "parseDaemonStateSync: truncated per-pane section → returns gracefully" {
    const testing = std.testing;
    var mux = Multiplexer.init(testing.allocator);
    defer mux.deinit();

    // Claim 1 workspace with 2 panes, but only provide header + 1 complete pane + 5 bytes of a second
    // Format: [active_ws:1][ws_count:1][layout:1][pane_count:1][ratio_x100:1][reserved:1][active_pane_id:8]
    //         [pane_id:8][rows:2][cols:2][ws_idx:1] × N
    var payload: [2 + 12 + 13 + 5]u8 = undefined;
    payload[0] = 0; // active_ws
    payload[1] = 1; // ws_count

    // Workspace header
    payload[2] = 0; // layout
    payload[3] = 2; // pane_count (claims 2 panes, but second is truncated)
    payload[4] = 50; // ratio_x100
    payload[5] = 0; // reserved
    std.mem.writeInt(u64, payload[6..14], 1, .little); // active_pane_id

    var pos: usize = 14;

    // First pane (complete, 13 bytes)
    std.mem.writeInt(u64, payload[pos..][0..8], 1, .little);
    pos += 8;
    std.mem.writeInt(u16, payload[pos..][0..2], 24, .little); // rows
    pos += 2;
    std.mem.writeInt(u16, payload[pos..][0..2], 80, .little); // cols
    pos += 2;
    payload[pos] = 0; // ws_idx
    pos += 1;

    // Second pane (truncated, only 5 bytes of 13)
    // pos = 27, payload.len = 32, so only 5 bytes left
    payload[pos] = 0xFF; // partial pane_id
    pos += 1;
    payload[pos] = 0xFF; // partial pane_id
    pos += 1;
    payload[pos] = 0xFF; // partial pane_id
    pos += 1;
    payload[pos] = 0xFF; // partial pane_id
    pos += 1;
    payload[pos] = 0xFF; // partial pane_id (only 5 bytes, needs 13)

    // Should break cleanly at line 441: while (pos + 13 <= payload.len)
    parseDaemonStateSync(-1, &mux, &payload);

    // Only the first pane should be added
    try testing.expectEqual(@as(usize, 1), mux.panes.items.len);
    if (mux.panes.items.len > 0) {
        try testing.expectEqual(@as(u64, 1), mux.panes.items[0].id);
    }
}

test "parseDaemonStateSync: invalid layout byte > enum max → clamps safely" {
    const testing = std.testing;
    var mux = Multiplexer.init(testing.allocator);
    defer mux.deinit();

    // Layout enum max is accordion = 7. Payload with layout_byte = 0xFF should clamp to 7.
    // The clamping happens at line 420: @enumFromInt(@min(layout_byte, @intFromEnum(LE.Layout.accordion)))
    var payload: [2 + 12 + 13]u8 = undefined;
    payload[0] = 0; // active_ws
    payload[1] = 1; // ws_count

    // Workspace header with invalid layout byte
    payload[2] = 0xFF; // layout_byte = 255 (way beyond enum max of 7)
    payload[3] = 1; // pane_count
    payload[4] = 50; // ratio_x100
    payload[5] = 0; // reserved
    std.mem.writeInt(u64, payload[6..14], 1, .little); // active_pane_id

    // One pane
    std.mem.writeInt(u64, payload[14..22], 1, .little);
    std.mem.writeInt(u16, payload[22..24], 24, .little); // rows
    std.mem.writeInt(u16, payload[24..26], 80, .little); // cols
    payload[26] = 0; // ws_idx

    // Should not panic. The @min clamping ensures layout_byte is ≤ 7 before @enumFromInt.
    parseDaemonStateSync(-1, &mux, &payload);

    // Workspace layout should be clamped to accordion (7)
    const LE = @import("../tiling/LayoutEngine.zig");
    try testing.expectEqual(LE.Layout.accordion, mux.layout_engine.workspaces[0].layout);
    try testing.expectEqual(true, mux.layout_engine.workspaces[0].layout_pinned);
}

test "parseDaemonStateSync: ws_idx >= 10 → skipped safely without panic" {
    const testing = std.testing;
    var mux = Multiplexer.init(testing.allocator);
    defer mux.deinit();

    // Workspace 0 header + one pane with ws_idx = 15 (out of bounds for workspaces[10])
    // The check at line 462: if (ws_idx < 10) should skip the addNode safely.
    var payload: [2 + 12 + 13]u8 = undefined;
    payload[0] = 0; // active_ws
    payload[1] = 1; // ws_count

    // Workspace header
    payload[2] = 0; // layout
    payload[3] = 1; // pane_count
    payload[4] = 50; // ratio_x100
    payload[5] = 0; // reserved
    std.mem.writeInt(u64, payload[6..14], 1, .little); // active_pane_id

    // Pane with invalid ws_idx
    std.mem.writeInt(u64, payload[14..22], 1, .little); // pane_id
    std.mem.writeInt(u16, payload[22..24], 24, .little); // rows
    std.mem.writeInt(u16, payload[24..26], 80, .little); // cols
    payload[26] = 15; // ws_idx = 15 (invalid, should be skipped)

    // Should not panic or access out-of-bounds memory
    parseDaemonStateSync(-1, &mux, &payload);

    // Pane should still be created but not added to any workspace
    try testing.expectEqual(@as(usize, 1), mux.panes.items.len);

    // No workspace should have the pane (all workspaces should be empty)
    for (&mux.layout_engine.workspaces) |*ws| {
        try testing.expectEqual(@as(usize, 0), ws.node_ids.items.len);
    }
}

test "parseWorkspaceNames: applies labels and survives truncation" {
    var mux = Multiplexer.init(std.testing.allocator);
    defer mux.deinit();

    // count=2, ["dev"], [""] — the second clears rather than names.
    parseWorkspaceNames(&mux, &[_]u8{ 2, 3, 'd', 'e', 'v', 0 });
    try std.testing.expectEqualStrings("dev", mux.layout_engine.workspaces[0].label());
    try std.testing.expectEqual(@as(usize, 0), mux.layout_engine.workspaces[1].label().len);

    // A payload that promises more bytes than it carries must stop cleanly at
    // the last complete entry, not read past the end.
    parseWorkspaceNames(&mux, &[_]u8{ 3, 2, 'o', 'k', 9, 'x' });
    try std.testing.expectEqualStrings("ok", mux.layout_engine.workspaces[0].label());
    parseWorkspaceNames(&mux, &[_]u8{});
    try std.testing.expectEqualStrings("ok", mux.layout_engine.workspaces[0].label());
}

test "computeIdleTimeoutMs: an unsaved layout with persistence off does not spin" {
    const now: i128 = 10 * std.time.ns_per_s;
    const since = now - 5 * std.time.ns_per_s; // dirty for 5 s, long past the debounce
    // Persistence off (the default): the flag is never cleared, so it must not count.
    try std.testing.expectEqual(@as(i32, 500), computeIdleTimeoutMs(now, 0, false, 0, false, false, true, since, 500));
    // Persistence on: the overdue save wakes the loop at once.
    try std.testing.expectEqual(@as(i32, 0), computeIdleTimeoutMs(now, 0, false, 0, false, true, true, since, 500));
    // A throttled frame wakes the loop at the frame deadline.
    try std.testing.expectEqual(@as(i32, 17), computeIdleTimeoutMs(now, 0, false, now + 16_666_667, true, false, false, 0, 500));
}

test "computeIdleTimeoutMs: the frame-cap wait rounds up, so the loop never polls with 0 early" {
    const now: i128 = 10 * std.time.ns_per_s;
    // Less than a millisecond before the deadline: wait 1 ms, not poll(0).
    try std.testing.expectEqual(@as(i32, 1), computeIdleTimeoutMs(now, 0, false, now + 400_000, true, false, false, 0, 500));
    try std.testing.expectEqual(@as(i32, 1), computeIdleTimeoutMs(now, 0, false, now + 1, true, false, false, 0, 500));
    // Exactly on a millisecond boundary: no extra millisecond.
    try std.testing.expectEqual(@as(i32, 2), computeIdleTimeoutMs(now, 0, false, now + 2_000_000, true, false, false, 0, 500));
    // Due or overdue: render now.
    try std.testing.expectEqual(@as(i32, 0), computeIdleTimeoutMs(now, 0, false, now, true, false, false, 0, 500));
    try std.testing.expectEqual(@as(i32, 0), computeIdleTimeoutMs(now, 0, false, now - 3_000_000, true, false, false, 0, 500));
    // A far deadline is still bounded by the cap.
    try std.testing.expectEqual(@as(i32, 500), computeIdleTimeoutMs(now, 0, false, now + 9 * std.time.ns_per_s, true, false, false, 0, 500));
}

test "autoAssignAgentWorkspace never adds graph ids to the layout" {
    const testing = std.testing;
    var mux = Multiplexer.init(testing.allocator);
    defer mux.deinit();
    var i: u64 = 1;
    while (i <= 20) : (i += 1) autoAssignAgentWorkspace(&mux, i, "group-x");
    for (&mux.layout_engine.workspaces) |*ws| {
        try testing.expectEqual(@as(usize, 0), ws.node_ids.items.len);
    }
}
