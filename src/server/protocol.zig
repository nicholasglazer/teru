//! Daemon/client wire protocol for teru session persistence.
//!
//! Simple message framing over Unix domain sockets. Each message is a
//! 5-byte header (tag + length) followed by a variable-length payload.
//! All I/O uses raw C read/write — no std.Io (daemon may not have a window).

const std = @import("std");
const compat = @import("../compat.zig");
const builtin = @import("builtin");
const posix = std.posix;

/// Message types for daemon <-> client communication.
pub const Tag = enum(u8) {
    /// Client -> daemon: keyboard/input bytes for a pane.
    /// Payload: 8-byte pane_id (LE) + input bytes.
    input = 0,
    /// Daemon -> client: raw PTY output bytes from a pane.
    /// Payload: 8-byte pane_id (LE) + output bytes.
    output = 1,
    /// Client -> daemon: terminal window size changed.
    /// Payload: 4 bytes (u16 rows + u16 cols LE).
    resize = 2,
    /// Client -> daemon: graceful disconnect.
    detach = 3,
    /// Daemon -> client: full pane state on attach.
    /// Payload: JSON with panes, workspaces, layouts.
    state_sync = 4,
    /// Daemon -> client: pane created/closed event.
    /// Payload: 8-byte pane_id (LE) + 1-byte event (0=created, 1=closed).
    pane_event = 5,
    /// Client -> daemon: multiplexer command.
    /// Payload: 1-byte command + variable args.
    command = 6,
    /// Client -> daemon: send input to active pane (no pane_id prefix).
    /// Payload: raw input bytes.
    active_input = 7,
    /// Client -> daemon: request state sync.
    request_sync = 8,
    /// Daemon -> client: per-workspace display labels.
    /// Payload: [count:1] then count x [len:1][utf8 bytes]. A zero length
    /// means "no custom label" (render the digit). Sent alongside every
    /// state_sync. Additive tag: an older client's recv switch has no case
    /// for it and drops it, and an older daemon simply never sends it — so
    /// a mixed client/daemon pair degrades to unnamed workspaces, not to a
    /// desynced parse.
    workspace_names = 9,

    pub fn fromByte(b: u8) ?Tag {
        return switch (b) {
            0 => .input,
            1 => .output,
            2 => .resize,
            3 => .detach,
            4 => .state_sync,
            5 => .pane_event,
            6 => .command,
            7 => .active_input,
            8 => .request_sync,
            9 => .workspace_names,
            else => null,
        };
    }
};

/// Multiplexer commands sent from client to daemon.
pub const Command = enum(u8) {
    switch_workspace = 0,
    focus_next = 1,
    focus_prev = 2,
    split_vertical = 3,
    split_horizontal = 4,
    close_pane = 5,
    cycle_layout = 6,
    zoom_toggle = 7,
    swap_next = 8,
    swap_prev = 9,
    focus_master = 10,
    set_master = 11,
    // Absolute focus: payload[1..9] = 8-byte LE pane_id to focus. Lets a mouse
    // click target a pane directly instead of walking focus_next/prev from a
    // possibly-stale client index (which wrapped → wrong pane).
    focus_pane = 12,
    // Master-area resize (Alt+H / Alt+L). Without a wire command for these,
    // handleAltKey fell through to .none and Alt+H/L leaked into the pane as
    // ESC+h / ESC+l, which readline/Claude read as Meta-h (kill-word) /
    // Meta-l (downcase) — silently mutilating typed input.
    resize_shrink = 13,
    resize_grow = 14,
    // Pane-management parity with teruwm/xmonad — flat-list ops the engine
    // already implements but that were never exposed over the wire.
    swap_master = 15, // swap focused <-> master (xmonad W.swapMaster)
    rotate_slaves_up = 16, // rotate the non-master region, focus stays put
    rotate_slaves_down = 17,
    master_count_inc = 18, // IncMasterN +1 (panes in the master area)
    master_count_dec = 19, // IncMasterN -1
    move_to_workspace = 20, // payload[1] = target ws (move the focused pane)
    reset_layout = 21, // back to master_stack, master_count = 1
    // Set a workspace's display label (status-bar right-click rename).
    // payload[1] = ws index, payload[2..] = utf8 label (empty clears it back
    // to the digit). An older daemon's fromByte bound rejects 22, so a new
    // client renaming against an old daemon is a no-op rather than a
    // misparsed command.
    rename_workspace = 22,

    pub fn fromByte(b: u8) ?Command {
        return if (b <= 22) @enumFromInt(b) else null;
    }
};

