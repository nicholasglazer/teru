//! Agent MCP tool implementations — the dispatch adapters (`call*`),
//! tool bodies (`tool*`), key/JSON helpers, and inline tests for
//! McpServer. Split out of McpServer.zig (which now holds only
//! socket lifecycle + dispatch wiring). Each `call*` unpacks the
//! JSON params and delegates to its `tool*`; the `dispatch_table`
//! in McpServer.zig routes by index to the `pub` `call*` adapters
//! here. `self` is always the owning `*McpServer`.

const std = @import("std");
const posix = std.posix;
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Multiplexer = @import("../core/Multiplexer.zig");
const ProcessGraph = @import("../graph/ProcessGraph.zig");
const Grid = @import("../core/Grid.zig");
const compat = @import("../compat.zig");
const ipc = @import("../server/ipc.zig");
const png = @import("../png.zig");
const tier = @import("../render/tier.zig");

const tools = @import("McpTools.zig");
const okText = tools.okText; // success-envelope formatter (see McpTools.okText)
const mcp_dispatch = @import("McpDispatch.zig");
const forward = @import("forward.zig");
const build_options = @import("build_options");
const McpServer = @import("McpServer.zig");

// TODO: Migrate to std.Io.net.UnixAddress.listen() once the Io.net API supports
// non-blocking accept (needed for single-threaded event loop integration).
// As of 0.16-dev.3039, Server.accept() either blocks or returns WouldBlock with
// no public API to set the socket to non-blocking mode.

const max_request: usize = 65536;
const max_response: usize = 65536;
const socket_path_max: usize = 108; // Unix domain socket sun_path limit

/// Invalid-fd sentinel. `compat.fd_t` is `c_int` on POSIX (−1 is the
/// conventional invalid value) and `*anyopaque` on Windows (HANDLE).
/// This module only runs on POSIX at runtime — Windows never reaches
/// the daemon path — but the field declarations must still type-check.
const invalid_fd: compat.fd_t = if (builtin.os.tag == .windows)
    @ptrFromInt(std.math.maxInt(usize))
else
    -1;
const F = @import("McpFramework.zig").Framework(McpServer);

/// Clamp an untrusted u64 JSON int down to u32 so an oversized count param
/// (e.g. `lines: 9999999999`) can't trip an illegal-narrowing @intCast panic
/// in the shipped ReleaseSafe build (which would abort the whole terminal).
fn clampU32(v: u64) u32 {
    return @intCast(@min(v, std.math.maxInt(u32)));
}

pub fn callListPanes(self: *McpServer, params: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    _ = params;
    return toolListPanes(self, buf, id);
}
pub fn callReadOutput(self: *McpServer, params: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    const pane_id = tools.extractNestedJsonInt(params, "pane_id") orelse
        return tools.jsonRpcError(buf, id, -32602, "Missing pane_id");
    const lines = tools.extractNestedJsonInt(params, "lines") orelse 50;
    return toolReadOutput(self, pane_id, clampU32(lines), buf, id);
}
pub fn callGetGraph(self: *McpServer, params: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    _ = params;
    return toolGetGraph(self, buf, id);
}
pub fn callSendInput(self: *McpServer, params: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    const pane_id = tools.extractNestedJsonInt(params, "pane_id") orelse
        return tools.jsonRpcError(buf, id, -32602, "Missing pane_id");
    const text = tools.extractNestedJsonString(params, "text") orelse
        return tools.jsonRpcError(buf, id, -32602, "Missing text");
    return toolSendInput(self, pane_id, text, buf, id);
}
pub fn callCreatePane(self: *McpServer, params: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    const workspace = tools.extractNestedJsonInt(params, "workspace") orelse 0;
    if (workspace > 9) return tools.jsonRpcError(buf, id, -32602, "Workspace must be 0-9");
    const dir_str = tools.extractNestedJsonString(params, "direction");
    const is_horizontal = if (dir_str) |d| std.mem.eql(u8, d, "horizontal") else false;
    const command = tools.extractNestedJsonString(params, "command");
    const cwd = tools.extractNestedJsonString(params, "cwd");
    return toolCreatePane(self, @intCast(workspace), is_horizontal, command, cwd, buf, id);
}
pub fn callBroadcast(self: *McpServer, params: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    const workspace = tools.extractNestedJsonInt(params, "workspace") orelse
        return tools.jsonRpcError(buf, id, -32602, "Missing workspace");
    if (workspace > 9) return tools.jsonRpcError(buf, id, -32602, "Workspace must be 0-9");
    const text = tools.extractNestedJsonString(params, "text") orelse
        return tools.jsonRpcError(buf, id, -32602, "Missing text");
    return toolBroadcast(self, @intCast(workspace), text, buf, id);
}
pub fn callSendKeys(self: *McpServer, params: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    const pane_id = tools.extractNestedJsonInt(params, "pane_id") orelse
        return tools.jsonRpcError(buf, id, -32602, "Missing pane_id");
    return toolSendKeys(self, pane_id, params, buf, id);
}
pub fn callGetState(self: *McpServer, params: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    const pane_id = tools.extractNestedJsonInt(params, "pane_id") orelse
        return tools.jsonRpcError(buf, id, -32602, "Missing pane_id");
    return toolGetState(self, pane_id, buf, id);
}
pub fn callFocusPane(self: *McpServer, params: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    const pane_id = tools.extractNestedJsonInt(params, "pane_id") orelse
        return tools.jsonRpcError(buf, id, -32602, "Missing pane_id");
    return toolFocusPane(self, pane_id, buf, id);
}
pub fn callClosePane(self: *McpServer, params: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    const pane_id = tools.extractNestedJsonInt(params, "pane_id") orelse
        return tools.jsonRpcError(buf, id, -32602, "Missing pane_id");
    return toolClosePane(self, pane_id, buf, id);
}
pub fn callSwitchWorkspace(self: *McpServer, params: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    const workspace = tools.extractNestedJsonInt(params, "workspace") orelse
        return tools.jsonRpcError(buf, id, -32602, "Missing workspace");
    if (workspace > 9) return tools.jsonRpcError(buf, id, -32602, "Workspace must be 0-9");
    return toolSwitchWorkspace(self, @intCast(workspace), buf, id);
}
pub fn callScroll(self: *McpServer, params: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    const pane_id = tools.extractNestedJsonInt(params, "pane_id") orelse
        return tools.jsonRpcError(buf, id, -32602, "Missing pane_id");
    const direction = tools.extractNestedJsonString(params, "direction") orelse "up";
    const lines = tools.extractNestedJsonInt(params, "lines") orelse 10;
    return toolScroll(self, pane_id, direction, clampU32(lines), buf, id);
}
pub fn callWaitFor(self: *McpServer, params: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    const pane_id = tools.extractNestedJsonInt(params, "pane_id") orelse
        return tools.jsonRpcError(buf, id, -32602, "Missing pane_id");
    const pattern = tools.extractNestedJsonString(params, "pattern") orelse
        return tools.jsonRpcError(buf, id, -32602, "Missing pattern");
    const lines = tools.extractNestedJsonInt(params, "lines") orelse 20;
    return toolWaitFor(self, pane_id, pattern, clampU32(lines), buf, id);
}
pub fn callSetLayout(self: *McpServer, params: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    const layout_str = tools.extractNestedJsonString(params, "layout") orelse
        return tools.jsonRpcError(buf, id, -32602, "Missing layout");
    const workspace = tools.extractNestedJsonInt(params, "workspace") orelse 0;
    if (workspace > 9) return tools.jsonRpcError(buf, id, -32602, "Workspace must be 0-9");
    return toolSetLayout(self, @intCast(workspace), layout_str, buf, id);
}
pub fn callSetConfig(self: *McpServer, params: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    const key = tools.extractNestedJsonString(params, "key") orelse
        return tools.jsonRpcError(buf, id, -32602, "Missing key");
    const value = tools.extractNestedJsonString(params, "value") orelse
        return tools.jsonRpcError(buf, id, -32602, "Missing value");
    return toolSetConfig(self, key, value, buf, id);
}
pub fn callGetConfig(self: *McpServer, params: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    _ = params;
    return toolGetConfig(self, buf, id);
}
pub fn callSessionSave(self: *McpServer, params: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    const name = tools.extractNestedJsonString(params, "name") orelse
        return tools.jsonRpcError(buf, id, -32602, "Missing name");
    return toolSessionSave(self, name, buf, id);
}
pub fn callSessionRestore(self: *McpServer, params: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    const name = tools.extractNestedJsonString(params, "name") orelse
        return tools.jsonRpcError(buf, id, -32602, "Missing name");
    return toolSessionRestore(self, name, buf, id);
}
pub fn callScreenshot(self: *McpServer, params: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    const path = tools.extractNestedJsonString(params, "path") orelse "/tmp/teru-screenshot.png";
    return toolScreenshot(self, path, buf, id);
}