/// Encode a pane_id-prefixed payload: 8-byte LE pane_id + data.
pub fn encodePanePayload(pane_id: u64, data: []const u8, buf: []u8) ?[]const u8 {
    if (data.len + 8 > buf.len) return null;
    std.mem.writeInt(u64, buf[0..8], pane_id, .little);
    if (data.len > 0) @memcpy(buf[8..][0..data.len], data);
    return buf[0 .. 8 + data.len];
}

/// Decode a pane_id-prefixed payload.
pub fn decodePanePayload(payload: []const u8) ?struct { pane_id: u64, data: []const u8 } {
    if (payload.len < 8) return null;
    const pane_id = std.mem.readInt(u64, payload[0..8], .little);
    return .{ .pane_id = pane_id, .data = payload[8..] };
}

/// Wire header: 1 byte tag + 4 bytes little-endian length.
pub const Header = extern struct {
    tag: Tag,
    len: u32 align(1),

    pub fn toBytes(self: Header) [header_size]u8 {
        var buf: [header_size]u8 = undefined;
        buf[0] = @intFromEnum(self.tag);
        const len_bytes = std.mem.toBytes(std.mem.nativeToLittle(u32, self.len));
        buf[1] = len_bytes[0];
        buf[2] = len_bytes[1];
        buf[3] = len_bytes[2];
        buf[4] = len_bytes[3];
        return buf;
    }

    pub fn fromBytes(bytes: [header_size]u8) ?Header {
        const tag = Tag.fromByte(bytes[0]) orelse return null;
        const len = std.mem.littleToNative(u32, std.mem.bytesToValue(u32, bytes[1..5]));
        return .{ .tag = tag, .len = len };
    }
};

pub const header_size: usize = 5;
pub const max_payload: usize = 65536;

/// Send a framed message over a file descriptor.
/// Uses raw C write — suitable for sockets and pipes.
pub fn sendMessage(fd: compat.fd_t, tag: Tag, payload: []const u8) bool {
    if (payload.len > max_payload) return false;
    const hdr = Header{ .tag = tag, .len = @intCast(payload.len) };
    const hdr_bytes = hdr.toBytes();
    if (!writeAll(fd, &hdr_bytes)) return false;
    if (payload.len > 0) {
        if (!writeAll(fd, payload)) return false;
    }
    return true;
}

/// Receive a framed message from a file descriptor (non-blocking).
/// Returns the payload slice within `payload_buf`, or null on EAGAIN/EOF/error.
pub fn recvMessage(fd: compat.fd_t, header_out: *Header, payload_buf: []u8) ?[]const u8 {
    var hdr_bytes: [header_size]u8 = undefined;
    // Complete the 5-byte header. A single read() can return a PARTIAL header
    // when it spans AF_UNIX segments (the two writeAll calls in sendMessage, or
    // the kernel, can split it). Abandoning those bytes desyncs the wire exactly
    // like a partial body would — the next call reads mid-header bytes as a fresh
    // header. EAGAIN with ZERO bytes = nothing pending yet → null; once the first
    // byte is in we're committed and wait (bounded) for the rest.
    {
        var got: usize = 0;
        while (got < header_size) {
            const rc = compat.fdRead(fd, hdr_bytes[got..].ptr, header_size - got);
            if (rc > 0) {
                got += @intCast(rc);
                continue;
            }
            if (rc == 0) return null; // EOF (nothing pending, or mid-header)
            switch (compat.fdErrno(rc)) {
                .INTR => continue,
                .AGAIN => {
                    if (got == 0) return null; // idle non-blocking socket — no frame
                    if (builtin.os.tag == .windows) return null;
                    var pfd = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
                    const pr = posix.poll(&pfd, 2000) catch return null;
                    if (pr == 0) return null; // stalled mid-header → treat peer as dead
                    continue;
                },
                else => return null,
            }
        }
    }

    const hdr = Header.fromBytes(hdr_bytes) orelse return null;
    header_out.* = hdr;

    if (hdr.len == 0) return payload_buf[0..0];
    if (hdr.len > payload_buf.len) return null; // payload too large

    // Once the header is consumed we are committed to this frame. On a
    // non-blocking socket the body may not have fully arrived yet — a 64 KB
    // grid-sync frame routinely spans multiple AF_UNIX segments, and the two
    // writeAll() calls in sendMessage (header, then payload) can land in
    // separate reads. Treating EAGAIN as fatal here would discard the header
    // plus any partial body and permanently desync the stream (the next call
    // reads mid-body bytes as a fresh header). Wait (bounded) for readability
    // and finish the body instead.
    const payload_len: usize = hdr.len;
    var total: usize = 0;
    while (total < payload_len) {
        const rc = compat.fdRead(fd, payload_buf[total..].ptr, payload_len - total);
        if (rc > 0) {
            total += @intCast(rc);
            continue;
        }
        if (rc == 0) return null; // EOF mid-frame
        switch (compat.fdErrno(rc)) {
            .AGAIN, .INTR => {
                // Body not fully here yet — block until the fd is readable
                // again rather than abandoning a half-read frame. The 2s cap
                // is a dead-peer guard (a stalled local socket is broken).
                // POSIX-only readability wait. posix.pollfd is `ws2_32.pollfd`
                // (absent) on Windows and the AF_UNIX daemon wire protocol is
                // POSIX-only, so comptime-exclude the poll there.
                if (builtin.os.tag == .windows) return null;
                var pfd = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
                const pr = posix.poll(&pfd, 2000) catch return null;
                if (pr == 0) return null; // timed out — peer stalled mid-frame
            },
            else => return null, // real error
        }
    }

    return payload_buf[0..payload_len];
}

/// Encode a resize payload: u16 rows + u16 cols as 4 little-endian bytes.
pub fn encodeResize(rows: u16, cols: u16) [4]u8 {
    var buf: [4]u8 = undefined;
    const r = std.mem.toBytes(std.mem.nativeToLittle(u16, rows));
    const c = std.mem.toBytes(std.mem.nativeToLittle(u16, cols));
    buf[0] = r[0];
    buf[1] = r[1];
    buf[2] = c[0];
    buf[3] = c[1];
    return buf;
}

/// Decode a resize payload.
/// Upper bound on a client-requested terminal dimension. No real terminal is
/// thousands of cells across, and letting a dimension approach u16 max both
/// invites coordinate-arithmetic overflow (cursor_col + 1, tab stops, the DSR
/// report) and sizes the replay-snapshot buffer at gigabytes. The daemon must
/// be uncrashable by client input, so a hostile or buggy resize is clamped
/// here, at the one point every resize decode passes through.
pub const max_dimension: u16 = 10_000;

pub fn decodeResize(payload: []const u8) ?struct { rows: u16, cols: u16 } {
    if (payload.len < 4) return null;
    const rows = std.mem.littleToNative(u16, std.mem.bytesToValue(u16, payload[0..2]));
    const cols = std.mem.littleToNative(u16, std.mem.bytesToValue(u16, payload[2..4]));
    return .{ .rows = @min(rows, max_dimension), .cols = @min(cols, max_dimension) };
}

// ── Internal helpers ──────────────────────────────────────────────

/// Write all bytes to fd. Resumes across EAGAIN/EINTR so a frame is delivered
/// as a UNIT. Returns false only on a real error or a dead/stalled peer.
///
/// The client_fd is non-blocking; under SSH backpressure the socket send buffer
/// fills and write() returns EAGAIN mid-frame. The old code returned false here,
/// which permanently DESYNCED the wire: if the 5-byte header had gone out but
/// the payload had not, the peer read the next bytes as a fresh header and every
/// pane corrupted (the garble-under-load symptom). Now we wait for the socket to
/// drain and finish the frame; a bounded poll keeps a dead peer from wedging the
/// single-threaded daemon forever.
fn writeAll(fd: compat.fd_t, data: []const u8) bool {
    const POLLOUT: i16 = 0x004;
    var written: usize = 0;
    while (written < data.len) {
        const rc = compat.fdWrite(fd, data[written..].ptr, data.len - written);
        if (rc > 0) {
            written += @intCast(rc);
            continue;
        }
        if (rc == 0) return false;
        switch (compat.fdErrno(rc)) {
            .INTR => continue,
            .AGAIN => {
                // POSIX-only writability wait (see recvMessage note above).
                if (builtin.os.tag == .windows) return false;
                var pfd = [1]posix.pollfd{.{ .fd = fd, .events = POLLOUT, .revents = 0 }};
                const pr = posix.poll(&pfd, 5000) catch return false;
                if (pr == 0) return false; // 5s with no drain → peer is gone
                continue;
            },
            else => return false,
        }
    }
    return true;
}