pub fn callSubscribeEvents(self: *McpServer, params: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    _ = params;
    const teru_path = self.event_socket_path[0..self.event_socket_path_len];

    // Best-effort discovery of the teruwm event socket — agents asking
    // for events usually want both. Returning null when teruwm isn't
    // running is more honest than silently omitting the key.
    const teruwm_path: []const u8 = forward.findTeruwmEventsSocket() orelse "";

    // Response is MCP-wrapped: result.content[0].text contains the
    // double-JSON-encoded object (same pattern as every other tool).
    if (teruwm_path.len > 0) {
        return okText(buf, id, "{{\\\"teru\\\":\\\"{s}\\\",\\\"teruwm\\\":\\\"{s}\\\"}}", .{teru_path, teruwm_path});
    }
    return okText(buf, id, "{{\\\"teru\\\":\\\"{s}\\\",\\\"teruwm\\\":null}}", .{teru_path});
}

pub fn callSwapPane(self: *McpServer, params: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    const pane_id = tools.extractNestedJsonInt(params, "pane_id") orelse
        return tools.jsonRpcError(buf, id, -32602, "Missing pane_id");
    const direction = tools.extractNestedJsonString(params, "direction") orelse "next";
    return toolSwapPane(self, pane_id, direction, buf, id);
}
pub fn callMovePane(self: *McpServer, params: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    const pane_id = tools.extractNestedJsonInt(params, "pane_id") orelse
        return tools.jsonRpcError(buf, id, -32602, "Missing pane_id");
    const workspace = tools.extractNestedJsonInt(params, "workspace") orelse
        return tools.jsonRpcError(buf, id, -32602, "Missing workspace");
    if (workspace > 9) return tools.jsonRpcError(buf, id, -32602, "Workspace must be 0-9");
    return toolMovePane(self, pane_id, @intCast(workspace), buf, id);
}

// ── Tool implementations ───────────────────────────────────────

/// Focus a pane by id: make its workspace active and select it. Returns false
/// if no pane has that id. Shared by swap/move (which act on the active pane).
fn focusPaneById(self: *McpServer, pane_id: u64) bool {
    for (&self.multiplexer.layout_engine.workspaces, 0..) |*ws, ws_idx| {
        for (ws.node_ids.items, 0..) |node_id, node_idx| {
            if (node_id == pane_id) {
                ws.active_index = node_idx;
                ws.active_node = pane_id; // tree-mode getActiveNodeId() uses active_node
                self.multiplexer.active_workspace = @intCast(ws_idx);
                return true;
            }
        }
    }
    return false;
}

fn toolSwapPane(self: *McpServer, pane_id: u64, direction: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    if (!focusPaneById(self, pane_id))
        return tools.jsonRpcError(buf, id, -32602, "Pane not found");
    if (std.mem.eql(u8, direction, "prev"))
        self.multiplexer.swapPanePrev()
    else
        self.multiplexer.swapPaneNext();
    return okText(buf, id, "ok", .{});
}

fn toolMovePane(self: *McpServer, pane_id: u64, workspace: u8, buf: []u8, id: ?[]const u8) []const u8 {
    if (!focusPaneById(self, pane_id))
        return tools.jsonRpcError(buf, id, -32602, "Pane not found");
    if (!self.multiplexer.movePaneToWorkspace(workspace))
        return tools.jsonRpcError(buf, id, -32602, "Move failed");
    return okText(buf, id, "ok", .{});
}