// ── Tests ─────────────────────────────────────────────────────────

test "Header: round-trip toBytes/fromBytes" {
    const hdr = Header{ .tag = .input, .len = 42 };
    const bytes = hdr.toBytes();
    const decoded = Header.fromBytes(bytes).?;
    try std.testing.expectEqual(Tag.input, decoded.tag);
    try std.testing.expectEqual(@as(u32, 42), decoded.len);
}

test "Header: all tags round-trip" {
    const tags = [_]Tag{ .input, .output, .resize, .detach, .state_sync, .pane_event, .command, .active_input, .request_sync, .workspace_names };
    for (tags) |tag| {
        const hdr = Header{ .tag = tag, .len = 100 };
        const bytes = hdr.toBytes();
        const decoded = Header.fromBytes(bytes).?;
        try std.testing.expectEqual(tag, decoded.tag);
    }
}

test "Header: invalid tag byte returns null" {
    var bytes = [_]u8{ 0xFF, 0, 0, 0, 0 };
    try std.testing.expect(Header.fromBytes(bytes) == null);
    bytes[0] = 99;
    try std.testing.expect(Header.fromBytes(bytes) == null);
}

test "encodeResize/decodeResize round-trip" {
    const encoded = encodeResize(24, 80);
    const decoded = decodeResize(&encoded).?;
    try std.testing.expectEqual(@as(u16, 24), decoded.rows);
    try std.testing.expectEqual(@as(u16, 80), decoded.cols);
}

test "encodeResize/decodeResize: large values" {
    const encoded = encodeResize(500, 200);
    const decoded = decodeResize(&encoded).?;
    try std.testing.expectEqual(@as(u16, 500), decoded.rows);
    try std.testing.expectEqual(@as(u16, 200), decoded.cols);
}

test "decodeResize: too short payload returns null" {
    const buf = [_]u8{ 1, 2, 3 };
    try std.testing.expect(decodeResize(&buf) == null);
}

test "Tag.fromByte: valid and invalid" {
    try std.testing.expectEqual(Tag.input, Tag.fromByte(0).?);
    try std.testing.expectEqual(Tag.output, Tag.fromByte(1).?);
    try std.testing.expectEqual(Tag.command, Tag.fromByte(6).?);
    try std.testing.expectEqual(Tag.active_input, Tag.fromByte(7).?);
    try std.testing.expectEqual(Tag.request_sync, Tag.fromByte(8).?);
    try std.testing.expectEqual(Tag.workspace_names, Tag.fromByte(9).?);
    try std.testing.expect(Tag.fromByte(10) == null);
    try std.testing.expect(Tag.fromByte(255) == null);
}

test "Header: zero-length payload" {
    const hdr = Header{ .tag = .detach, .len = 0 };
    const bytes = hdr.toBytes();
    const decoded = Header.fromBytes(bytes).?;
    try std.testing.expectEqual(Tag.detach, decoded.tag);
    try std.testing.expectEqual(@as(u32, 0), decoded.len);
}

test "sendMessage/recvMessage: round-trip via socketpair" {
    // Create a Unix socketpair for testing
    var fds: [2]compat.fd_t = undefined;
    const rc = std.c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds);
    if (rc != 0) return; // skip if socketpair not available

    defer _ = compat.closeFd(fds[0]);
    defer _ = compat.closeFd(fds[1]);

    // Send a message on fds[0]
    const payload = "hello daemon";
    const ok = sendMessage(fds[0], .input, payload);
    try std.testing.expect(ok);

    // Receive on fds[1]
    var hdr: Header = undefined;
    var buf: [max_payload]u8 = undefined;
    const received = recvMessage(fds[1], &hdr, &buf);
    try std.testing.expect(received != null);
    try std.testing.expectEqual(Tag.input, hdr.tag);
    try std.testing.expectEqualStrings(payload, received.?);
}

test "sendMessage/recvMessage: resize message round-trip" {
    var fds: [2]compat.fd_t = undefined;
    const rc = std.c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds);
    if (rc != 0) return;

    defer _ = compat.closeFd(fds[0]);
    defer _ = compat.closeFd(fds[1]);

    const resize_payload = encodeResize(50, 132);
    const ok = sendMessage(fds[0], .resize, &resize_payload);
    try std.testing.expect(ok);

    var hdr: Header = undefined;
    var buf: [max_payload]u8 = undefined;
    const received = recvMessage(fds[1], &hdr, &buf);
    try std.testing.expect(received != null);
    try std.testing.expectEqual(Tag.resize, hdr.tag);

    const sz = decodeResize(received.?).?;
    try std.testing.expectEqual(@as(u16, 50), sz.rows);
    try std.testing.expectEqual(@as(u16, 132), sz.cols);
}

test "sendMessage: empty payload (detach)" {
    var fds: [2]compat.fd_t = undefined;
    const rc = std.c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds);
    if (rc != 0) return;

    defer _ = compat.closeFd(fds[0]);
    defer _ = compat.closeFd(fds[1]);

    const ok = sendMessage(fds[0], .detach, "");
    try std.testing.expect(ok);

    var hdr: Header = undefined;
    var buf: [max_payload]u8 = undefined;
    const received = recvMessage(fds[1], &hdr, &buf);
    try std.testing.expect(received != null);
    try std.testing.expectEqual(Tag.detach, hdr.tag);
    try std.testing.expectEqual(@as(usize, 0), received.?.len);
}

// ── Robustness tests ─────────────────────────────────────────────

test "recvMessage: partial header (1 byte)" {
    var fds: [2]compat.fd_t = undefined;
    const rc = std.c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds);
    if (rc != 0) return;

    defer _ = compat.closeFd(fds[0]);
    defer _ = compat.closeFd(fds[1]);

    // Write only 1 byte of a 5-byte header, then close sender so reader gets EOF.
    const one_byte = [_]u8{0};
    _ = compat.fdWrite(fds[0], &one_byte, 1);
    _ = compat.closeFd(fds[0]);

    // recvMessage should see a short read (1 != 5) and return null.
    var hdr: Header = undefined;
    var buf: [max_payload]u8 = undefined;
    try std.testing.expect(recvMessage(fds[1], &hdr, &buf) == null);
}

test "recvMessage: invalid tag byte" {
    var fds: [2]compat.fd_t = undefined;
    const rc = std.c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds);
    if (rc != 0) return;

    defer _ = compat.closeFd(fds[0]);
    defer _ = compat.closeFd(fds[1]);

    // Send a full 5-byte header with tag=255 (invalid).
    const bad_hdr = [_]u8{ 255, 0, 0, 0, 0 };
    try std.testing.expect(writeAll(fds[0], &bad_hdr));

    var hdr: Header = undefined;
    var buf: [max_payload]u8 = undefined;
    try std.testing.expect(recvMessage(fds[1], &hdr, &buf) == null);
}

test "recvMessage: payload larger than buffer" {
    var fds: [2]compat.fd_t = undefined;
    const rc = std.c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds);
    if (rc != 0) return;

    defer _ = compat.closeFd(fds[0]);
    defer _ = compat.closeFd(fds[1]);

    // Craft a header claiming len=100000, which exceeds the 65536-byte recv buffer.
    const hdr_obj = Header{ .tag = .output, .len = 100000 };
    const hdr_bytes = hdr_obj.toBytes();
    try std.testing.expect(writeAll(fds[0], &hdr_bytes));

    var hdr: Header = undefined;
    var buf: [max_payload]u8 = undefined;
    try std.testing.expect(recvMessage(fds[1], &hdr, &buf) == null);
}

test "recvMessage: zero-length payload" {
    var fds: [2]compat.fd_t = undefined;
    const rc = std.c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds);
    if (rc != 0) return;

    defer _ = compat.closeFd(fds[0]);
    defer _ = compat.closeFd(fds[1]);

    // Send a valid message with zero-length payload.
    try std.testing.expect(sendMessage(fds[0], .request_sync, ""));

    var hdr: Header = undefined;
    var buf: [max_payload]u8 = undefined;
    const received = recvMessage(fds[1], &hdr, &buf);
    try std.testing.expect(received != null);
    try std.testing.expectEqual(Tag.request_sync, hdr.tag);
    try std.testing.expectEqual(@as(usize, 0), received.?.len);
}

test "sendMessage: payload exceeds max_payload" {
    var fds: [2]compat.fd_t = undefined;
    const rc = std.c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds);
    if (rc != 0) return;

    defer _ = compat.closeFd(fds[0]);
    defer _ = compat.closeFd(fds[1]);

    // 70000 bytes exceeds max_payload (65536), sendMessage must return false.
    const oversized: [70000]u8 = @splat(0xAA);
    try std.testing.expect(!sendMessage(fds[0], .output, &oversized));
}