fn toolListPanes(self: *McpServer, buf: []u8, id: ?[]const u8) []const u8 {
    const id_str = id orelse "null";
    var pos: usize = 0;

    // Build JSON array of panes
    const prefix = std.fmt.bufPrint(buf[pos..], "{s}{s}", .{
        "{\"jsonrpc\":\"2.0\",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"[",
        "",
    }) catch return tools.jsonRpcError(buf, id, -32603, "Internal error");
    pos += prefix.len;

    for (self.multiplexer.panes.items, 0..) |*pane, i| {
        if (i > 0) {
            if (pos < buf.len) {
                buf[pos] = ',';
                pos += 1;
            }
        }
        // Find process name from graph (escape for JSON safety)
        const proc_name = findPaneName(self, pane.id);
        var proc_esc: [256]u8 = undefined;
        const proc_safe = tools.jsonEscapeString(proc_name, &proc_esc);
        const status = if (pane.isAlive()) "running" else "exited";
        const workspace = findPaneWorkspace(self, pane.id);

        const entry = std.fmt.bufPrint(buf[pos..],
            \\{{\"id\":{d},\"workspace\":{d},\"name\":\"{s}\",\"status\":\"{s}\",\"rows\":{d},\"cols\":{d}}}
        , .{ pane.id, workspace, proc_safe, status, pane.grid.rows, pane.grid.cols }) catch break;
        pos += entry.len;
    }

    const suffix = std.fmt.bufPrint(buf[pos..], "]\"}}]}},\"id\":{s}}}", .{id_str}) catch
        return tools.jsonRpcError(buf, id, -32603, "Internal error");
    pos += suffix.len;

    return buf[0..pos];
}

/// Append `src` to `out[pos..]` as plain text, dropping VT escape sequences.
/// Scrollback stores each line as raw VT bytes — SGR colour runs included — so
/// copying them verbatim would put control bytes in a response documented as
/// text. Returns the new write position; stops cleanly when `out` fills.
fn appendPlainText(out: []u8, pos: usize, src: []const u8) usize {
    var p = pos;
    var i: usize = 0;
    while (i < src.len and p < out.len) {
        const c = src[i];
        if (c == 0x1b) {
            i += 1;
            if (i >= src.len) break;
            switch (src[i]) {
                // CSI: parameter bytes until a final byte in 0x40..0x7E.
                '[' => {
                    i += 1;
                    while (i < src.len and (src[i] < 0x40 or src[i] > 0x7e)) i += 1;
                    if (i < src.len) i += 1;
                },
                // OSC: runs to BEL or ST (ESC \).
                ']' => {
                    i += 1;
                    while (i < src.len) {
                        if (src[i] == 0x07) {
                            i += 1;
                            break;
                        }
                        if (src[i] == 0x1b and i + 1 < src.len and src[i + 1] == '\\') {
                            i += 2;
                            break;
                        }
                        i += 1;
                    }
                },
                // Any other two-byte escape.
                else => i += 1,
            }
            continue;
        }
        if (c >= 0x20 and c < 0x7f) {
            out[p] = c;
            p += 1;
        }
        i += 1;
    }
    return p;
}

fn toolReadOutput(self: *McpServer, pane_id: u64, lines: u32, buf: []u8, id: ?[]const u8) []const u8 {

    const pane = self.multiplexer.getPaneById(pane_id) orelse
        return tools.jsonRpcError(buf, id, -32602, "Pane not found");

    // Extract text from grid rows (bottom N lines, walking upward)
    var text_buf: [32768]u8 = undefined;
    var text_pos: usize = 0;

    const grid = &pane.grid;
    const total_rows: u32 = grid.rows;

    // Anything beyond the visible grid comes from scrollback. The tool is
    // documented as reading "the last N lines of scrollback", but until 0.14.1
    // it only ever walked the grid — so `{"lines":500}` against a pane holding
    // 10 000 lines of build output answered with the ~24 on-screen rows and
    // reported success. The default of 50 already exceeds a typical grid, so
    // essentially every call under-delivered.
    const from_grid: u32 = @min(lines, total_rows);
    if (grid.scrollback) |sb| {
        const have: u32 = @intCast(@min(sb.lineCount(), @as(usize, std.math.maxInt(u32))));
        const want: u32 = @min(lines - from_grid, have);
        // getLineByOffset counts back from the newest, so walk down to 0 to
        // emit oldest-first and keep the transcript in reading order.
        var k: u32 = want;
        while (k > 0) {
            k -= 1;
            const vt = sb.getLineByOffset(k) orelse continue;
            text_pos = appendPlainText(&text_buf, text_pos, vt);
            if (text_pos < text_buf.len) {
                text_buf[text_pos] = '\n';
                text_pos += 1;
            }
        }
    }

    const start_row: u32 = total_rows - from_grid;

    var row: u32 = start_row;
    while (row < total_rows) : (row += 1) {
        // Extract line text. line_end tracks the position after the last
        // printable cell so trailing spaces get trimmed (text_pos = line_end
        // below). It MUST start at this row's start (text_pos), not 0 — a row
        // with no printable cells would otherwise rewind text_pos to 0 and
        // silently discard every row extracted so far.
        var line_end: usize = text_pos;
        for (0..grid.cols) |col| {
            const cell = grid.cellAtConst(@intCast(row), @intCast(col));
            const cp = cell.char;
            if (cp >= 32 and cp < 127) {
                if (text_pos < text_buf.len) {
                    text_buf[text_pos] = @intCast(cp);
                    text_pos += 1;
                    line_end = text_pos;
                }
            } else if (cp == 0 or cp == ' ') {
                if (text_pos < text_buf.len) {
                    text_buf[text_pos] = ' ';
                    text_pos += 1;
                }
            }
        }
        // Trim trailing spaces on this line
        text_pos = line_end;
        // Add newline
        if (text_pos < text_buf.len and row + 1 < total_rows) {
            text_buf[text_pos] = '\n';
            text_pos += 1;
        }
    }

    // JSON-escape the text and build response
    var escaped_buf: [max_response - 256]u8 = undefined;
    const escaped = tools.jsonEscapeString(text_buf[0..text_pos], &escaped_buf);

    return okText(buf, id, "{s}", .{escaped});
}

fn toolGetGraph(self: *McpServer, buf: []u8, id: ?[]const u8) []const u8 {
    const id_str = id orelse "null";
    var pos: usize = 0;

    const prefix = "{\"jsonrpc\":\"2.0\",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"nodes\\\":[";
    if (pos + prefix.len > buf.len) return tools.jsonRpcError(buf, id, -32603, "Internal error");
    @memcpy(buf[pos..][0..prefix.len], prefix);
    pos += prefix.len;

    var it = self.graph.nodes.iterator();
    var first = true;
    while (it.next()) |entry| {
        const node = entry.value_ptr;
        if (!first) {
            if (pos < buf.len) {
                buf[pos] = ',';
                pos += 1;
            }
        }
        first = false;

        const kind_str = @tagName(node.kind);
        const state_str = @tagName(node.state);
        var name_esc: [256]u8 = undefined;
        const name_safe = tools.jsonEscapeString(node.name, &name_esc);

        const entry_json = std.fmt.bufPrint(buf[pos..],
            \\{{\"id\":{d},\"name\":\"{s}\",\"kind\":\"{s}\",\"state\":\"{s}\"
        , .{ node.id, name_safe, kind_str, state_str }) catch break;
        pos += entry_json.len;

        // Optional fields
        if (node.pid) |pid| {
            const pid_json = std.fmt.bufPrint(buf[pos..], ",\\\"pid\\\":{d}", .{pid}) catch break;
            pos += pid_json.len;
        }
        if (node.parent) |parent| {
            const parent_json = std.fmt.bufPrint(buf[pos..], ",\\\"parent\\\":{d}", .{parent}) catch break;
            pos += parent_json.len;
        }
        if (node.exit_code) |ec| {
            const ec_json = std.fmt.bufPrint(buf[pos..], ",\\\"exit_code\\\":{d}", .{ec}) catch break;
            pos += ec_json.len;
        }

        const workspace_json = std.fmt.bufPrint(buf[pos..], ",\\\"workspace\\\":{d}}}", .{node.workspace}) catch break;
        pos += workspace_json.len;
    }

    const suffix_str = "]}\"}]},\"id\":";
    if (pos + suffix_str.len + id_str.len + 1 > buf.len) return tools.jsonRpcError(buf, id, -32603, "Internal error");
    @memcpy(buf[pos..][0..suffix_str.len], suffix_str);
    pos += suffix_str.len;
    @memcpy(buf[pos..][0..id_str.len], id_str);
    pos += id_str.len;
    buf[pos] = '}';
    pos += 1;

    return buf[0..pos];
}

fn toolSendInput(self: *McpServer, pane_id: u64, text: []const u8, buf: []u8, id: ?[]const u8) []const u8 {

    const pane = self.multiplexer.getPaneById(pane_id) orelse
        return tools.jsonRpcError(buf, id, -32602, "Pane not found");

    // Unescape JSON string sequences before writing to PTY. Unescaping only
    // shrinks (or keeps) length, so text.len <= buffer means it fits. Reject
    // over-long input explicitly instead of silently truncating it.
    var unesc: [4096]u8 = undefined;
    if (text.len > unesc.len)
        return tools.jsonRpcError(buf, id, -32602, "text too long (max 4096 bytes per call)");
    const unesc_text = tools.unescapeJson(text, &unesc);

    _ = pane.ptyWrite(unesc_text) catch
        return tools.jsonRpcError(buf, id, -32603, "Write failed");

    return okText(buf, id, "ok", .{});
}

fn toolCreatePane(self: *McpServer, workspace: u8, horizontal: bool, command: ?[]const u8, cwd_param: ?[]const u8, buf: []u8, id: ?[]const u8) []const u8 {

    // Resolve CWD: explicit param > active pane's CWD > inherit
    var cwd_buf: [512]u8 = undefined;
    const cwd: ?[]const u8 = if (cwd_param) |c| c else blk: {
        // Read active pane's CWD from /proc/<pid>/cwd
        if (self.multiplexer.getActivePane()) |pane| {
            if (pane.childPid()) |pid| {
                if (builtin.os.tag == .windows) break :blk null;
                var path_z: [64:0]u8 = undefined;
                const proc_path = std.fmt.bufPrint(&path_z, "/proc/{d}/cwd", .{pid}) catch break :blk null;
                path_z[proc_path.len] = 0;
                const rc = std.c.readlink(@ptrCast(&path_z), &cwd_buf, cwd_buf.len);
                if (rc > 0) {
                    break :blk cwd_buf[0..@intCast(rc)];
                }
            }
        }
        break :blk null;
    };

    // Save current workspace, switch, spawn, restore
    const prev_workspace = self.multiplexer.active_workspace;
    if (workspace != prev_workspace) {
        self.multiplexer.switchWorkspace(workspace);
    }

    // spawnPaneWithCommand handles both custom commands and CWD.
    // When command is null, pass the default shell explicitly.
    const shell = command orelse compat.getenv("SHELL") orelse "/bin/sh";
    const pane_id = self.multiplexer.spawnPaneWithCommand(24, 80, shell, cwd) catch
        return tools.jsonRpcError(buf, id, -32603, "Spawn failed");

    // Add to split tree if active
    const ws = &self.multiplexer.layout_engine.workspaces[workspace];
    const dir: @import("../tiling/LayoutEngine.zig").SplitDirection = if (horizontal) .horizontal else .vertical;
    ws.addNodeSplit(self.multiplexer.allocator, pane_id, dir) catch {};

    // Register in graph — non-fatal: pane works without graph tracking
    if (self.multiplexer.getPaneById(pane_id)) |pane| {
        _ = self.graph.spawn(.{
            .name = "shell",
            .kind = .shell,
            .pid = pane.childPid(),
            .workspace = workspace,
        }) catch {};
    }

    // Resize all PTYs to match new layout
    if (self.screen_width > 0) {
        self.multiplexer.resizePanePtys(self.screen_width, self.screen_height, self.cell_width, self.cell_height, self.padding, self.status_bar_h);
    }

    // Restore workspace
    if (workspace != prev_workspace) {
        self.multiplexer.switchWorkspace(prev_workspace);
    }

    // Push a pane_created event to any agent subscribed via teru_subscribe_events
    // (no-op when nobody's subscribed). Mirrors teruwm's event vocabulary.
    self.emitEventKind("pane_created", ",\"pane_id\":{d},\"workspace\":{d}", .{ pane_id, workspace });

    return okText(buf, id, "{d}", .{pane_id});
}

fn toolBroadcast(self: *McpServer, workspace: u8, text: []const u8, buf: []u8, id: ?[]const u8) []const u8 {

    // Unescape exactly as toolSendInput does. Without this the two tools
    // disagree on what a JSON string means: `{"text":"make test\n"}` executed
    // via teru_send_input but typed a literal backslash-n via broadcast, so the
    // command sat unrun on every prompt while the reply said it was sent.
    var unesc: [4096]u8 = undefined;
    if (text.len > unesc.len)
        return tools.jsonRpcError(buf, id, -32602, "text too long (max 4096 bytes per call)");
    const unesc_text = tools.unescapeJson(text, &unesc);

    // Get pane IDs in the workspace from the layout engine
    const ws = &self.multiplexer.layout_engine.workspaces[workspace];
    var sent: u32 = 0;
    var failed: u32 = 0;

    for (ws.node_ids.items) |node_id| {
        if (self.multiplexer.getPaneById(node_id)) |pane| {
            // Best-effort: a pane mid-teardown can legitimately reject input.
            // Keep going, but surface the count so a silent drop is visible.
            _ = pane.ptyWrite(unesc_text) catch {
                failed += 1;
                continue;
            };
            sent += 1;
        }
    }

    return okText(buf, id, "sent to {d} panes, {d} failed", .{sent, failed});
}

fn toolSendKeys(self: *McpServer, pane_id: u64, params_body: []const u8, buf: []u8, id: ?[]const u8) []const u8 {

    const pane = self.multiplexer.getPaneById(pane_id) orelse
        return tools.jsonRpcError(buf, id, -32602, "Pane not found");

    const app_cursor = pane.vt.app_cursor_keys;

    // Find the "keys" array in the arguments
    const keys_json = extractNestedJsonArray(params_body, "keys") orelse
        return tools.jsonRpcError(buf, id, -32602, "Missing keys array");

    // Iterate over string elements in the JSON array
    var sent: u32 = 0;
    var skipped: u32 = 0;
    var iter = JsonArrayIterator.init(keys_json);
    while (iter.next()) |key_name| {
        const seq = resolveKey(key_name, app_cursor);
        // resolveKey returns "" for unrecognized names (a deliberate security
        // guard). Don't count those as sent — report them so the caller can
        // tell a typo'd key name from a delivered one.
        if (seq.len == 0) {
            skipped += 1;
            continue;
        }
        _ = pane.ptyWrite(seq) catch continue;
        sent += 1;
    }

    return okText(buf, id, "sent {d} keys, {d} skipped", .{sent, skipped});
}

fn toolGetState(self: *McpServer, pane_id: u64, buf: []u8, id: ?[]const u8) []const u8 {

    const pane = self.multiplexer.getPaneById(pane_id) orelse
        return tools.jsonRpcError(buf, id, -32602, "Pane not found");

    const grid = &pane.grid;
    const vt = &pane.vt;

    // JSON-escape the title
    var title_escaped_buf: [512]u8 = undefined;
    const title_escaped = tools.jsonEscapeString(vt.title[0..vt.title_len], &title_escaped_buf);

    // Build inner JSON in temp buffer, then escape for embedding in text field
    var inner_buf: [2048]u8 = undefined;
    const inner_json = std.fmt.bufPrint(&inner_buf,
        \\{{"cursor_row":{d},"cursor_col":{d},"cursor_visible":{s},"rows":{d},"cols":{d},"alt_screen":{s},"bracketed_paste":{s},"app_cursor_keys":{s},"title":"{s}","scroll_top":{d},"scroll_bottom":{d}}}
    , .{
        grid.cursor_row,
        grid.cursor_col,
        if (vt.cursor_visible) "true" else "false",
        grid.rows,
        grid.cols,
        if (vt.alt_screen) "true" else "false",
        if (vt.bracketed_paste) "true" else "false",
        if (vt.app_cursor_keys) "true" else "false",
        title_escaped,
        grid.scroll_top,
        grid.scroll_bottom,
    }) catch
        return tools.jsonRpcError(buf, id, -32603, "Internal error");

    // Escape for embedding inside JSON "text" string value
    var escaped_buf: [4096]u8 = undefined;
    const escaped = tools.jsonEscapeString(inner_json, &escaped_buf);

    return okText(buf, id, "{s}", .{escaped});
}

fn toolFocusPane(self: *McpServer, pane_id: u64, buf: []u8, id: ?[]const u8) []const u8 {

    // Search all workspaces for the pane
    for (&self.multiplexer.layout_engine.workspaces, 0..) |*ws, ws_idx| {
        for (ws.node_ids.items, 0..) |node_id, node_idx| {
            if (node_id == pane_id) {
                ws.active_index = node_idx;
                ws.active_node = pane_id; // tree-mode getActiveNodeId() uses active_node
                self.multiplexer.active_workspace = @intCast(ws_idx);
                self.emitEventKind("focus_changed", ",\"pane_id\":{d}", .{pane_id});
                return okText(buf, id, "ok", .{});
            }
        }
    }

    return tools.jsonRpcError(buf, id, -32602, "Pane not found");
}

fn toolClosePane(self: *McpServer, pane_id: u64, buf: []u8, id: ?[]const u8) []const u8 {

    // Verify pane exists before closing
    if (self.multiplexer.getPaneById(pane_id) == null)
        return tools.jsonRpcError(buf, id, -32602, "Pane not found");

    self.multiplexer.closePane(pane_id);
    self.emitEventKind("pane_closed", ",\"pane_id\":{d}", .{pane_id});

    return okText(buf, id, "ok", .{});
}

fn toolSwitchWorkspace(self: *McpServer, workspace: u8, buf: []u8, id: ?[]const u8) []const u8 {

    if (workspace > 9)
        return tools.jsonRpcError(buf, id, -32602, "Workspace must be 0-9");

    const old_ws = self.multiplexer.active_workspace;
    self.multiplexer.switchWorkspace(workspace);
    self.emitEventKind("workspace_switched", ",\"from\":{d},\"to\":{d}", .{ old_ws, workspace });

    return okText(buf, id, "ok", .{});
}

fn toolSetLayout(self: *McpServer, workspace: u8, layout_str: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    const LayoutEngine = @import("../tiling/LayoutEngine.zig");

    if (workspace > 9)
        return tools.jsonRpcError(buf, id, -32602, "Workspace must be 0-9");

    const layout: LayoutEngine.Layout = LayoutEngine.parseLayout(layout_str) orelse
        return tools.jsonRpcError(buf, id, -32602, "Unknown layout");

    const ws = &self.multiplexer.layout_engine.workspaces[workspace];
    ws.layout = layout;
    // Clear split tree so the flat layout algorithm takes effect.
    // Panes remain in ws.node_ids (the flat list) which all layouts use.
    ws.split_root = null;
    ws.split_node_count = 0;
    // Sync active_node to flat list active
    if (ws.node_ids.items.len > 0) {
        ws.active_node = null;
    }

    // Resize PTYs to match new layout
    if (self.screen_width > 0 and self.cell_width > 0) {
        self.multiplexer.resizePanePtys(self.screen_width, self.screen_height, self.cell_width, self.cell_height, self.padding, self.status_bar_h);
    }
    // Mark panes dirty for redraw
    for (self.multiplexer.panes.items) |*pane| pane.grid.dirty = true;

    return okText(buf, id, "ok", .{});
}

/// A value teru_set_config may write as `key = value`. A CR or LF would add
/// lines of its own (a hook_on_* command, past the key allowlist). '#' is
/// fine: the parser treats it as a comment only at the start of a line, and
/// colors are written `#rrggbb`.
fn isSafeConfigValue(value: []const u8) bool {
    if (value.len == 0 or value.len > 200) return false;
    for (value) |c| {
        if (c < 0x20 or c == 0x7F) return false;
    }
    return true;
}

fn toolSetConfig(_: *McpServer, key: []const u8, value: []const u8, buf: []u8, id: ?[]const u8) []const u8 {

    // Validate key is a known config option
    const valid_keys = [_][]const u8{
        "font_size", "padding", "opacity", "theme", "cursor_shape", "cursor_blink",
        "scroll_speed", "bold_is_bright", "bell", "copy_on_select", "bg", "fg",
        "cursor_color", "selection_bg", "border_active", "border_inactive",
        "attention_color", "scrollback_lines", "mouse_hide_when_typing",
        "show_status_bar", "alt_workspace_switch",
    };
    var is_valid = false;
    for (valid_keys) |vk| {
        if (std.mem.eql(u8, key, vk)) {
            is_valid = true;
            break;
        }
    }
    if (!is_valid)
        return tools.jsonRpcError(buf, id, -32602, "Unknown config key");
    if (!isSafeConfigValue(value))
        return tools.jsonRpcError(buf, id, -32602, "Invalid config value");

    // Read existing config, update or append the key
    const home = compat.getenv("HOME") orelse
        return tools.jsonRpcError(buf, id, -32603, "HOME not set");

    var path_buf: [512:0]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/.config/teru/teru.conf", .{home}) catch
        return tools.jsonRpcError(buf, id, -32603, "Path too long");
    path_buf[path.len] = 0;

    // Build the new line: "key = value\n"
    var line_buf: [256]u8 = undefined;
    const new_line = std.fmt.bufPrint(&line_buf, "{s} = {s}\n", .{ key, value }) catch
        return tools.jsonRpcError(buf, id, -32603, "Value too long");

    // Read existing file content. One byte more than we can edit, so a file
    // that does not fit is refused instead of renamed over the original
    // truncated, possibly mid-line.
    const max_config: usize = 16384;
    var file_buf: [max_config + 1]u8 = undefined;
    var file_len: usize = 0;
    {
        const f = std.c.fopen(@ptrCast(path_buf[0..path.len :0]), "r");
        if (f != null) {
            file_len = std.c.fread(&file_buf, 1, file_buf.len, f.?);
            _ = std.c.fclose(f.?);
        }
    }
    if (file_len > max_config)
        return tools.jsonRpcError(buf, id, -32603, "teru.conf is larger than 16 KiB; edit it by hand");

    // Write to temp file then rename — atomic replacement prevents config
    // loss if the process crashes mid-write (fopen("w") truncates first).
    {
        var tmp_buf: [512:0]u8 = undefined;
        const tmp_path = std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{path}) catch
            return tools.jsonRpcError(buf, id, -32603, "Path too long");
        tmp_buf[tmp_path.len] = 0;

        const f = std.c.fopen(@ptrCast(tmp_buf[0..tmp_path.len :0]), "w");
        if (f == null)
            return tools.jsonRpcError(buf, id, -32603, "Cannot write config file");

        var replaced = false;
        var pos: usize = 0;
        while (pos < file_len) {
            // Find end of current line
            const line_end = std.mem.findScalar(u8, file_buf[pos..file_len], '\n') orelse (file_len - pos);
            const line = file_buf[pos .. pos + line_end];

            // Check if this line starts with our key
            if (tools.lineMatchesKey(line, key)) {
                _ = std.c.fwrite(new_line.ptr, 1, new_line.len, f.?);
                replaced = true;
            } else {
                _ = std.c.fwrite(file_buf[pos..].ptr, 1, line_end, f.?);
                _ = std.c.fwrite("\n", 1, 1, f.?);
            }
            pos += line_end + 1;
        }

        if (!replaced) {
            _ = std.c.fwrite(new_line.ptr, 1, new_line.len, f.?);
        }
        _ = std.c.fclose(f.?);

        // Atomically replace the old config with the new one
        _ = std.c.rename(@ptrCast(tmp_buf[0..tmp_path.len :0]), @ptrCast(path_buf[0..path.len :0]));
    }

    var key_esc: [128]u8 = undefined;
    var val_esc: [256]u8 = undefined;
    return okText(buf, id, "set {s} = {s}", .{tools.jsonEscapeString(key, &key_esc), tools.jsonEscapeString(value, &val_esc)});
}

fn toolGetConfig(self: *McpServer, buf: []u8, id: ?[]const u8) []const u8 {
    const id_str = id orelse "null";
    const mux = self.multiplexer;
    const ws = &mux.layout_engine.workspaces[mux.active_workspace];

    // Build JSON snapshot of current live config values
    return std.fmt.bufPrint(buf,
        \\{{"jsonrpc":"2.0","result":{{"content":[{{"type":"text","text":"{{\"active_workspace\":{d},\"layout\":\"{s}\",\"master_ratio\":{d},\"pane_count\":{d},\"screen_width\":{d},\"screen_height\":{d},\"cell_width\":{d},\"cell_height\":{d},\"padding\":{d}}}"}}]}},"id":{s}}}
    , .{
        mux.active_workspace,
        @tagName(ws.layout),
        // Same guard as daemon.sendStateSync: a NaN or out-of-range ratio
        // would make @intFromFloat abort ReleaseSafe builds.
        @as(u32, if (std.math.isNan(ws.master_ratio)) 50 else @intFromFloat(std.math.clamp(ws.master_ratio, 0.0, 1.0) * 100.0)),
        mux.panes.items.len,
        self.screen_width,
        self.screen_height,
        self.cell_width,
        self.cell_height,
        self.padding,
        id_str,
    }) catch
        tools.jsonRpcError(buf, id, -32603, "Internal error");
}

fn toolSessionSave(self: *McpServer, name: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    const SessionConfig = @import("../config/SessionDef.zig");

    // Generate .tsess content from live state
    const content = SessionConfig.saveFromLive(self.allocator, self.multiplexer, self.graph) catch
        return tools.jsonRpcError(buf, id, -32603, "Failed to snapshot session");
    defer self.allocator.free(content);

    // Build path: ~/.config/teru/sessions/NAME.tsess
    const path = SessionConfig.getSessionPath(self.allocator, name) catch
        return tools.jsonRpcError(buf, id, -32603, "Failed to build session path");
    defer self.allocator.free(path);

    // Write to file (using C fopen/fwrite since we don't have io here)
    var path_z: [512:0]u8 = undefined;
    if (path.len >= path_z.len) return tools.jsonRpcError(buf, id, -32603, "Path too long");
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;

    // Ensure parent directory exists
    tools.ensureParentDirC(path);

    const f = std.c.fopen(@ptrCast(path_z[0..path.len :0]), "w");
    if (f == null) return tools.jsonRpcError(buf, id, -32603, "Cannot write session file");
    _ = std.c.fwrite(content.ptr, 1, content.len, f.?);
    _ = std.c.fclose(f.?);

    // JSON-escape the path for the response
    var escaped_path: [1024]u8 = undefined;
    const epath = tools.jsonEscapeString(path, &escaped_path);

    return okText(buf, id, "saved to {s}", .{epath});
}

fn toolSessionRestore(self: *McpServer, name: []const u8, buf: []u8, id: ?[]const u8) []const u8 {
    const SessionConfig = @import("../config/SessionDef.zig");

    // Build path and read file
    const path = SessionConfig.getSessionPath(self.allocator, name) catch
        return tools.jsonRpcError(buf, id, -32603, "Failed to build session path");
    defer self.allocator.free(path);

    // Read file using C fopen/fread
    var path_z: [512:0]u8 = undefined;
    if (path.len >= path_z.len) return tools.jsonRpcError(buf, id, -32603, "Path too long");
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;

    var file_buf: [SessionConfig.max_file_size]u8 = undefined;
    var file_len: usize = 0;
    {
        const f = std.c.fopen(@ptrCast(path_z[0..path.len :0]), "r");
        if (f == null) return tools.jsonRpcError(buf, id, -32602, "Session file not found");
        file_len = std.c.fread(&file_buf, 1, file_buf.len, f.?);
        _ = std.c.fclose(f.?);
    }

    if (file_len == 0) return tools.jsonRpcError(buf, id, -32602, "Session file empty");

    // Parse
    var def = SessionConfig.parse(self.allocator, file_buf[0..file_len]) catch
        return tools.jsonRpcError(buf, id, -32603, "Failed to parse session file");
    defer def.deinit();

    // Restore — determine default rows/cols from active pane or fallback
    var rows: u16 = 24;
    var cols: u16 = 80;
    if (self.multiplexer.getActivePane()) |pane| {
        rows = pane.grid.rows;
        cols = pane.grid.cols;
    }

    SessionConfig.restore(&def, self.multiplexer, self.graph, rows, cols);

    // Resize PTYs after restore
    if (self.screen_width > 0 and self.cell_width > 0) {
        // Resize all workspaces that have panes
        const prev_ws = self.multiplexer.active_workspace;
        for (0..SessionConfig.max_workspaces) |wi| {
            const ws = &self.multiplexer.layout_engine.workspaces[wi];
            if (ws.node_ids.items.len > 0) {
                self.multiplexer.switchWorkspace(@intCast(wi));
                self.multiplexer.resizePanePtys(self.screen_width, self.screen_height, self.cell_width, self.cell_height, self.padding, self.status_bar_h);
            }
        }
        self.multiplexer.switchWorkspace(prev_ws);
    }

    // Mark all panes dirty
    for (self.multiplexer.panes.items) |*pane| pane.grid.dirty = true;

    return okText(buf, id, "restored session {s} ({d} workspaces)", .{name, def.workspace_count});
}

fn toolScreenshot(self: *McpServer, path: []const u8, buf: []u8, id: ?[]const u8) []const u8 {

    const r = self.renderer orelse
        return tools.jsonRpcError(buf, id, -32603, "No renderer (TTY mode has no framebuffer)");

    // Render the active workspace into the framebuffer FIRST so the snapshot
    // reflects CURRENT state. Without this we dump whatever the frame loop last
    // painted — stale after any MCP-driven change (move/spawn/layout), and
    // frozen entirely for a window that isn't receiving frame callbacks.
    // Mirrors teruwm_screenshot_pane's render-on-demand.
    switch (r.*) {
        .cpu => |*cpu| self.multiplexer.renderAll(
            cpu,
            cpu.width,
            cpu.height,
            cpu.cell_width,
            cpu.cell_height,
            self.status_bar_h,
        ),
        .tty => {},
    }

    const pixels = r.getFramebuffer() orelse
        return tools.jsonRpcError(buf, id, -32603, "No framebuffer available");

    const width: u32 = switch (r.*) {
        .cpu => |cpu| cpu.width,
        .tty => return tools.jsonRpcError(buf, id, -32603, "No framebuffer in TTY mode"),
    };
    const height: u32 = switch (r.*) {
        .cpu => |cpu| cpu.height,
        .tty => return tools.jsonRpcError(buf, id, -32603, "No framebuffer in TTY mode"),
    };

    // Reject path traversal in user-supplied screenshot path
    if (!compat.isSafeScreenshotPath(path))
        return tools.jsonRpcError(buf, id, -32602, "Invalid path (must be under /tmp or $HOME)");

    // Null-terminate path for C fopen
    var path_z: [512:0]u8 = undefined;
    if (path.len >= path_z.len) return tools.jsonRpcError(buf, id, -32602, "Path too long");
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;

    png.write(self.allocator, @ptrCast(path_z[0..path.len :0]), pixels, width, height) catch |err| {
        return switch (err) {
            error.FileOpenFailed => tools.jsonRpcError(buf, id, -32603, "Failed to open output file"),
            error.OutOfMemory => tools.jsonRpcError(buf, id, -32603, "Out of memory"),
        };
    };

    return okText(buf, id, "screenshot saved to {s} ({d}x{d})", .{path, width, height});
}

/// Ensure parent directory exists using C mkdir.

fn toolScroll(self: *McpServer, pane_id: u64, direction: []const u8, lines: u32, buf: []u8, id: ?[]const u8) []const u8 {
    const pane = self.multiplexer.getPaneById(pane_id) orelse
        return tools.jsonRpcError(buf, id, -32602, "Pane not found");

    if (std.mem.eql(u8, direction, "up")) {
        const max_offset: u32 = if (pane.grid.scrollback) |sb|
            @as(u32, @intCast(sb.lineCount()))
        else
            0;
        // Widen before the add: both are u32 and a large `lines` (the schema
        // permits any int) overflows u32 before @min clamps it. u64 holds it.
        pane.scroll_offset = @intCast(@min(@as(u64, pane.scroll_offset) + lines, max_offset));
    } else if (std.mem.eql(u8, direction, "down")) {
        pane.scroll_offset -|= lines;
    } else if (std.mem.eql(u8, direction, "bottom")) {
        pane.scroll_offset = 0;
    } else {
        return tools.jsonRpcError(buf, id, -32602, "direction must be up/down/bottom");
    }

    pane.grid.dirty = true;

    return okText(buf, id, "scroll_offset={d}", .{pane.scroll_offset});
}

fn toolWaitFor(self: *McpServer, pane_id: u64, pattern: []const u8, lines: u32, buf: []u8, id: ?[]const u8) []const u8 {
    const pane = self.multiplexer.getPaneById(pane_id) orelse
        return tools.jsonRpcError(buf, id, -32602, "Pane not found");

    const grid = &pane.grid;

    // Non-blocking: a single scan, then return immediately. The tool schema
    // documents this as non-blocking; the agent polls/retries. The old
    // 10×50ms sleep loop blocked the single-threaded event loop — render,
    // keyboard/mouse, PTY reads, all MCP/hook polling — for up to 500ms on
    // one call (violates the project's "never block the loop" rule).
    //
    // No PTY read here either: the event loop drains PTYs before it polls
    // MCP, and in the session daemon a read here consumed output that was
    // never relayed to the attached client.
    {
        const cells = grid.cells; // grid is never modified by scroll — always real content
        const check_rows = @min(lines, grid.rows);
        const start_row = grid.rows - check_rows;

        var row: u16 = start_row;
        while (row < grid.rows) : (row += 1) {
            var line_buf: [512]u8 = undefined;
            var col: u16 = 0;
            var len: usize = 0;
            while (col < grid.cols and len < line_buf.len) : (col += 1) {
                const cell_idx = @as(usize, row) * @as(usize, grid.cols) + col;
                const ch = if (cell_idx < cells.len) cells[cell_idx].char else @as(u21, ' ');
                if (ch < 128) {
                    line_buf[len] = @intCast(ch);
                    len += 1;
                }
            }
            while (len > 0 and line_buf[len - 1] == ' ') len -= 1;

            if (len > 0 and std.mem.find(u8, line_buf[0..len], pattern) != null) {
            // Found — return the matching line
            // JSON-escape the line content
            var escaped: [1024]u8 = undefined;
            var elen: usize = 0;
            for (line_buf[0..len]) |c| {
                if (elen + 2 > escaped.len) break;
                if (c == '"' or c == '\\') {
                    escaped[elen] = '\\';
                    elen += 1;
                }
                escaped[elen] = c;
                elen += 1;
            }
            return okText(buf, id, "{{\\\"matched\\\":true,\\\"line\\\":\\\"{s}\\\"}}", .{escaped[0..elen]});
            }
        }

    }

    return okText(buf, id, "{{\\\"matched\\\":false}}", .{});
}

// ── Key mapping for teru_send_keys ────────────────────────────

const KeyMapping = struct {
    name: []const u8,
    /// Normal mode sequence
    seq: []const u8,
    /// App cursor mode sequence (null = same as normal)
    app_seq: ?[]const u8 = null,
};

const key_mappings = [_]KeyMapping{
    .{ .name = "enter", .seq = "\r" },
    .{ .name = "tab", .seq = "\t" },
    .{ .name = "escape", .seq = "\x1b" },
    .{ .name = "backspace", .seq = "\x7f" },
    .{ .name = "delete", .seq = "\x1b[3~" },
    .{ .name = "up", .seq = "\x1b[A", .app_seq = "\x1bOA" },
    .{ .name = "down", .seq = "\x1b[B", .app_seq = "\x1bOB" },
    .{ .name = "right", .seq = "\x1b[C", .app_seq = "\x1bOC" },
    .{ .name = "left", .seq = "\x1b[D", .app_seq = "\x1bOD" },
    .{ .name = "home", .seq = "\x1b[H" },
    .{ .name = "end", .seq = "\x1b[F" },
    .{ .name = "pageup", .seq = "\x1b[5~" },
    .{ .name = "pagedown", .seq = "\x1b[6~" },
    .{ .name = "insert", .seq = "\x1b[2~" },
    .{ .name = "f1", .seq = "\x1bOP" },
    .{ .name = "f2", .seq = "\x1bOQ" },
    .{ .name = "f3", .seq = "\x1bOR" },
    .{ .name = "f4", .seq = "\x1bOS" },
    .{ .name = "f5", .seq = "\x1b[15~" },
    .{ .name = "f6", .seq = "\x1b[17~" },
    .{ .name = "f7", .seq = "\x1b[18~" },
    .{ .name = "f8", .seq = "\x1b[19~" },
    .{ .name = "f9", .seq = "\x1b[20~" },
    .{ .name = "f10", .seq = "\x1b[21~" },
    .{ .name = "f11", .seq = "\x1b[23~" },
    .{ .name = "f12", .seq = "\x1b[24~" },
};

/// Resolve a key name to its escape sequence.
/// Handles named keys, ctrl+letter combinations, and literal pass-through.
fn resolveKey(name: []const u8, app_cursor: bool) []const u8 {
    // Check named key mappings
    for (&key_mappings) |*km| {
        if (std.mem.eql(u8, name, km.name)) {
            if (app_cursor) {
                return km.app_seq orelse km.seq;
            }
            return km.seq;
        }
    }

    // Check ctrl+letter pattern
    if (name.len >= 6 and std.mem.eql(u8, name[0..5], "ctrl+")) {
        const letter = name[5];
        if (letter >= 'a' and letter <= 'z') {
            return &ctrl_byte_table[letter - 'a'];
        }
    }

    // Unrecognized key names are unsafe to pass through as literal
    // bytes — they could inject control sequences or shell commands
    // into the PTY. Return empty to silently ignore.
    return "";
}

/// Comptime table: ctrl_byte_table['a'-'a'] = 0x01, ..., ctrl_byte_table['z'-'a'] = 0x1a
const ctrl_byte_table = blk: {
    var table: [26][1]u8 = undefined;
    for (0..26) |i| {
        table[i] = .{@intCast(i + 1)};
    }
    break :blk table;
};

// ── JSON array helpers ────────────────────────────────────────

/// Extract the raw content of a JSON array value for a given key within "arguments".
/// Returns the slice between [ and ] (exclusive of brackets).
fn extractNestedJsonArray(json: []const u8, key: []const u8) ?[]const u8 {
    var needle_buf: [64]u8 = undefined;
    const needle = std.fmt.bufPrint(&needle_buf, "\"{s}\":", .{key}) catch return null;

    // Search in "arguments" first, then top-level. Absolute needle position: add
    // search_start ONLY to the relative in-arguments find, not the already-
    // absolute top-level fallback (the old `search_start + key_pos` double-added
    // on the fallback, mislocating a top-level array before an arguments block).
    const search_start = if (std.mem.find(u8, json, "\"arguments\"")) |ap| ap else 0;
    const after_key = (if (std.mem.find(u8, json[search_start..], needle)) |r|
        search_start + r
    else
        std.mem.find(u8, json, needle) orelse return null) + needle.len;

    var i = after_key;
    while (i < json.len and (json[i] == ' ' or json[i] == '\t')) : (i += 1) {}

    if (i >= json.len or json[i] != '[') return null;
    i += 1; // skip '['

    const start = i;
    // Find matching ']' (handles nested brackets)
    var depth: u32 = 1;
    while (i < json.len and depth > 0) : (i += 1) {
        switch (json[i]) {
            '[' => depth += 1,
            ']' => depth -= 1,
            '"' => {
                // Skip string contents
                i += 1;
                while (i < json.len and json[i] != '"') : (i += 1) {
                    if (json[i] == '\\') i += 1;
                }
            },
            else => {},
        }
    }
    if (depth != 0) return null;
    // i is now one past the closing ']'
    return json[start .. i - 1];
}

/// Iterator over string elements in a JSON array body (content between [ and ]).
const JsonArrayIterator = struct {
    data: []const u8,
    pos: usize = 0,

    fn init(data: []const u8) JsonArrayIterator {
        return .{ .data = data };
    }

    fn next(self: *JsonArrayIterator) ?[]const u8 {
        // Skip to next opening quote
        while (self.pos < self.data.len and self.data[self.pos] != '"') : (self.pos += 1) {}
        if (self.pos >= self.data.len) return null;
        self.pos += 1; // skip opening quote

        const start = self.pos;
        while (self.pos < self.data.len and self.data[self.pos] != '"') : (self.pos += 1) {
            if (self.data[self.pos] == '\\') self.pos += 1;
        }
        if (self.pos >= self.data.len) return null;

        const result = self.data[start..self.pos];
        self.pos += 1; // skip closing quote
        return result;
    }
};

// ── Helpers ────────────────────────────────────────────────────

fn findPaneName(self: *McpServer, pane_id: u64) []const u8 {
    // Search graph for a node associated with this pane
    // Heuristic: look for nodes whose children or pid might match
    var it = self.graph.nodes.iterator();
    while (it.next()) |entry| {
        const node = entry.value_ptr;
        // Match by checking if pane_id correlates to node_id
        // Since pane IDs and node IDs are both auto-incrementing from 1,
        // they often correspond. Use node_id == pane_id as heuristic.
        if (node.id == pane_id) return node.name;
    }
    return "shell";
}

fn findPaneWorkspace(self: *McpServer, pane_id: u64) u8 {
    // Check which workspace this pane belongs to via layout engine
    for (self.multiplexer.layout_engine.workspaces, 0..) |ws, i| {
        for (ws.node_ids.items) |node_id| {
            if (node_id == pane_id) return @intCast(i);
        }
    }
    return self.multiplexer.active_workspace;
}

// ── Minimal JSON parsing (no library) ──────────────────────────

fn extractJsonId(json: []const u8) ?[]const u8 {
    // Extract the "id" field value (could be number or string)
    const needle = "\"id\":";
    const pos = std.mem.find(u8, json, needle) orelse return null;
    const after = pos + needle.len;

    var i = after;
    while (i < json.len and (json[i] == ' ' or json[i] == '\t')) : (i += 1) {}

    if (i >= json.len) return null;

    if (json[i] == '"') {
        // String id
        i += 1;
        const start = i;
        while (i < json.len and json[i] != '"') : (i += 1) {}
        if (i >= json.len) return null;
        // Return with quotes for JSON embedding
        return json[start - 1 .. i + 1];
    } else if (json[i] == 'n') {
        // null
        return "null";
    } else {
        // Numeric id
        const start = i;
        while (i < json.len and json[i] >= '0' and json[i] <= '9') : (i += 1) {}
        if (i == start) return null;
        return json[start..i];
    }
}




// ── Tests ──────────────────────────────────────────────────────

const t = std.testing;

test "extractJsonString basic" {
    const json = "{\"method\":\"tools/list\",\"id\":1}";
    const method = tools.extractJsonString(json, "method");
    try t.expect(method != null);
    try t.expectEqualStrings("tools/list", method.?);
}

test "extractJsonString with spaces" {
    const json = "{\"method\": \"tools/call\", \"id\": 2}";
    const method = tools.extractJsonString(json, "method");
    try t.expect(method != null);
    try t.expectEqualStrings("tools/call", method.?);
}

test "extractJsonString missing key" {
    const json = "{\"method\":\"tools/list\"}";
    try t.expectEqual(@as(?[]const u8, null), tools.extractJsonString(json, "missing"));
}

test "extractJsonId numeric" {
    const json = "{\"jsonrpc\":\"2.0\",\"method\":\"tools/list\",\"id\":42}";
    const id = extractJsonId(json);
    try t.expect(id != null);
    try t.expectEqualStrings("42", id.?);
}

test "extractJsonId null" {
    const json = "{\"jsonrpc\":\"2.0\",\"method\":\"tools/list\",\"id\":null}";
    const id = extractJsonId(json);
    try t.expect(id != null);
    try t.expectEqualStrings("null", id.?);
}

test "extractNestedJsonInt" {
    const json = "{\"params\":{\"name\":\"teru_read_output\",\"arguments\":{\"pane_id\":3,\"lines\":20}}}";
    const pane_id = tools.extractNestedJsonInt(json, "pane_id");
    try t.expect(pane_id != null);
    try t.expectEqual(@as(u64, 3), pane_id.?);

    const lines = tools.extractNestedJsonInt(json, "lines");
    try t.expect(lines != null);
    try t.expectEqual(@as(u64, 20), lines.?);
}

test "extractNestedJsonString" {
    const json = "{\"params\":{\"name\":\"teru_send_input\",\"arguments\":{\"pane_id\":1,\"text\":\"hello\"}}}";
    const text = tools.extractNestedJsonString(json, "text");
    try t.expect(text != null);
    try t.expectEqualStrings("hello", text.?);

    // "name" is absent from the arguments object — it must NOT leak the
    // envelope's own tool-name field ("teru_send_input"); an absent arg is
    // null so the tool reports it missing (see McpTools.extractNestedJsonString).
    try t.expect(tools.extractNestedJsonString(json, "name") == null);

    // A real "name" argument resolves to the argument value, not the tool name.
    const with_name = "{\"params\":{\"name\":\"teru_session_save\",\"arguments\":{\"name\":\"mysession\"}}}";
    const sess = tools.extractNestedJsonString(with_name, "name");
    try t.expect(sess != null);
    try t.expectEqualStrings("mysession", sess.?);
}

test "jsonEscapeString" {
    var buf: [256]u8 = undefined;

    const result1 = tools.jsonEscapeString("hello world", &buf);
    try t.expectEqualStrings("hello world", result1);

    const result2 = tools.jsonEscapeString("line1\nline2", &buf);
    try t.expectEqualStrings("line1\\nline2", result2);

    const result3 = tools.jsonEscapeString("a\"b\\c", &buf);
    try t.expectEqualStrings("a\\\"b\\\\c", result3);
}

test "jsonRpcError" {
    var buf: [512]u8 = undefined;
    const result = tools.jsonRpcError(&buf, "1", -32601, "Method not found");
    try t.expect(std.mem.find(u8, result, "-32601") != null);
    try t.expect(std.mem.find(u8, result, "Method not found") != null);
    try t.expect(std.mem.find(u8, result, "\"id\":1") != null);
}

test "initialize method returns valid JSON via framework" {
    var buf: [max_response]u8 = undefined;
    const req = "{\"jsonrpc\":\"2.0\",\"method\":\"initialize\",\"id\":1}";
    const result = F.dispatch(undefined, req, &buf, &McpServer.framework_config);
    try t.expect(std.mem.find(u8, result, "protocolVersion") != null);
    try t.expect(std.mem.find(u8, result, "teru") != null);
    try t.expect(std.mem.find(u8, result, "\"id\":1") != null);
}

test "resolveKey named keys" {
    try t.expectEqualStrings("\r", resolveKey("enter", false));
    try t.expectEqualStrings("\t", resolveKey("tab", false));
    try t.expectEqualStrings("\x1b", resolveKey("escape", false));
    try t.expectEqualStrings("\x7f", resolveKey("backspace", false));
    try t.expectEqualStrings("\x1b[3~", resolveKey("delete", false));
    try t.expectEqualStrings("\x1b[H", resolveKey("home", false));
    try t.expectEqualStrings("\x1b[F", resolveKey("end", false));
    try t.expectEqualStrings("\x1b[5~", resolveKey("pageup", false));
    try t.expectEqualStrings("\x1b[6~", resolveKey("pagedown", false));
    try t.expectEqualStrings("\x1b[2~", resolveKey("insert", false));
}

test "resolveKey arrow keys normal vs app cursor" {
    // Normal mode
    try t.expectEqualStrings("\x1b[A", resolveKey("up", false));
    try t.expectEqualStrings("\x1b[B", resolveKey("down", false));
    try t.expectEqualStrings("\x1b[C", resolveKey("right", false));
    try t.expectEqualStrings("\x1b[D", resolveKey("left", false));

    // App cursor mode
    try t.expectEqualStrings("\x1bOA", resolveKey("up", true));
    try t.expectEqualStrings("\x1bOB", resolveKey("down", true));
    try t.expectEqualStrings("\x1bOC", resolveKey("right", true));
    try t.expectEqualStrings("\x1bOD", resolveKey("left", true));
}

test "resolveKey function keys" {
    try t.expectEqualStrings("\x1bOP", resolveKey("f1", false));
    try t.expectEqualStrings("\x1bOQ", resolveKey("f2", false));
    try t.expectEqualStrings("\x1bOR", resolveKey("f3", false));
    try t.expectEqualStrings("\x1bOS", resolveKey("f4", false));
    try t.expectEqualStrings("\x1b[15~", resolveKey("f5", false));
    try t.expectEqualStrings("\x1b[17~", resolveKey("f6", false));
    try t.expectEqualStrings("\x1b[18~", resolveKey("f7", false));
    try t.expectEqualStrings("\x1b[19~", resolveKey("f8", false));
    try t.expectEqualStrings("\x1b[20~", resolveKey("f9", false));
    try t.expectEqualStrings("\x1b[21~", resolveKey("f10", false));
    try t.expectEqualStrings("\x1b[23~", resolveKey("f11", false));
    try t.expectEqualStrings("\x1b[24~", resolveKey("f12", false));
}

test "resolveKey ctrl+letter" {
    try t.expectEqualStrings("\x01", resolveKey("ctrl+a", false));
    try t.expectEqualStrings("\x03", resolveKey("ctrl+c", false));
    try t.expectEqualStrings("\x04", resolveKey("ctrl+d", false));
    try t.expectEqualStrings("\x0c", resolveKey("ctrl+l", false));
    try t.expectEqualStrings("\x1a", resolveKey("ctrl+z", false));
}

test "resolveKey rejects unknown names" {
    // Unrecognised key names must NOT pass through as literal bytes —
    // they could inject control sequences or shell commands into the
    // PTY. resolveKey returns an empty slice; the caller treats this
    // as "no input to write".
    try t.expectEqualStrings("", resolveKey("hello", false));
    try t.expectEqualStrings("", resolveKey("x", false));
}

test "extractNestedJsonArray" {
    const json = "{\"params\":{\"name\":\"teru_send_keys\",\"arguments\":{\"pane_id\":1,\"keys\":[\"ctrl+c\",\"enter\"]}}}";
    const arr = extractNestedJsonArray(json, "keys");
    try t.expect(arr != null);
    try t.expectEqualStrings("\"ctrl+c\",\"enter\"", arr.?);
}

test "extractNestedJsonArray empty" {
    const json = "{\"params\":{\"name\":\"test\",\"arguments\":{\"keys\":[]}}}";
    const arr = extractNestedJsonArray(json, "keys");
    try t.expect(arr != null);
    try t.expectEqualStrings("", arr.?);
}

test "JsonArrayIterator" {
    const data = "\"ctrl+c\",\"enter\",\"up\"";
    var iter = JsonArrayIterator.init(data);

    const k1 = iter.next();
    try t.expect(k1 != null);
    try t.expectEqualStrings("ctrl+c", k1.?);

    const k2 = iter.next();
    try t.expect(k2 != null);
    try t.expectEqualStrings("enter", k2.?);

    const k3 = iter.next();
    try t.expect(k3 != null);
    try t.expectEqualStrings("up", k3.?);

    try t.expectEqual(@as(?[]const u8, null), iter.next());
}

test "JsonArrayIterator empty" {
    var iter = JsonArrayIterator.init("");
    try t.expectEqual(@as(?[]const u8, null), iter.next());
}

test "jsonEscapeString quotes and backslash" {
    var buf: [256]u8 = undefined;
    const result = tools.jsonEscapeString("hello \"world\"", &buf);
    try t.expectEqualStrings("hello \\\"world\\\"", result);

    const result2 = tools.jsonEscapeString("path\\to\\file", &buf);
    try t.expectEqualStrings("path\\\\to\\\\file", result2);

    const result3 = tools.jsonEscapeString("{\"key\":\"val\"}", &buf);
    try t.expectEqualStrings("{\\\"key\\\":\\\"val\\\"}", result3);
}

test "appendPlainText strips VT escapes from scrollback lines" {
    var out: [128]u8 = undefined;

    // Scrollback stores raw per-line VT bytes, so an SGR colour run must not
    // reach a response documented as text.
    const n1 = appendPlainText(&out, 0, "\x1b[0m\x1b[31merror:\x1b[0m build failed");
    try t.expectEqualStrings("error: build failed", out[0..n1]);

    // OSC terminated by BEL and by ST (ESC backslash).
    const n2 = appendPlainText(&out, 0, "\x1b]0;title\x07after");
    try t.expectEqualStrings("after", out[0..n2]);
    const n3 = appendPlainText(&out, 0, "\x1b]0;title\x1b\\after");
    try t.expectEqualStrings("after", out[0..n3]);

    // Plain text is untouched, and appending continues from `pos`.
    const n4 = appendPlainText(&out, 0, "plain");
    const n5 = appendPlainText(&out, n4, "-more");
    try t.expectEqualStrings("plain-more", out[0..n5]);
}

test "appendPlainText never overruns a full buffer" {
    var tiny: [4]u8 = undefined;
    const n = appendPlainText(&tiny, 0, "abcdefghij");
    try t.expectEqual(@as(usize, 4), n);
    try t.expectEqualStrings("abcd", tiny[0..n]);

    // Already full: nothing is written, position is unchanged.
    try t.expectEqual(@as(usize, 4), appendPlainText(&tiny, 4, "xyz"));

    // A truncated escape at the very end must not read past the input.
    var out: [16]u8 = undefined;
    try t.expectEqual(@as(usize, 0), appendPlainText(&out, 0, "\x1b"));
    try t.expectEqual(@as(usize, 0), appendPlainText(&out, 0, "\x1b[31"));
}

test "isSafeConfigValue rejects line breaks" {
    try std.testing.expect(isSafeConfigValue("14"));
    try std.testing.expect(isSafeConfigValue("miozu dark"));
    try std.testing.expect(!isSafeConfigValue("x\nhook_on_spawn = sh -c id"));
    try std.testing.expect(!isSafeConfigValue("x\rhook_on_spawn = id"));
    try std.testing.expect(isSafeConfigValue("#ff0000"));
    try std.testing.expect(!isSafeConfigValue(""));
}