test "encodePanePayload/decodePanePayload: round-trip" {
    const pane_id: u64 = 0xDEAD_BEEF_CAFE_1234;
    const data = "terminal output bytes";
    var encode_buf: [256]u8 = undefined;

    const encoded = encodePanePayload(pane_id, data, &encode_buf).?;
    try std.testing.expectEqual(@as(usize, 8 + data.len), encoded.len);

    const decoded = decodePanePayload(encoded).?;
    try std.testing.expectEqual(pane_id, decoded.pane_id);
    try std.testing.expectEqualStrings(data, decoded.data);
}

test "decodePanePayload: too short" {
    // Anything shorter than 8 bytes must return null.
    const short7 = [_]u8{ 1, 2, 3, 4, 5, 6, 7 };
    try std.testing.expect(decodePanePayload(&short7) == null);

    const short0: []const u8 = &.{};
    try std.testing.expect(decodePanePayload(short0) == null);

    const short1 = [_]u8{0xFF};
    try std.testing.expect(decodePanePayload(&short1) == null);
}

test "Command.fromByte: valid and invalid" {
    // All values 0..11 are valid commands.
    try std.testing.expectEqual(Command.switch_workspace, Command.fromByte(0).?);
    try std.testing.expectEqual(Command.focus_next, Command.fromByte(1).?);
    try std.testing.expectEqual(Command.focus_prev, Command.fromByte(2).?);
    try std.testing.expectEqual(Command.split_vertical, Command.fromByte(3).?);
    try std.testing.expectEqual(Command.split_horizontal, Command.fromByte(4).?);
    try std.testing.expectEqual(Command.close_pane, Command.fromByte(5).?);
    try std.testing.expectEqual(Command.cycle_layout, Command.fromByte(6).?);
    try std.testing.expectEqual(Command.zoom_toggle, Command.fromByte(7).?);
    try std.testing.expectEqual(Command.swap_next, Command.fromByte(8).?);
    try std.testing.expectEqual(Command.swap_prev, Command.fromByte(9).?);
    try std.testing.expectEqual(Command.focus_master, Command.fromByte(10).?);
    try std.testing.expectEqual(Command.set_master, Command.fromByte(11).?);
    try std.testing.expectEqual(Command.focus_pane, Command.fromByte(12).?);
    try std.testing.expectEqual(Command.resize_shrink, Command.fromByte(13).?);
    try std.testing.expectEqual(Command.resize_grow, Command.fromByte(14).?);
    try std.testing.expectEqual(Command.swap_master, Command.fromByte(15).?);
    try std.testing.expectEqual(Command.rotate_slaves_up, Command.fromByte(16).?);
    try std.testing.expectEqual(Command.rotate_slaves_down, Command.fromByte(17).?);
    try std.testing.expectEqual(Command.master_count_inc, Command.fromByte(18).?);
    try std.testing.expectEqual(Command.master_count_dec, Command.fromByte(19).?);
    try std.testing.expectEqual(Command.move_to_workspace, Command.fromByte(20).?);
    try std.testing.expectEqual(Command.reset_layout, Command.fromByte(21).?);
    try std.testing.expectEqual(Command.rename_workspace, Command.fromByte(22).?);

    // 23+ must return null.
    try std.testing.expect(Command.fromByte(23) == null);
    try std.testing.expect(Command.fromByte(128) == null);
    try std.testing.expect(Command.fromByte(255) == null);
}

test "decodeResize clamps a hostile dimension to max_dimension" {
    // A client (or a buggy/hostile one) can put any u16 in a resize payload.
    // Left unclamped, cols=65535 propagates into grid coordinate arithmetic and
    // aborts the daemon. Clamp at the decode chokepoint.
    const huge = encodeResize(65535, 65535);
    const d = decodeResize(&huge).?;
    try std.testing.expectEqual(max_dimension, d.rows);
    try std.testing.expectEqual(max_dimension, d.cols);

    // Ordinary sizes pass through untouched.
    const normal = encodeResize(24, 80);
    const n = decodeResize(&normal).?;
    try std.testing.expectEqual(@as(u16, 24), n.rows);
    try std.testing.expectEqual(@as(u16, 80), n.cols);
}
