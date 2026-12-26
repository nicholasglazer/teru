const std = @import("std");
const Grid = @import("Grid.zig");

/// VT100/xterm escape sequence parser.
/// State machine that takes raw bytes and drives a Grid.
///
/// Supported sequences:
///   Cursor:   ESC[A/B/C/D (movement), ESC[H/f (position), ESC[s/u (save/restore), ESC 7/8
///   Erase:    ESC[J (display), ESC[K (line)
///   SGR:      ESC[0-8m (attrs), ESC[30-37/40-47m (basic), ESC[38;5;N/48;5;Nm (256),
///             ESC[38;2;R;G;B/48;2;R;G;Bm (truecolor)
///   Scroll:   ESC[S (up), ESC[T (down)
///   Mode:     ESC[?25h/l (cursor visibility), ESC[?1049h/l (alt screen)
///   OSC:      ESC]0;...BEL (set title)
///   Control:  CR, LF, BS, TAB, BEL
const VtParser = @This();

pub const MouseMode = enum {
    none, // no mouse reporting
    normal, // 1000: press + release
    button_event, // 1002: + motion while button held
    any_event, // 1003: + all motion
};

pub const State = enum {
    ground,
    escape, // saw ESC
    csi_entry, // saw ESC[
    csi_param, // collecting params
    csi_intermediate, // saw intermediate byte (0x20-0x2F)
    csi_ignore, // malformed CSI: consume up to its final byte, dispatch nothing
    osc_string, // saw ESC], collecting until BEL/ST
    dcs_passthrough, // saw ESC P, ignore until ST (ESC \)
    dcs_st_esc, // saw ESC inside DCS body — only ESC \\ terminates, anything else resumes DCS passthrough
    charset_g0, // saw ESC(, waiting for charset designator
    charset_g1, // saw ESC), waiting for charset designator
};

pub const MAX_PARAMS = 16;
pub const MAX_OSC_LEN = 256;

/// Largest clipboard text one OSC 52 write may carry, decoded.
///
/// This is the SAME limit the sender uses (`tui.zig::copySelectionOsc52`),
/// deliberately: OSC 52 is the only path a selection made inside a nested
/// `teru -n` over SSH has to the real clipboard, and a receiver that accepts
/// less than the sender emits loses the copy *silently* — no error reaches
/// either end, the clipboard simply keeps its previous contents. The old
/// 3 KB ceiling did exactly that to anything past ~12 lines of a wide pane.
pub const MAX_OSC52_TEXT = 48 * 1024;

/// OSC accumulation buffer — far larger than the 256B title cap because OSC 52
/// payloads carry a base64-encoded selection (4 chars per 3 bytes), plus the
/// `52;<targets>;` prefix. Sized so a full-size clipboard write can never
/// truncate here; every other OSC is orders of magnitude shorter.
///
/// This costs ~114 KB per pane alongside `clipboard_buf`. That is deliberate:
/// a pane already carries a multi-megabyte grid + scrollback, and the parser
/// may not allocate (see CLAUDE.md), so a fixed buffer is the only way to hold
/// a payload this size. Truncating instead would be free but wrong.
pub const MAX_OSC_BUF = ((MAX_OSC52_TEXT + 2) / 3) * 4 + 16;

state: State = .ground,
grid: *Grid,
allocator: std.mem.Allocator,

/// File descriptor for sending responses back to the PTY (DA1, DSR, etc.)
/// Set to the PTY master fd by the Pane after init. -1 = no responses.
response_fd: i32 = -1,

/// Optional callback for sending responses through IPC instead of fd.
/// When set, sendResponse() calls this instead of writing to response_fd.
/// Used by remote/daemon panes that need pane_id framing.
response_fn: ?*const fn (data: []const u8, ctx: ?*anyopaque) void = null,
response_ctx: ?*anyopaque = null,

/// CSI parameter accumulation
params: [MAX_PARAMS]u16 = @splat(0),
param_count: u8 = 0,
/// Per-param separator kind: param_sub[i] = true when param i was introduced
/// by a colon ':' (an ECMA-48 sub-parameter joined to the previous param),
/// false for ';' or the first param. Lets SGR tell `4:3` (curly underline,
/// one group) from `4;3` (underline + italic, two groups) and consume colon
/// sub-params of 38/48/58 instead of misreading them as standalone SGRs.
param_sub: [MAX_PARAMS]bool = @splat(false),
/// CSI prefix byte ('?', '>', '=', '<', or 0 for none)
csi_prefix: u8 = 0,
/// Intermediate byte (e.g., ' ', '!', '"', etc.)
intermediate: u8 = 0,

/// OSC string buffer. `osc_len` is u32, not u16: MAX_OSC_BUF is sized from
/// MAX_OSC52_TEXT and sits just past 64 KiB, so a u16 length would wrap.
osc_buf: [MAX_OSC_BUF]u8 = @splat(0),
osc_len: u32 = 0,

/// OSC 52 clipboard: a program (including a nested teru relaying a mouse
/// selection) asked to set the system clipboard. The parser decodes the
/// base64 here and raises `clipboard_changed`; the compositor consumes it and
/// writes the real Wayland clipboard, then clears the flag.
clipboard_buf: [MAX_OSC52_TEXT]u8 = @splat(0),
clipboard_len: u32 = 0,
clipboard_changed: bool = false,

/// Parsed title from OSC 0
title: [MAX_OSC_LEN]u8 = @splat(0),
title_len: u16 = 0,
title_changed: bool = false,

/// UTF-8 decoder state
utf8_buf: [4]u8 = undefined,
utf8_len: u8 = 0,
utf8_expected: u8 = 0,

/// Cursor visibility
cursor_visible: bool = true,

/// Alt screen active
alt_screen: bool = false,

/// Last printed character (for REP / ESC[b)
last_char: u21 = ' ',

/// Bracketed paste mode (ESC[?2004h/l)
bracketed_paste: bool = false,

/// Application cursor keys mode (ESC[?1h/l — DECCKM)
app_cursor_keys: bool = false,

/// Auto-wrap mode (ESC[?7h/l — DECAWM), on by default
auto_wrap: bool = true,

/// Mouse tracking modes (ESC[?1000h..1003h, ESC[?1006h)
mouse_tracking: MouseMode = .none,
mouse_sgr: bool = false, // SGR extended format (mode 1006)
/// Alternate scroll mode (ESC[?1007h): while the alt screen is active, the
/// terminal translates the wheel into cursor-key presses for apps that don't
/// track the mouse (less, man). When mouse tracking is on it takes precedence.
alt_scroll: bool = false,

/// G0 charset: false = ASCII (B), true = DEC Special Graphics (0)
g0_line_drawing: bool = false,

/// Synchronized output (ESC[?2026h/l) — when true, defer rendering until
/// the app sends ESC[?2026l. Prevents flickering during rapid screen updates.
sync_output: bool = false,

/// Set to true when the sync batch is closed (ESC[?2026l) while sync_output
/// was active. The compositor render path reads this to know the app intended
/// a flush even when the batch was immediately re-opened in the same PTY write.
/// Consumed and cleared by TerminalPane.renderIfDirty.
sync_flushed: bool = false,

/// Agent protocol: last OSC 9999 payload for external consumption
agent_event_buf: [512]u8 = undefined,
agent_event_len: usize = 0,
has_agent_event: bool = false,

/// Set by OSC 9998 (`ESC]9998;1 BEL` / `;0`): the program in this pane is a
/// NESTED teru that wants the outer teru to forward Alt+key to it (so the remote
/// multiplexer is driven with the same keys as the local one) instead of the
/// outer grabbing Alt for itself. Read by the windowed key dispatch.
nested_alt_forward: bool = false,


pub fn init(allocator: std.mem.Allocator, grid: *Grid) VtParser {
    return .{ .grid = grid, .allocator = allocator };
}

/// Send a response back to the PTY (for DA1, DSR, etc.).
/// ECHO is left enabled on the slave termios so the shell controls its own
/// echo. CSI dispatch guards against echoing responses back by only replying
/// to genuine queries (param_count==0), not to echoed response-like sequences.
fn sendResponse(self: *const VtParser, data: []const u8) void {
    if (@import("builtin").os.tag == .windows) return; // ConPTY handles DA1/DSR internally
    if (self.response_fn) |f| {
        f(data, self.response_ctx);
        return;
    }
    if (self.response_fd >= 0) {
        _ = std.c.write(self.response_fd, data.ptr, data.len);
    }
}

/// Create a VtParser with an undefined grid pointer and allocator.
/// MUST call setGrid() before feeding any data.
pub fn initEmpty() VtParser {
    return .{ .grid = undefined, .allocator = undefined };
}

pub fn setGrid(self: *VtParser, grid: *Grid) void {
    self.grid = grid;
}

pub fn setAllocator(self: *VtParser, allocator: std.mem.Allocator) void {
    self.allocator = allocator;
}

/// Feed a slice of bytes into the parser.
/// Uses SIMD fast-path to skip runs of printable ASCII when in ground state.
pub fn feed(self: *VtParser, data: []const u8) void {
    // Guard a zero-dimension grid: every write path below indexes
    // row_cells[c] over a `grid.cells[..][0..cols]` slice, which is empty when
    // cols==0 (or there are no rows), so the index panics. A client can drive
    // the grid to 0x0 by sending a resize to 0 rows/cols; the daemon owns this
    // parser and must never crash on a bad client resize. Drop the bytes.
    if (self.grid.cols == 0 or self.grid.rows == 0) return;
    var i: usize = 0;
    while (i < data.len) {
        // Fast-path: when in ground state, scan ahead for the next byte
        // that needs special handling (ESC or any C0 control char < 0x20).
        // All bytes 0x20..0xFF are printable and can be batched into the grid.
        // The batch paths store bytes as they are, so DEC Special Graphics
        // (ESC ( 0) takes the per-byte path, which maps them through acsMap.
        if (self.state == .ground and !self.g0_line_drawing) {
            const remaining = data[i..];
            const special = findNextSpecial(remaining);

            if (special > 0) {
                // Batch-write the printable run directly into the grid.
                self.writeGroundBatch(remaining[0..special]);
                i += special;
                continue;
            }

            // Fast-path: complete multi-byte UTF-8 sequences, decoded straight
            // from the buffer instead of one byte at a time.
            if (remaining[0] >= 0xC0 and self.utf8_len == 0) {
                const used = self.writeUtf8Run(remaining);
                if (used > 0) {
                    i += used;
                    continue;
                }
            }
        }

        // Fast-path: the digits and separators of a CSI parameter string. In
        // SGR-heavy output (colored TUIs, build logs) these are most of the
        // bytes, so consume the whole run without per-byte state dispatch.
        if (self.state == .csi_param) {
            i = self.feedCsiParams(data, i);
            if (i >= data.len) break;
        }

        self.processByte(data[i]);
        i += 1;
    }
}

/// Decode and write the complete, well-formed multi-byte UTF-8 sequences at
/// the start of `data`, and return the bytes consumed. Stops at the first byte
/// that does not begin such a sequence. A truncated or malformed sequence is
/// left for the per-byte decoder (`handleUtf8`), which owns those cases, so
/// the result is the same as feeding every byte through it. Out of line so the
/// ASCII and escape-sequence loop in `feed` stays compact.
noinline fn writeUtf8Run(self: *VtParser, data: []const u8) usize {
    var i: usize = 0;
    var last: u21 = 0;
    run: while (i < data.len) {
        const lead = data[i];
        const len: usize = if (lead & 0xE0 == 0xC0)
            2
        else if (lead & 0xF0 == 0xE0)
            3
        else if (lead & 0xF8 == 0xF0)
            4
        else
            break;
        if (i + len > data.len) break;
        for (data[i + 1 ..][0 .. len - 1]) |cont| {
            if (cont & 0xC0 != 0x80) break :run;
        }
        last = decodeUtf8(data[i..][0..len]);
        self.grid.write(last);
        i += len;
    }
    if (i > 0) self.last_char = last;
    return i;
}

/// Consume a run of CSI parameter bytes (`0`-`9`, `;`, `:`) starting at
/// `start` and return the index of the first byte that is not one. Has exactly
/// the effect of passing each byte to `handleCsiParam`; the byte that ends the
/// run (final byte, intermediate, or anything else) is left for the caller.
fn feedCsiParams(self: *VtParser, data: []const u8, start: usize) usize {
    var i = start;
    var count = self.param_count;
    while (i < data.len) : (i += 1) {
        const byte = data[i];
        const digit = byte -% '0';
        if (digit <= 9) {
            if (count == 0) count = 1;
            const idx = count - 1;
            if (idx < MAX_PARAMS) self.params[idx] = self.params[idx] *| 10 +| digit;
        } else if (byte == ';' or byte == ':') {
            if (count < MAX_PARAMS) {
                count += 1;
                self.params[count - 1] = 0;
                self.param_sub[count - 1] = (byte == ':');
            }
        } else break;
    }
    self.param_count = count;
    return i;
}

/// SIMD-accelerated scan for special bytes in the input buffer.
/// Returns the index of the first byte that needs special handling:
///   - byte < 0x20 (ESC, CR, LF, BS, TAB, BEL, etc.)
///   - byte >= 0x80 (UTF-8 multi-byte sequences)
/// or input.len if the entire buffer is printable ASCII (0x20..0x7F).
fn findNextSpecial(input: []const u8) usize {
    const Vec16 = @Vector(16, u8);
    const lo: Vec16 = @splat(0x20);
    const hi: Vec16 = @splat(0x80);

    var i: usize = 0;

    // SIMD path: 16 bytes at a time
    while (i + 16 <= input.len) : (i += 16) {
        const chunk: Vec16 = input[i..][0..16].*;
        // Byte < 0x20 (control) OR byte >= 0x80 (UTF-8 lead/continuation)
        const below = chunk < lo;
        const above = chunk >= hi;
        const combined = below | above;
        const mask: u16 = @bitCast(combined);
        if (mask != 0) {
            return i + @ctz(mask);
        }
    }

    // Scalar fallback for remaining bytes
    while (i < input.len) : (i += 1) {
        if (input[i] < 0x20 or input[i] > 0x7F) return i;
    }

    return input.len;
}

/// Batch-write a run of printable bytes (all >= 0x20) into the grid.
/// Avoids per-byte state machine overhead for the common case of plain text.
///
/// Hoist the row base pointer + arithmetic out of the per-byte loop. The
/// previous implementation called `grid.cellAt(row, col)` for every byte,
/// re-doing the `r*cols + c` multiplication and a 2× `@min` clamp 1000×
/// for a 1000-byte ASCII run. Now we resolve the row's base slice once
/// per row and only re-resolve when the cursor wraps. ~2-3× speedup on
/// `cat large_file` / build logs / streaming output (the most common
/// workloads).
///
/// Also tracks dirty rows correctly: every row touched by the batch is
/// folded into `dirty_row_min/max` so `renderDirty` repaints exactly those
/// rows. Previously this path set `grid.dirty = true` without updating the
/// row range — `clearDirty` left `min=rows, max=0` (inverted) on entry,
/// which renderDirty interprets as "external code didn't track rows" and
/// falls back to a FULL repaint, masking other render-loop perf wins.
fn writeGroundBatch(self: *VtParser, run: []const u8) void {
    if (run.len == 0) return;
    const grid = self.grid;
    const cols = grid.cols;
    const rm: u16 = @intCast(grid.getRightMargin());
    const lm: u16 = @intCast(grid.getLeftMargin());

    var row = @min(grid.cursor_row, grid.rows -| 1);
    var col = grid.cursor_col;
    var row_cells = grid.cells[@as(usize, row) * cols ..][0..cols];
    var dirty_min: u16 = row;
    var dirty_max: u16 = row;

    const fg = grid.pen_fg;
    const bg = grid.pen_bg;
    const attrs = grid.pen_attrs;
    const hl = grid.pen_hyperlink_id;

    for (run) |byte| {
        if (col >= rm) {
            if (self.auto_wrap) {
                col = lm;
                // Sync cursor before cursorDown so scroll/scroll-region logic
                // sees the wrapped position. cursorDown may scroll the screen,
                // change rows, or just advance the row index.
                grid.cursor_col = col;
                grid.cursor_row = row;
                grid.cursorDown();
                row = @min(grid.cursor_row, grid.rows -| 1);
                row_cells = grid.cells[@as(usize, row) * cols ..][0..cols];
                if (row < dirty_min) dirty_min = row;
                if (row > dirty_max) dirty_max = row;
            } else {
                // DECAWM reset (ESC[?7l): overwrite the rightmost column in
                // place; no wrap, cursor stays at the right margin (xterm).
                col = rm -| 1;
            }
        }
        const c: usize = @min(col, cols -| 1);
        const cell = &row_cells[c];
        const was_trailer = cell.char == 0; // landing on the 2nd half of a wide glyph?
        cell.char = @as(u21, byte);
        cell.fg = fg;
        cell.bg = bg;
        cell.attrs = attrs;
        cell.hyperlink_id = hl;
        // Wide-glyph overwrite cleanup (ASCII written here is always width 1):
        // overwriting either half of an existing wide glyph orphans the other
        // half — re-blank it or it lingers as a stale glyph fragment.
        if (c + 1 < row_cells.len and row_cells[c + 1].char == 0) row_cells[c + 1] = .{ .bg = row_cells[c + 1].bg };
        // Landing on a trailer (char==0) normally means the wide lead sits at
        // c-1 and is now orphaned. But ONLY blank c-1 if it really is a wide
        // lead — during a left-to-right redraw over a grid that still holds a
        // stale char==0 trailer (leftover from earlier wide-glyph output), c-1
        // is the narrow char we JUST wrote, and blanking it eats a cell:
        // "text is" → "textis". Guard on the actual display width.
        if (was_trailer and c > 0 and Grid.displayWidth(row_cells[c - 1].char) == 2)
            row_cells[c - 1] = .{ .bg = row_cells[c - 1].bg };
        col += 1;
    }

    grid.cursor_col = col;
    grid.cursor_row = row;
    self.last_char = @as(u21, run[run.len - 1]);

    // Fold the row range into the grid's dirty tracking. Use markRowDirty
    // semantics manually since we already know min/max — saves N × inline
    // calls vs. calling markRowDirty per-row.
    if (!grid.dirty) {
        grid.dirty = true;
        grid.dirty_row_min = dirty_min;
        grid.dirty_row_max = dirty_max;
    } else if (grid.dirty_row_min <= grid.dirty_row_max) {
        // Only expand a valid tracked range. If the range is the inverted
        // all-dirty sentinel (external `grid.dirty = true` requesting a full
        // repaint), leave it — narrowing it to the written rows here would drop
        // the pending full repaint of the untouched rows.
        if (dirty_min < grid.dirty_row_min) grid.dirty_row_min = dirty_min;
        if (dirty_max > grid.dirty_row_max) grid.dirty_row_max = dirty_max;
    }
}

/// Process a single byte through the state machine.
fn processByte(self: *VtParser, byte: u8) void {
    switch (self.state) {
        .ground => self.handleGround(byte),
        .escape => self.handleEscape(byte),
        .csi_entry => self.handleCsiEntry(byte),
        .csi_param => self.handleCsiParam(byte),
        .csi_intermediate => self.handleCsiIntermediate(byte),
        .csi_ignore => self.handleCsiIgnore(byte),
        .osc_string => self.handleOscString(byte),
        .dcs_passthrough => {
            // DCS: silently consume until ST (ESC \) or BEL. An embedded
            // ESC inside a DCS body must NOT leak into the .escape
            // state — doing so would let a malformed DCS `ESC [ ...`
            // drop into CSI parameter collection and corrupt grid
            // state. Enter a DCS-specific escape substate that only
            // recognizes `\\` as ST; any other following byte resumes
            // DCS passthrough.
            if (byte == 0x1B) {
                self.state = .dcs_st_esc;
            } else if (byte == 0x07) {
                // BEL also terminates DCS
                self.state = .ground;
            }
            // All other bytes: silently consumed (no output)
        },
        .dcs_st_esc => {
            if (byte == '\\') {
                self.state = .ground;
            } else {
                // Not an ST — treat as part of DCS body.
                self.state = .dcs_passthrough;
            }
        },
        .charset_g0 => self.handleCharsetG0(byte),
        .charset_g1 => self.handleCharsetG1(byte),
    }
}

// ── Ground state ─────────────────────────────────────────────────

fn handleGround(self: *VtParser, byte: u8) void {
    switch (byte) {
        0x1B => { // ESC
            self.state = .escape;
        },
        0x07 => { // BEL — visual bell
            self.grid.bell = true;
        },
        0x08 => { // BS (backspace) — stops at left margin if inside margins
            const lm: u16 = @intCast(self.grid.getLeftMargin());
            const stop = if (self.grid.cursor_col >= lm) lm else 0;
            if (self.grid.cursor_col > stop) {
                self.grid.cursor_col -= 1;
            }
        },
        0x09 => { // TAB — advance to next tab stop (clamped to right margin if inside)
            const tw: u16 = self.grid.tab_width;
            const lm: u16 = @intCast(self.grid.getLeftMargin());
            const rm: u16 = @intCast(self.grid.getRightMargin());
            // Widen: at a large (unclamped-resize) width `(cursor_col/tw + 1)*tw`
        // overflows u16 before the @min clamp below can rein it in. u32 holds
        // any u16-derived tab stop; @min narrows it back.
        const next: u32 = if (tw > 0)
            (@as(u32, self.grid.cursor_col) / tw + 1) * tw
        else
            @as(u32, self.grid.cursor_col) + 1;
            const limit = if (self.grid.cursor_col >= lm and self.grid.cursor_col < rm) rm -| 1 else self.grid.cols -| 1;
            self.grid.cursor_col = @min(next, limit);
        },
        0x0A, 0x0B, 0x0C => { // LF, VT, FF — move down only, do NOT reset column
            self.grid.lineFeed();
        },
        0x0D => { // CR — return to left margin (or col 0 if no margins)
            self.grid.cursor_col = @intCast(self.grid.getLeftMargin());
        },
        0x00...0x06, 0x0E...0x1A, 0x1C...0x1F => {
            // Other C0 controls: ignore
        },
        else => {
            // Printable character or UTF-8 byte
            if (byte >= 0x80) {
                self.handleUtf8(byte);
            } else {
                var ch: u21 = @as(u21, byte);
                // DEC Special Graphics (line drawing) charset mapping
                if (self.g0_line_drawing) {
                    ch = acsMap(byte);
                }
                self.grid.write(ch);
                self.last_char = ch;
            }
        },
    }
}

// ── UTF-8 decoder ───────────────────────────────────────────────

fn handleUtf8(self: *VtParser, byte: u8) void {
    if (byte & 0xE0 == 0xC0) {
        // 2-byte sequence start (110xxxxx)
        self.utf8_buf[0] = byte;
        self.utf8_len = 1;
        self.utf8_expected = 2;
    } else if (byte & 0xF0 == 0xE0) {
        // 3-byte sequence start (1110xxxx)
        self.utf8_buf[0] = byte;
        self.utf8_len = 1;
        self.utf8_expected = 3;
    } else if (byte & 0xF8 == 0xF0) {
        // 4-byte sequence start (11110xxx)
        self.utf8_buf[0] = byte;
        self.utf8_len = 1;
        self.utf8_expected = 4;
    } else if (byte & 0xC0 == 0x80 and self.utf8_len > 0) {
        // Continuation byte (10xxxxxx)
        self.utf8_buf[self.utf8_len] = byte;
        self.utf8_len += 1;

        if (self.utf8_len == self.utf8_expected) {
            // Decode complete sequence
            const cp = decodeUtf8(self.utf8_buf[0..self.utf8_len]);
            self.utf8_len = 0;
            self.utf8_expected = 0;
            self.grid.write(cp);
            self.last_char = cp;
        }
    } else {
        // Invalid byte — reset decoder, emit replacement character
        self.utf8_len = 0;
        self.utf8_expected = 0;
        self.grid.write(0xFFFD);
    }
}

fn decodeUtf8(bytes: []const u8) u21 {
    return switch (bytes.len) {
        2 => (@as(u21, bytes[0] & 0x1F) << 6) | @as(u21, bytes[1] & 0x3F),
        3 => (@as(u21, bytes[0] & 0x0F) << 12) | (@as(u21, bytes[1] & 0x3F) << 6) | @as(u21, bytes[2] & 0x3F),
        4 => (@as(u21, bytes[0] & 0x07) << 18) | (@as(u21, bytes[1] & 0x3F) << 12) | (@as(u21, bytes[2] & 0x3F) << 6) | @as(u21, bytes[3] & 0x3F),
        else => 0xFFFD, // replacement character
    };
}

// ── Escape state (saw ESC) ───────────────────────────────────────

/// DEC Special Graphics (ACS) character mapping.
/// Maps ASCII 0x60-0x7E to Unicode box-drawing/symbol codepoints.
fn acsMap(byte: u8) u21 {
    return switch (byte) {
        '`' => 0x25C6, // ◆ diamond
        'a' => 0x2592, // ▒ checkerboard
        'b' => 0x2409, // ␉ HT symbol
        'c' => 0x240C, // ␌ FF symbol
        'd' => 0x240D, // ␍ CR symbol
        'e' => 0x240A, // ␊ LF symbol
        'f' => 0x00B0, // ° degree
        'g' => 0x00B1, // ± plus/minus
        'h' => 0x2424, // ␤ NL symbol
        'i' => 0x240B, // ␋ VT symbol
        'j' => 0x2518, // ┘ lower-right corner
        'k' => 0x2510, // ┐ upper-right corner
        'l' => 0x250C, // ┌ upper-left corner
        'm' => 0x2514, // └ lower-left corner
        'n' => 0x253C, // ┼ crossing
        'o' => 0x23BA, // ⎺ scan line 1
        'p' => 0x23BB, // ⎻ scan line 3
        'q' => 0x2500, // ─ horizontal line
        'r' => 0x23BC, // ⎼ scan line 7
        's' => 0x23BD, // ⎽ scan line 9
        't' => 0x251C, // ├ left tee
        'u' => 0x2524, // ┤ right tee
        'v' => 0x2534, // ┴ bottom tee
        'w' => 0x252C, // ┬ top tee
        'x' => 0x2502, // │ vertical line
        'y' => 0x2264, // ≤
        'z' => 0x2265, // ≥
        '{' => 0x03C0, // π
        '|' => 0x2260, // ≠
        '}' => 0x00A3, // £
        '~' => 0x00B7, // · centered dot
        else => byte, // pass through unchanged
    };
}

fn handleEscape(self: *VtParser, byte: u8) void {
    switch (byte) {
        '[' => {
            self.resetCsiState();
            self.state = .csi_entry;
        },
        ']' => {
            self.osc_len = 0;
            self.state = .osc_string;
        },
        '7' => { // DECSC: save cursor
            self.grid.saveCursor();
            self.state = .ground;
        },
        '8' => { // DECRC: restore cursor
            self.grid.restoreCursor();
            self.state = .ground;
        },
        'D' => { // IND: index (down; scrolls only on the region's bottom row)
            self.grid.cursorDown();
            self.state = .ground;
        },
        'M' => { // RI: reverse index (up; scrolls only on the region's top row)
            if (self.grid.cursor_row == self.grid.scroll_top) {
                self.grid.scrollDown();
            } else if (self.grid.cursor_row > 0) {
                self.grid.cursor_row -= 1;
            }
            self.state = .ground;
        },
        'E' => { // NEL: next line
            self.grid.newline();
            self.state = .ground;
        },
        'c' => { // RIS: full reset
            self.fullReset();
            self.state = .ground;
        },
        'P' => {
            // DCS — Device Control String (XTGETTCAP, DECRQSS, etc.)
            // Silently consume until ST (ESC \) or BEL
            self.state = .dcs_passthrough;
        },
        '(' => {
            // ESC( — Designate G0 character set. Next byte selects charset.
            self.state = .charset_g0;
        },
        ')' => {
            // ESC) — Designate G1 character set (ignored for now)
            self.state = .charset_g1;
        },
        else => {
            // Unknown escape sequence: drop back to ground
            self.state = .ground;
        },
    }
}

// ── Charset designation (ESC( / ESC)) ───────────────────────────

fn handleCharsetG0(self: *VtParser, byte: u8) void {
    switch (byte) {
        '0' => self.g0_line_drawing = true, // DEC Special Graphics
        'B' => self.g0_line_drawing = false, // ASCII
        else => {},
    }
    self.state = .ground;
}

fn handleCharsetG1(self: *VtParser, byte: u8) void {
    // G1 charset designation — consume and ignore
    _ = byte;
    self.state = .ground;
}

// ── CSI entry (saw ESC[) ─────────────────────────────────────────

fn handleCsiEntry(self: *VtParser, byte: u8) void {
    switch (byte) {
        '?', '>', '=', '<' => {
            // CSI prefix: ? (DEC private), > (DA2), = (DA3), < (KKP pop)
            self.csi_prefix = byte;
            self.state = .csi_param;
        },
        '0'...'9' => {
            self.params[0] = byte - '0';
            self.param_count = 1;
            self.state = .csi_param;
        },
        ';', ':' => {
            // Empty first param (defaults to 0). A leading ':' is malformed
            // but must still not abort the sequence; treat it as a separator.
            self.param_count = 2;
            self.param_sub[1] = (byte == ':');
            self.state = .csi_param;
        },
        0x20...0x2F => {
            self.intermediate = byte;
            self.state = .csi_intermediate;
        },
        0x40...0x7E => {
            // Final byte with no params
            self.param_count = 0;
            self.dispatchCsi(byte);
            self.state = .ground;
        },
        else => self.csiOtherByte(byte),
    }
}

/// A byte inside a CSI sequence that is neither a parameter, an
/// intermediate nor a final byte (ECMA-48 / the VT500 state machine): C0
/// controls run in place without ending the sequence, ESC starts a new
/// escape sequence, CAN and SUB cancel, DEL is ignored, and anything else
/// makes the sequence malformed, so the rest of it is swallowed.
fn csiOtherByte(self: *VtParser, byte: u8) void {
    switch (byte) {
        0x1B => self.state = .escape,
        0x18, 0x1A => self.state = .ground,
        0x00...0x17, 0x19, 0x1C...0x1F => self.handleGround(byte),
        0x7F => {},
        else => self.state = .csi_ignore,
    }
}

fn handleCsiIgnore(self: *VtParser, byte: u8) void {
    switch (byte) {
        0x40...0x7E => self.state = .ground,
        0x20...0x3F => {},
        else => self.csiOtherByte(byte),
    }
}

// ── CSI param collection ─────────────────────────────────────────

fn handleCsiParam(self: *VtParser, byte: u8) void {
    switch (byte) {
        '0'...'9' => {
            if (self.param_count == 0) self.param_count = 1;
            const idx = self.param_count - 1;
            if (idx < MAX_PARAMS) {
                self.params[idx] = self.params[idx] *| 10 +| (byte - '0');
            }
        },
        ';', ':' => {
            // ';' starts a new parameter; ':' starts a sub-parameter (ECMA-48
            // colon convention — undercurl `4:3`, underline color `58:2:…`,
            // colon-form truecolor `38:2:…`). Both advance the param slot; only
            // ':' marks it as a sub-param. Critically, ':' must NOT abort the
            // sequence (the old `else => ground` dropped it, so nvim/modern
            // colorschemes printed the tail as literal text).
            if (self.param_count < MAX_PARAMS) {
                self.param_count += 1;
                if (self.param_count <= MAX_PARAMS) {
                    self.params[self.param_count - 1] = 0;
                    self.param_sub[self.param_count - 1] = (byte == ':');
                }
            }
        },
        0x20...0x2F => {
            self.intermediate = byte;
            self.state = .csi_intermediate;
        },
        0x40...0x7E => {
            // Final byte
            self.dispatchCsi(byte);
            self.state = .ground;
        },
        else => self.csiOtherByte(byte),
    }
}

// ── CSI intermediate ─────────────────────────────────────────────

fn handleCsiIntermediate(self: *VtParser, byte: u8) void {
    switch (byte) {
        0x20...0x2F => {
            // Another intermediate byte (rare, ignore)
        },
        0x40...0x7E => {
            // Final byte with an intermediate. Besides DECSCUSR (SP q), the
            // common ones are DECRQM ($ p, request mode) and DECSTR (! p, soft
            // reset). Before this branch only handled SP q, so DECRQM's
            // responder was dead code and DECSTR was silently dropped.
            if (self.intermediate == ' ' and byte == 'q') {
                // DECSCUSR — set cursor shape
                const n = self.getParam(0, 1);
                self.grid.cursor_shape = switch (n) {
                    0, 1, 2 => .block,
                    3, 4 => .underline,
                    5, 6 => .bar,
                    else => .block,
                };
            } else if (self.intermediate == '!' and byte == 'p') {
                // DECSTR — soft terminal reset. Reset the modes/attributes teru
                // models; leave the screen contents and cursor position alone.
                self.grid.pen_fg = .default;
                self.grid.pen_bg = .default;
                self.grid.pen_attrs = .{};
                self.grid.pen_hyperlink_id = 0;
                self.auto_wrap = true;
                self.grid.auto_wrap = true;
                self.cursor_visible = true;
                self.app_cursor_keys = false;
                self.bracketed_paste = false;
                self.sync_output = false;
                self.mouse_tracking = .none;
            } else if (self.intermediate == '$') {
                // DECRQM ($ p) etc. — dispatch through the normal CSI handler
                // so the existing responder (dispatchCsiPrivate, guarded on
                // intermediate == '$') actually fires. Params are still intact.
                self.dispatchCsi(byte);
            }
            self.state = .ground;
        },
        else => self.csiOtherByte(byte),
    }
}

// ── OSC string (saw ESC]) ────────────────────────────────────────

fn handleOscString(self: *VtParser, byte: u8) void {
    switch (byte) {
        0x07 => { // BEL terminates OSC
            self.finishOsc();
            self.state = .ground;
        },
        0x1B => {
            // ESC inside OSC — could be ST (ESC \) or a new escape sequence.
            // Finish the OSC and transition to escape state so the next byte
            // (e.g., '\') is handled as part of the escape, not printed literally.
            self.finishOsc();
            self.state = .escape;
        },
        else => {
            if (self.osc_len < MAX_OSC_BUF) {
                self.osc_buf[self.osc_len] = byte;
                self.osc_len += 1;
            }
        },
    }
}

fn finishOsc(self: *VtParser) void {
    if (self.osc_len == 0) return;

    const data = self.osc_buf[0..self.osc_len];

    // Parse the OSC number (digits before the first ';')
    var num_end: usize = 0;
    while (num_end < data.len and data[num_end] >= '0' and data[num_end] <= '9') {
        num_end += 1;
    }

    if (num_end > 0 and num_end < data.len and data[num_end] == ';') {
        const osc_num = std.fmt.parseInt(u16, data[0..num_end], 10) catch 0;
        const payload = data[num_end + 1 ..];

        switch (osc_num) {
            0, 2 => {
                // Window title
                const copy_len = @min(payload.len, MAX_OSC_LEN);
                @memcpy(self.title[0..copy_len], payload[0..copy_len]);
                self.title_len = @intCast(copy_len);
                self.title_changed = true;
            },
            10 => {
                // Query/set foreground color. "?" = query.
                if (payload.len == 1 and payload[0] == '?') {
                    // Respond with default foreground (white)
                    self.sendResponse("\x1b]10;rgb:ff/ff/ff\x1b\\");
                }
                // Setting foreground color: silently accepted (no visual effect yet)
            },
            11 => {
                // Query/set background color. "?" = query.
                if (payload.len == 1 and payload[0] == '?') {
                    // Respond with default background (black)
                    self.sendResponse("\x1b]11;rgb:00/00/00\x1b\\");
                }
            },
            8 => {
                // Hyperlink (OSC 8). Format: "params;uri" to start, ";;" to end.
                // params are key=value pairs (id=...) — we skip them for now.
                if (std.mem.find(u8, payload, ";")) |sep| {
                    const uri = payload[sep + 1 ..];
                    if (uri.len == 0) {
                        // End hyperlink
                        self.grid.pen_hyperlink_id = 0;
                    } else {
                        self.grid.pen_hyperlink_id = self.grid.openHyperlink(uri);
                    }
                }
            },
            52 => {
                // Clipboard (OSC 52): `52;<targets>;<base64>` writes the system
                // clipboard; `52;<targets>;?` reads it. Enabled to carry a mouse
                // selection made inside a native pane or a nested teru over SSH
                // out to the real Wayland clipboard — the only path that crosses
                // that boundary. Target letters (c/p/s/…) collapse to the one
                // system clipboard. The parser decodes into clipboard_buf and
                // raises clipboard_changed; the compositor writes it.
                //
                // SECURITY (per the original stub's guidance, now enforced):
                //   * The `?` READ form is REFUSED — never answered — so no
                //     program (remote SSH peer, untrusted agent, `cat`ted file)
                //     can exfiltrate whatever the user copied (passwords, tokens).
                //     Only WRITE is honoured, matching kitty/wezterm defaults.
                //   * Payload is capped at MAX_OSC52_TEXT decoded — the same
                //     limit the sender enforces, so a copy that fits on the
                //     wire always fits here. An oversize or invalid base64
                //     blob is dropped, not stashed.
                //   * Control characters are stripped before the compositor
                //     hands the text to the clipboard (see the strip loop below).
                const sep = std.mem.indexOfScalar(u8, payload, ';') orelse return;
                const b64 = payload[sep + 1 ..];
                if (b64.len == 0 or (b64.len == 1 and b64[0] == '?')) return; // read query: refuse
                const Dec = std.base64.standard.Decoder;
                const dlen = Dec.calcSizeForSlice(b64) catch return;
                if (dlen == 0 or dlen > self.clipboard_buf.len) return;
                Dec.decode(self.clipboard_buf[0..dlen], b64) catch return;
                // Strip control chars (keep \t and \n) so a crafted payload can't
                // smuggle escape sequences into whatever later pastes it.
                var w: u32 = 0;
                for (self.clipboard_buf[0..dlen]) |c| {
                    if (c >= 0x20 or c == '\t' or c == '\n') {
                        self.clipboard_buf[w] = c;
                        w += 1;
                    }
                }
                self.clipboard_len = w;
                self.clipboard_changed = w > 0;
            },
            133 => {
                // Shell integration: semantic prompt marks (A/B/C/D)
                self.handleOsc133(payload);
            },
            9998 => {
                // Nested-teru Alt-forward announce. A teru running inside this
                // pane emits `ESC]9998;1 BEL` on attach to ask the outer teru to
                // forward Alt+key to it, and `;0` on detach to release. Pure flag
                // flip — the windowed input dispatch reads it.
                if (payload.len >= 1) self.nested_alt_forward = (payload[0] == '1');
            },
            9999 => {
                // Agent protocol — store payload for external consumption.
                // Oversize payloads truncate (match OSC 0/1/2 behavior),
                // never drop — otherwise an agent sending a large query
                // times out with no hint it was too big. The agent sees
                // a parse error on the truncated payload and can retry.
                const take = @min(payload.len, self.agent_event_buf.len);
                @memcpy(self.agent_event_buf[0..take], payload[0..take]);
                self.agent_event_len = take;
                self.has_agent_event = true;
            },
            else => {},
        }
    }
}

/// Handle OSC 133 shell integration (semantic prompt marks).
/// Payload format: "A", "B", "C", "D", or "D;exit_code".
fn handleOsc133(self: *VtParser, payload: []const u8) void {
    if (payload.len == 0) return;

    const grid = self.grid;
    const row = grid.cursor_row;
    if (row >= grid.row_meta.len) return;

    switch (payload[0]) {
        'A' => {
            grid.row_meta[row].prompt_mark = .prompt_start;
        },
        'B' => {
            grid.row_meta[row].prompt_mark = .input_start;
        },
        'C' => {
            grid.row_meta[row].prompt_mark = .output_start;
        },
        'D' => {
            grid.row_meta[row].prompt_mark = .output_end;
            // Parse exit code: "D;0" or "D;1" etc.
            if (payload.len >= 3 and payload[1] == ';') {
                // Find end of number (could have ";aid=PID" suffix)
                var end: usize = 2;
                while (end < payload.len and payload[end] >= '0' and payload[end] <= '9') : (end += 1) {}
                grid.row_meta[row].exit_code = std.fmt.parseInt(u8, payload[2..end], 10) catch null;
            } else {
                grid.row_meta[row].exit_code = null;
            }
        },
        else => {},
    }
}

/// Consume the last agent protocol event (OSC 9999 payload).
/// Returns the payload slice, or null if no event is pending.
/// Clears the event flag so the same event isn't consumed twice.
pub fn consumeAgentEvent(self: *VtParser) ?[]const u8 {
    if (self.has_agent_event) {
        self.has_agent_event = false;
        return self.agent_event_buf[0..self.agent_event_len];
    }
    return null;
}

// ── CSI dispatch ─────────────────────────────────────────────────

fn resetCsiState(self: *VtParser) void {
    self.params = @splat(0);
    self.param_sub = @splat(false);
    self.param_count = 0;
    self.csi_prefix = 0;
    self.intermediate = 0;
}

/// Leave the alt screen as if `ESC[?1049l` had arrived. Used to recover from an
/// ORPHANED alt screen — a full-screen program (SSH'd TUI, vim) that died
/// without sending the leave sequence (broken pipe, SIGKILL), so the dead frame
/// would otherwise show through under the recovered shell. Keeps alt_screen in
/// sync with the grid (a later `ESC[?1049h` must still engage). No-op if not on
/// the alt screen.
pub fn forceLeaveAltScreen(self: *VtParser) void {
    if (!self.alt_screen) return;
    self.alt_screen = false;
    self.grid.switchToMainScreen();
    self.nested_alt_forward = false;
}

/// RIS (ESC c): return every mode teru models to its power-on default and
/// clear the main screen. `reset` and `tput reset` send this to recover from
/// a crashed TUI, so it must also drop mouse tracking, DECAWM-off, bracketed
/// paste and an orphaned alt screen. Scrollback and tab width are kept.
fn fullReset(self: *VtParser) void {
    self.forceLeaveAltScreen();
    const g = self.grid;
    g.resetPen();
    g.pen_hyperlink_id = 0;
    g.auto_wrap = true;
    g.cursor_shape = .block;
    g.margins_enabled = false;
    g.left_margin = 0;
    g.right_margin = 0;
    g.scroll_top = 0;
    g.scroll_bottom = g.rows -| 1;
    g.saved_cursor_row = 0;
    g.saved_cursor_col = 0;
    g.clearScreen(2);
    g.cursor_row = 0;
    g.cursor_col = 0;

    self.cursor_visible = true;
    self.g0_line_drawing = false;
    self.auto_wrap = true;
    self.app_cursor_keys = false;
    self.bracketed_paste = false;
    self.mouse_tracking = .none;
    self.mouse_sgr = false;
    self.alt_scroll = false;
    // Closing an open sync batch must still flush it, as ESC[?2026l would.
    if (self.sync_output) self.sync_flushed = true;
    self.sync_output = false;
    self.utf8_len = 0;
    self.utf8_expected = 0;
    self.last_char = ' ';
}

/// Get CSI param with default value.
fn getParam(self: *const VtParser, idx: u8, default: u16) u16 {
    if (idx >= self.param_count) return default;
    const v = self.params[idx];
    return if (v == 0) default else v;
}

/// Row CUU/CPL move to: they stop at the scroll region's top only when the
/// cursor starts inside or below it; above the region they stop at row 0.
fn cursorUpTarget(self: *const VtParser, n: u16) u16 {
    const row = self.grid.cursor_row;
    const floor = if (row >= self.grid.scroll_top) self.grid.scroll_top else 0;
    return @max(row -| n, floor);
}

/// Row CUD/CNL move to: they stop at the scroll region's bottom only when the
/// cursor starts inside or above it; below the region they stop at the last row.
fn cursorDownTarget(self: *const VtParser, n: u16) u16 {
    const row = self.grid.cursor_row;
    const ceil = if (row <= self.grid.scroll_bottom) self.grid.scroll_bottom else self.grid.rows -| 1;
    return @min(row +| n, ceil);
}

fn dispatchCsi(self: *VtParser, final: u8) void {
    if (self.csi_prefix != 0) {
        self.dispatchCsiPrivate(final);
        return;
    }

    switch (final) {
        'A' => { // CUU — cursor up
            self.grid.cursor_row = self.cursorUpTarget(self.getParam(0, 1));
        },
        'B' => { // CUD — cursor down
            self.grid.cursor_row = self.cursorDownTarget(self.getParam(0, 1));
        },
        'C' => { // CUF — cursor forward (stops at right margin if inside margins)
            const n = self.getParam(0, 1);
            const lm: u16 = @intCast(self.grid.getLeftMargin());
            const rm: u16 = @intCast(self.grid.getRightMargin());
            const limit = if (self.grid.cursor_col >= lm and self.grid.cursor_col < rm) rm -| 1 else self.grid.cols -| 1;
            self.grid.cursor_col = @min(self.grid.cursor_col +| n, limit);
        },
        'D' => { // CUB — cursor back (stops at left margin if inside margins)
            const n = self.getParam(0, 1);
            const lm: u16 = @intCast(self.grid.getLeftMargin());
            const rm: u16 = @intCast(self.grid.getRightMargin());
            if (self.grid.cursor_col >= lm and self.grid.cursor_col < rm) {
                self.grid.cursor_col = @max(self.grid.cursor_col -| n, lm);
            } else {
                self.grid.cursor_col -|= n;
            }
        },
        'E' => { // CNL — cursor next line (goes to left margin)
            self.grid.cursor_row = self.cursorDownTarget(self.getParam(0, 1));
            self.grid.cursor_col = @intCast(self.grid.getLeftMargin());
        },
        'F' => { // CPL — cursor previous line (goes to left margin)
            self.grid.cursor_row = self.cursorUpTarget(self.getParam(0, 1));
            self.grid.cursor_col = @intCast(self.grid.getLeftMargin());
        },
        'G' => { // CHA — cursor horizontal absolute (1-based)
            const col = self.getParam(0, 1);
            self.grid.cursor_col = if (col == 0) 0 else @min(col - 1, self.grid.cols -| 1);
        },
        'H', 'f' => { // CUP / HVP — cursor position (1-based)
            const row = self.getParam(0, 1);
            const col = self.getParam(1, 1);
            self.grid.setCursorPos(row, col);
        },
        'J' => { // ED — erase display
            // Clamp before narrowing: CSI params accumulate saturating to
            // u16, so a hostile/garbled `ESC[999J` would otherwise panic on
            // the u8 cast in ReleaseSafe. Out-of-range modes land in the
            // clear* `else => {}` no-op (matches xterm ignoring unknown modes).
            const mode: u8 = @intCast(@min(self.getParam(0, 0), 255));
            self.grid.clearScreen(mode);
        },
        'K' => { // EL — erase line
            // Clamp before narrowing: CSI params accumulate saturating to
            // u16, so a hostile/garbled `ESC[999J` would otherwise panic on
            // the u8 cast in ReleaseSafe. Out-of-range modes land in the
            // clear* `else => {}` no-op (matches xterm ignoring unknown modes).
            const mode: u8 = @intCast(@min(self.getParam(0, 0), 255));
            self.grid.clearLine(self.grid.cursor_row, mode);
        },
        'L' => { // IL — insert lines
            const n = self.getParam(0, 1);
            self.grid.insertLines(n);
        },
        'M' => { // DL — delete lines
            const n = self.getParam(0, 1);
            self.grid.deleteLines(n);
        },
        'P' => { // DCH — delete characters
            const n = self.getParam(0, 1);
            self.grid.deleteChars(n);
        },
        'S' => { // SU — scroll up
            // Clamp to the screen height: scrolling more than `rows` lines only
            // blanks the region + pushes blank lines, but the loop in scrollUpN
            // runs `n` times (each a full-width scrollback encode), so an
            // unclamped `ESC[65535S` from pane content is a CPU DoS (#41).
            const n = @min(self.getParam(0, 1), self.grid.rows);
            self.grid.scrollUpN(n);
        },
        'T' => { // SD — scroll down
            const n = @min(self.getParam(0, 1), self.grid.rows);
            self.grid.scrollDownN(n);
        },
        'X' => { // ECH — erase characters (overwrite with blanks, no shift)
            const n = self.getParam(0, 1);
            self.grid.eraseChars(n);
        },
        '@' => { // ICH — insert blank characters
            const n = self.getParam(0, 1);
            self.grid.insertBlanks(n);
        },
        '`' => { // HPA — horizontal position absolute (1-based, same as CHA)
            const col = self.getParam(0, 1);
            self.grid.cursor_col = if (col == 0) 0 else @min(col - 1, self.grid.cols -| 1);
        },
        'b' => { // REP — repeat last character
            // Clamp to one screenful (rows*cols): the visible effect saturates
            // there, so a huge `ESC[65535b` from pane content is just a CPU DoS
            // (#41). Computed in u32 to avoid u16 overflow on large grids.
            const cap: u32 = @as(u32, self.grid.rows) *| @as(u32, self.grid.cols);
            const n: u32 = @min(@as(u32, self.getParam(0, 1)), cap);
            var i: u32 = 0;
            while (i < n) : (i += 1) {
                self.grid.write(self.last_char);
            }
        },
        'd' => { // VPA — vertical position absolute (1-based)
            const row = self.getParam(0, 1);
            self.grid.cursor_row = if (row == 0) 0 else @min(row - 1, self.grid.rows -| 1);
        },
        'm' => { // SGR — select graphic rendition
            self.dispatchSgr();
        },
        'r' => { // DECSTBM — set scroll region
            const top = self.getParam(0, 1);
            const bottom = self.getParam(1, self.grid.rows);
            self.grid.scroll_top = if (top == 0) 0 else @min(top - 1, self.grid.rows -| 1);
            self.grid.scroll_bottom = if (bottom == 0) 0 else @min(bottom - 1, self.grid.rows -| 1);
            // Ensure top < bottom
            if (self.grid.scroll_top >= self.grid.scroll_bottom) {
                self.grid.scroll_top = 0;
                self.grid.scroll_bottom = self.grid.rows -| 1;
            }
            // Move cursor to home
            self.grid.cursor_row = 0;
            self.grid.cursor_col = 0;
        },
        'n' => { // DSR — device status report (non-private form)
            const p = self.getParam(0, 0);
            if (p == 5) {
                self.sendResponse("\x1b[0n");
            } else if (p == 6) {
                var buf: [32]u8 = undefined;
                // Widen before +1: cursor_col reaches cols (deferred wrap), and
                // an unclamped client resize can push cols to u16 max, so a u16
                // `cursor_col + 1` traps in ReleaseSafe and aborts the daemon on
                // an app's cursor-position query. The DSR value is 1-based, so
                // u32 is always enough.
                const msg = std.fmt.bufPrint(&buf, "\x1b[{d};{d}R", .{
                    @as(u32, self.grid.cursor_row) + 1,
                    @as(u32, self.grid.cursor_col) + 1,
                }) catch return;
                self.sendResponse(msg);
            }
        },
        's' => {
            if (self.grid.margins_enabled) {
                // DECSLRM — set left/right margins (when DECLRMM active)
                const left: u16 = if (self.params[0] > 0) self.params[0] - 1 else 0;
                const right: u16 = if (self.param_count > 1 and self.params[1] > 0) self.params[1] else self.grid.cols;
                self.grid.setMargins(
                    @intCast(@min(left, self.grid.cols)),
                    @intCast(@min(right, self.grid.cols)),
                );
                // Per VT510: cursor moves to home position after DECSLRM
                self.grid.cursor_row = self.grid.scroll_top;
                self.grid.cursor_col = @intCast(self.grid.getLeftMargin());
            } else {
                // SCP — save cursor position
                self.grid.saveCursor();
            }
        },
        'u' => { // RCP — restore cursor position
            self.grid.restoreCursor();
        },
        'c' => { // DA1 query (ESC[c or ESC[0c) — only respond to queries
            const p0 = self.getParam(0, 0);
            if (self.param_count == 0 or p0 == 0) {
                self.sendResponse("\x1b[?62;22c");
            }
        },
        else => {
            // Unknown CSI final byte: ignore
        },
    }
}

/// DECSET / DECRST for one mode number. `CSI ? Pm h` and `CSI ? Pm l` apply
/// every parameter in turn: ncurses enables the mouse with `ESC[?1006;1000h`.
fn setPrivateMode(self: *VtParser, mode: u16, on: bool) void {
    if (on) {
        switch (mode) {
            1 => self.app_cursor_keys = true, // DECCKM
            7 => { // DECAWM
                self.auto_wrap = true;
                self.grid.auto_wrap = true; // mirror so Grid.write honours it
            },
            12 => {}, // Cursor blink — accepted, no visual effect yet
            25 => self.cursor_visible = true, // show cursor
            47, 1047, 1049 => { // Alt screen on
                if (!self.alt_screen) {
                    // Alloc failure: don't flip alt_screen — otherwise the
                    // next CSI ?1049l tries to restore from a backup that
                    // was never taken, corrupting the primary grid.
                    if (self.grid.switchToAltScreen(self.allocator)) {
                        self.alt_screen = true;
                    } else |e| {
                        std.log.scoped(.vt).err("switchToAltScreen failed: {} — staying on primary", .{e});
                    }
                }
            },
            1000 => self.mouse_tracking = .normal,
            1002 => self.mouse_tracking = .button_event,
            1003 => self.mouse_tracking = .any_event,
            1006 => self.mouse_sgr = true,
            1007 => self.alt_scroll = true, // alternate scroll mode
            2004 => self.bracketed_paste = true,
            2026 => self.sync_output = true,
            69 => self.grid.margins_enabled = true, // DECLRMM — enable left/right margins
            else => {},
        }
    } else {
        switch (mode) {
            1 => self.app_cursor_keys = false, // DECCKM
            7 => { // DECAWM
                self.auto_wrap = false;
                self.grid.auto_wrap = false; // mirror so Grid.write honours it
            },
            12 => {}, // Cursor blink off — accepted
            25 => self.cursor_visible = false, // hide cursor
            47, 1047, 1049 => { // Alt screen off
                if (self.alt_screen) {
                    self.alt_screen = false;
                    self.grid.switchToMainScreen();
                }
                // A nested teru lives in the alt screen; when it leaves the alt
                // screen it is no longer driving this pane, so drop its Alt-forward
                // claim too (belt-and-suspenders alongside the OSC 9998;0 release).
                self.nested_alt_forward = false;
            },
            1000, 1002, 1003 => self.mouse_tracking = .none,
            1006 => self.mouse_sgr = false,
            1007 => self.alt_scroll = false, // alternate scroll mode off
            2004 => self.bracketed_paste = false,
            69 => { // DECLRMM — disable left/right margins
                self.grid.margins_enabled = false;
                self.grid.left_margin = 0;
                self.grid.right_margin = 0;
            },
            2026 => {
                if (self.sync_output) self.sync_flushed = true;
                self.sync_output = false;
                self.grid.dirty = true;
            },
            else => {},
        }
    }
}

fn dispatchCsiPrivate(self: *VtParser, final: u8) void {
    const mode = self.getParam(0, 0);
    switch (final) {
        'h', 'l' => { // DECSET / DECRST
            // A bare `CSI ? h` carries one (empty) parameter.
            const count = @max(@min(self.param_count, MAX_PARAMS), 1);
            var k: u8 = 0;
            while (k < count) : (k += 1) self.setPrivateMode(self.params[k], final == 'h');
        },
        'c' => {
            if (self.csi_prefix == '>') {
                // DA2 query (ESC[>c) — no-param form only.
                // Guard against echo loop: the DA2 response (ESC[>0;0;0c)
                // has params, so param_count>0 means this is an echoed
                // response, not a genuine query. Only reply to queries.
                if (self.param_count == 0) {
                    self.sendResponse("\x1b[>0;0;0c");
                }
            } else {
                // DA1 query (ESC[?c) — no-param or zero-param form only.
                // Guard against echo loop: the DA1 response (ESC[?62;22c)
                // has non-zero params. Only reply to genuine queries.
                const p0 = self.getParam(0, 0);
                if (self.param_count == 0 or p0 == 0) {
                    self.sendResponse("\x1b[?62;22c");
                }
            }
        },
        'u' => {
            if (self.csi_prefix == '?') {
                // Kitty keyboard protocol query (CSI ? u)
                // Respond with current flags (0 = supported but inactive)
                self.sendResponse("\x1b[?0u");
            }
            // CSI > flags u = KKP push (TODO: implement flag tracking)
            // CSI < u = KKP pop (TODO: implement flag tracking)
        },
        'p' => {
            if (self.intermediate == '$' and self.csi_prefix == '?') {
                // DECRQM — request mode (CSI ? Pn $ p)
                // Respond: CSI ? Pn ; Ps $ y
                var buf: [32]u8 = undefined;
                const ps: u8 = switch (mode) {
                    2026 => if (self.sync_output) 1 else 2, // sync output
                    2004 => if (self.bracketed_paste) 1 else 2, // bracketed paste
                    1049 => if (self.alt_screen) 1 else 2, // alt screen
                    25 => if (self.cursor_visible) 1 else 2, // cursor visible
                    1 => if (self.app_cursor_keys) 1 else 2, // app cursor
                    1000, 1002, 1003 => if (self.mouse_tracking != .none) 1 else 2,
                    else => 0, // not recognized
                };
                const msg = std.fmt.bufPrint(&buf, "\x1b[?{d};{d}$y", .{ mode, ps }) catch return;
                self.sendResponse(msg);
            }
        },
        'n' => {
            // DSR — Device Status Report
            const p = self.getParam(0, 0);
            if (p == 5) {
                // Status report: "I'm OK"
                self.sendResponse("\x1b[0n");
            } else if (p == 6) {
                // Cursor position report: ESC[row;colR
                var buf: [32]u8 = undefined;
                // Widen before +1: cursor_col reaches cols (deferred wrap), and
                // an unclamped client resize can push cols to u16 max, so a u16
                // `cursor_col + 1` traps in ReleaseSafe and aborts the daemon on
                // an app's cursor-position query. The DSR value is 1-based, so
                // u32 is always enough.
                const msg = std.fmt.bufPrint(&buf, "\x1b[{d};{d}R", .{
                    @as(u32, self.grid.cursor_row) + 1,
                    @as(u32, self.grid.cursor_col) + 1,
                }) catch return;
                self.sendResponse(msg);
            }
        },
        else => {},
    }
}

// ── SGR dispatch ─────────────────────────────────────────────────

fn dispatchSgr(self: *VtParser) void {
    if (self.param_count == 0) {
        // ESC[m with no params = reset
        self.grid.resetPen();
        return;
    }

    var i: u8 = 0;
    while (i < self.param_count) {
        const p = self.params[i];
        // Group end: leader at `i` plus any colon sub-params that follow.
        // `4:3`, `58:2:r:g:b`, `38:5:n` form one group; `4;3` does not.
        var gend = i + 1;
        while (gend < self.param_count and self.param_sub[gend]) gend += 1;
        const has_sub = gend > i + 1;

        switch (p) {
            0 => self.grid.resetPen(),
            1 => self.grid.pen_attrs.bold = true,
            2 => self.grid.pen_attrs.dim = true,
            3 => self.grid.pen_attrs.italic = true,
            // 4 = underline; 4:0 = off, 4:1..5 = styled (curly/dotted/dashed —
            // degraded to a plain underline, which is the right fallback when
            // we don't render the style yet). Without the sub-param, plain on.
            4 => self.grid.pen_attrs.underline = if (has_sub) self.params[i + 1] != 0 else true,
            5 => self.grid.pen_attrs.blink = true,
            7 => self.grid.pen_attrs.inverse = true,
            8 => self.grid.pen_attrs.hidden = true,
            9 => self.grid.pen_attrs.strikethrough = true,
            22 => {
                self.grid.pen_attrs.bold = false;
                self.grid.pen_attrs.dim = false;
            },
            23 => self.grid.pen_attrs.italic = false,
            24 => self.grid.pen_attrs.underline = false,
            25 => self.grid.pen_attrs.blink = false,
            27 => self.grid.pen_attrs.inverse = false,
            28 => self.grid.pen_attrs.hidden = false,
            29 => self.grid.pen_attrs.strikethrough = false,
            // Standard foreground colors (30-37)
            30...37 => self.grid.pen_fg = .{ .indexed = @intCast(p - 30) },
            // Standard background colors (40-47)
            40...47 => self.grid.pen_bg = .{ .indexed = @intCast(p - 40) },
            39 => self.grid.pen_fg = .default, // default fg
            49 => self.grid.pen_bg = .default, // default bg
            // Bright foreground (90-97)
            90...97 => self.grid.pen_fg = .{ .indexed = @intCast(p - 90 + 8) },
            // Bright background (100-107)
            100...107 => self.grid.pen_bg = .{ .indexed = @intCast(p - 100 + 8) },
            // Extended color. Semicolon form (38;5;N / 38;2;R;G;B) advances via
            // parseExtendedColor; colon form (38:5:N / 38:2:cs:R:G:B) is one
            // group and is parsed within [i+1, gend).
            38 => {
                if (has_sub) {
                    self.parseExtendedColorColon(i + 1, gend, true);
                } else {
                    i = self.parseExtendedColor(i, true);
                    continue;
                }
            },
            48 => {
                if (has_sub) {
                    self.parseExtendedColorColon(i + 1, gend, false);
                } else {
                    i = self.parseExtendedColor(i, false);
                    continue;
                }
            },
            // 58/59 = underline color (set/default). We don't store an
            // underline color, but must CONSUME the colon sub-params so they
            // aren't misread as standalone SGRs (the visible garble). Falling
            // through to the group-advance below does exactly that.
            58, 59 => {},
            else => {}, // Unknown SGR param: ignore (group consumed below)
        }
        // Advance past the leader AND any colon sub-params of this group, so a
        // sub-param is never reinterpreted as its own SGR code.
        i = gend;
    }
}

/// Parse a colon-form extended color group `[gstart, gend)` where gstart points
/// at the type field: `2[:colorspace]:R:G:B` (truecolor) or `5:N` (256-color).
/// For truecolor the R/G/B are taken as the LAST three values of the group, so
/// it works whether or not the optional colorspace-id field is present.
fn parseExtendedColorColon(self: *VtParser, gstart: u8, gend: u8, is_fg: bool) void {
    if (gstart >= gend) return;
    switch (self.params[gstart]) {
        5 => {
            if (gstart + 1 >= gend) return;
            const idx: u8 = @intCast(@min(self.params[gstart + 1], 255));
            if (is_fg) self.grid.pen_fg = .{ .indexed = idx } else self.grid.pen_bg = .{ .indexed = idx };
        },
        2 => {
            if (gend - gstart < 4) return; // need at least 2:R:G:B
            const r: u8 = @intCast(@min(self.params[gend - 3], 255));
            const g: u8 = @intCast(@min(self.params[gend - 2], 255));
            const b_val: u8 = @intCast(@min(self.params[gend - 1], 255));
            if (is_fg) {
                self.grid.pen_fg = .{ .rgb = .{ .r = r, .g = g, .b = b_val } };
            } else {
                self.grid.pen_bg = .{ .rgb = .{ .r = r, .g = g, .b = b_val } };
            }
        },
        else => {},
    }
}

/// Parse extended color (256-color or truecolor).
/// Returns the new index to continue from.
fn parseExtendedColor(self: *VtParser, start: u8, is_fg: bool) u8 {
    var i = start + 1;
    if (i >= self.param_count) return i;

    const sub = self.params[i];
    switch (sub) {
        5 => { // 256-color: 38;5;N
            i += 1;
            if (i >= self.param_count) return i;
            const color_idx: u8 = @intCast(@min(self.params[i], 255));
            if (is_fg) {
                self.grid.pen_fg = .{ .indexed = color_idx };
            } else {
                self.grid.pen_bg = .{ .indexed = color_idx };
            }
            return i + 1;
        },
        2 => { // Truecolor: 38;2;R;G;B
            i += 1;
            if (i + 2 >= self.param_count) return i;
            const r: u8 = @intCast(@min(self.params[i], 255));
            const g: u8 = @intCast(@min(self.params[i + 1], 255));
            const b_val: u8 = @intCast(@min(self.params[i + 2], 255));
            if (is_fg) {
                self.grid.pen_fg = .{ .rgb = .{ .r = r, .g = g, .b = b_val } };
            } else {
                self.grid.pen_bg = .{ .rgb = .{ .r = r, .g = g, .b = b_val } };
            }
            return i + 3;
        },
        else => return i + 1,
    }
}

// ── Replay snapshot (hot-restart display memory) ─────────────────

/// Worst-case buffer size for `dumpReplaySnapshot` on a rows×cols grid:
/// per cell up to ~36B of attr reset+reapply, ~38B of truecolor fg+bg,
/// 4B of UTF-8; per row a CUP; plus a fixed epilogue.
pub fn replaySnapshotBufSize(rows: u16, cols: u16) usize {
    return @as(usize, rows) * (@as(usize, cols) * 80 + 24) + 256;
}

fn putBytes(buf: []u8, pos: *usize, s: []const u8) void {
    if (pos.* + s.len <= buf.len) {
        @memcpy(buf[pos.*..][0..s.len], s);
        pos.* += s.len;
    }
}

/// Serialize the visible screen + the parser's interaction modes as a VT
/// byte stream which, fed through a FRESH parser/grid of the same size,
/// reproduces the content, cursor, pen, scroll region, and modes.
///
/// This is the compositor hot-restart's "display memory": grid contents die
/// with the old process image (only PTY fds survive the exec), and an idle
/// app can't be relied on to repaint — Node/Ink (claude) swallows same-size
/// SIGWINCH entirely, which is why restored panes rendered blank until a
/// real resize. Replaying this stream needs no app cooperation at all.
///
/// Validation is inherent: the receiving end is the VT parser itself, so a
/// stale or corrupt snapshot degrades to garbled text — never a bad enum
/// tag or out-of-bounds write (the hazard a raw-Cell-memcpy format would
/// have had across two different binaries in ReleaseSafe).
///
/// Deliberately NOT captured: scrollback (separate persistence project),
/// the inactive alt/main screen backup, hyperlink table, and left/right
/// margins (DECSLRM). When `alt_screen` is set the stream opens with
/// `?1049h`, so the painted cells land in the alt buffer and a later
/// `?1049l` from the app falls back to an empty (not corrupt) main screen.
pub fn dumpReplaySnapshot(self: *const VtParser, buf: []u8) usize {
    const grid = self.grid;
    var pos: usize = 0;

    if (self.alt_screen) putBytes(buf, &pos, "\x1b[?1049h");
    // No autowrap while painting (every row starts with an explicit CUP),
    // clean pen, clear screen so trimmed blank cells stay default.
    putBytes(buf, &pos, "\x1b[?7l\x1b[0m\x1b[2J");

    var row: u16 = 0;
    while (row < grid.rows) : (row += 1) {
        pos += grid.dumpRowAnsi(row, buf[pos..]);
    }

    var tmp: [32]u8 = undefined;

    // Scroll region (emitted before cursor restore — DECSTBM homes it).
    if (grid.scroll_top != 0 or grid.scroll_bottom != grid.rows -| 1) {
        const s = std.fmt.bufPrint(&tmp, "\x1b[{d};{d}r", .{
            @as(u32, grid.scroll_top) + 1,
            @as(u32, grid.scroll_bottom) + 1,
        }) catch "";
        putBytes(buf, &pos, s);
    }

    // Pen, then saved cursor (DECSC), then the live cursor.
    pos += grid.dumpPenAnsi(buf[pos..]);
    if (grid.saved_cursor_row != 0 or grid.saved_cursor_col != 0) {
        const s = std.fmt.bufPrint(&tmp, "\x1b[{d};{d}H\x1b7", .{
            @as(u32, grid.saved_cursor_row) + 1,
            @as(u32, grid.saved_cursor_col) + 1,
        }) catch "";
        putBytes(buf, &pos, s);
    }
    const cur = std.fmt.bufPrint(&tmp, "\x1b[{d};{d}H", .{
        @as(u32, grid.cursor_row) + 1,
        @as(u32, grid.cursor_col) + 1,
    }) catch "";
    putBytes(buf, &pos, cur);

    // Modes. Parser defaults are the "off" state, so only "on" needs
    // emitting — except autowrap, which we disabled above for painting.
    putBytes(buf, &pos, if (grid.auto_wrap) "\x1b[?7h" else "\x1b[?7l");
    if (!self.cursor_visible) putBytes(buf, &pos, "\x1b[?25l");
    if (self.app_cursor_keys) putBytes(buf, &pos, "\x1b[?1h");
    if (self.bracketed_paste) putBytes(buf, &pos, "\x1b[?2004h");
    switch (self.mouse_tracking) {
        .none => {},
        .normal => putBytes(buf, &pos, "\x1b[?1000h"),
        .button_event => putBytes(buf, &pos, "\x1b[?1002h"),
        .any_event => putBytes(buf, &pos, "\x1b[?1003h"),
    }
    if (self.mouse_sgr) putBytes(buf, &pos, "\x1b[?1006h");
    if (self.alt_scroll) putBytes(buf, &pos, "\x1b[?1007h");
    if (self.g0_line_drawing) putBytes(buf, &pos, "\x1b(0");
    putBytes(buf, &pos, switch (grid.cursor_shape) {
        .block => "\x1b[2 q",
        .underline => "\x1b[4 q",
        .bar => "\x1b[6 q",
    });

    return pos;
}

// ── Tests ────────────────────────────────────────────────────────

test "plain text" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("Hello");

    try std.testing.expectEqual(@as(u21, 'H'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'e'), grid.cellAtConst(0, 1).char);
    try std.testing.expectEqual(@as(u21, 'l'), grid.cellAtConst(0, 2).char);
    try std.testing.expectEqual(@as(u21, 'l'), grid.cellAtConst(0, 3).char);
    try std.testing.expectEqual(@as(u21, 'o'), grid.cellAtConst(0, 4).char);
    try std.testing.expectEqual(@as(u16, 0), grid.cursor_row);
    try std.testing.expectEqual(@as(u16, 5), grid.cursor_col);
}

test "CR and LF" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("AB\r\nCD");

    try std.testing.expectEqual(@as(u21, 'A'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'B'), grid.cellAtConst(0, 1).char);
    try std.testing.expectEqual(@as(u21, 'C'), grid.cellAtConst(1, 0).char);
    try std.testing.expectEqual(@as(u21, 'D'), grid.cellAtConst(1, 1).char);
}

test "backspace" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("AB\x08C");

    // 'A' at 0, 'B' at 1, BS moves back to 1, 'C' overwrites 'B'
    try std.testing.expectEqual(@as(u21, 'A'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'C'), grid.cellAtConst(0, 1).char);
}

test "tab stops" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("A\tB");
    try std.testing.expectEqual(@as(u21, 'A'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'B'), grid.cellAtConst(0, 8).char);
}

test "CSI cursor movement" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // Move cursor to row 5, col 10 (1-based)
    parser.feed("\x1b[5;10H");
    try std.testing.expectEqual(@as(u16, 4), grid.cursor_row);
    try std.testing.expectEqual(@as(u16, 9), grid.cursor_col);

    // Cursor up 2
    parser.feed("\x1b[2A");
    try std.testing.expectEqual(@as(u16, 2), grid.cursor_row);

    // Cursor down 1
    parser.feed("\x1b[B");
    try std.testing.expectEqual(@as(u16, 3), grid.cursor_row);

    // Cursor forward 5
    parser.feed("\x1b[5C");
    try std.testing.expectEqual(@as(u16, 14), grid.cursor_col);

    // Cursor back 3
    parser.feed("\x1b[3D");
    try std.testing.expectEqual(@as(u16, 11), grid.cursor_col);
}

test "CSI cursor position home" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("Hello\x1b[H");
    try std.testing.expectEqual(@as(u16, 0), grid.cursor_row);
    try std.testing.expectEqual(@as(u16, 0), grid.cursor_col);
}

test "SGR basic attributes" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // Bold + italic on
    parser.feed("\x1b[1;3mA");
    const cell_a = grid.cellAtConst(0, 0);
    try std.testing.expect(cell_a.attrs.bold);
    try std.testing.expect(cell_a.attrs.italic);

    // Reset
    parser.feed("\x1b[0mB");
    const cell_b = grid.cellAtConst(0, 1);
    try std.testing.expect(!cell_b.attrs.bold);
    try std.testing.expect(!cell_b.attrs.italic);
}

test "malformed DCS with embedded ESC[ does not leak into CSI (v0.4.22 crash class)" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // A DCS body that embeds `ESC [ 31 m` (SGR red — would corrupt grid state
    // if it leaked into CSI param collection) plus stray text, properly
    // terminated by ST (ESC \), then a ground 'X'. Before the dcs_st_esc
    // guard the embedded ESC dropped into .escape → CSI. The whole DCS body
    // must be consumed silently, so 'X' lands at (0,0) with no red leak.
    parser.feed("\x1bP1$r\x1b[31mleak\x1b\\X");
    const x = grid.cellAtConst(0, 0);
    try std.testing.expectEqual(@as(u21, 'X'), x.char); // body produced NO output
    try std.testing.expect(!x.attrs.bold);

    // Parser must have returned cleanly to ground: a following SGR + char works.
    parser.feed("\x1b[1mY");
    try std.testing.expectEqual(@as(u21, 'Y'), grid.cellAtConst(0, 1).char);
    try std.testing.expect(grid.cellAtConst(0, 1).attrs.bold);
}

test "DCS terminated by BEL recovers to ground" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);
    parser.feed("\x1bPq#0;2;0;0;0\x07Z"); // sixel-ish DCS ended by BEL, then 'Z'
    try std.testing.expectEqual(@as(u21, 'Z'), grid.cellAtConst(0, 0).char);
}

test "CSI param overflow truncates without panic" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);
    // 25 params (cap is 16) — overflow must stop collecting, not crash.
    parser.feed("\x1b[1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1HQ");
    // CUP with params 1;1 homes the cursor; 'Q' lands at (0,0). No panic.
    try std.testing.expectEqual(@as(u21, 'Q'), grid.cellAtConst(0, 0).char);
}

test "OSC string over 256 bytes truncates without panic" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);
    var buf: [400]u8 = undefined;
    @memset(&buf, 'a');
    parser.feed("\x1b]0;"); // OSC set-title
    parser.feed(&buf); // 400-byte title — bounded buffer must truncate
    parser.feed("\x07W"); // BEL terminator, then ground 'W'
    try std.testing.expectEqual(@as(u21, 'W'), grid.cellAtConst(0, 0).char);
}

test "SGR standard colors" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // Red foreground (31), blue background (44)
    parser.feed("\x1b[31;44mX");
    const cell = grid.cellAtConst(0, 0);
    try std.testing.expectEqual(Grid.Color{ .indexed = 1 }, cell.fg);
    try std.testing.expectEqual(Grid.Color{ .indexed = 4 }, cell.bg);
}

test "SGR 256-color" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // 256-color foreground: index 208 (orange)
    parser.feed("\x1b[38;5;208mA");
    const cell = grid.cellAtConst(0, 0);
    try std.testing.expectEqual(Grid.Color{ .indexed = 208 }, cell.fg);
}

test "SGR truecolor" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // Truecolor foreground: RGB(255, 128, 0)
    parser.feed("\x1b[38;2;255;128;0mA");
    const cell = grid.cellAtConst(0, 0);
    try std.testing.expectEqual(Grid.Color{ .rgb = .{ .r = 255, .g = 128, .b = 0 } }, cell.fg);
}

test "erase display" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 5);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("ABCDE\r\nFGHIJ\r\nKLMNO");

    // ESC[2J — clear entire screen
    parser.feed("\x1b[2J");
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(1, 2).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(2, 4).char);
}

test "erase line" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 5);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("ABCDE");
    // Move cursor to column 2
    parser.feed("\x1b[1;3H");
    // ESC[K — erase from cursor to end of line (mode 0)
    parser.feed("\x1b[K");

    try std.testing.expectEqual(@as(u21, 'A'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'B'), grid.cellAtConst(0, 1).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 2).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 3).char);
}

test "scroll up and down" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 4);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    grid.cellAt(0, 0).char = 'A';
    grid.cellAt(1, 0).char = 'B';
    grid.cellAt(2, 0).char = 'C';

    // ESC[S — scroll up
    parser.feed("\x1b[S");
    try std.testing.expectEqual(@as(u21, 'B'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'C'), grid.cellAtConst(1, 0).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(2, 0).char);

    // ESC[T — scroll down
    parser.feed("\x1b[T");
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'B'), grid.cellAtConst(1, 0).char);
    try std.testing.expectEqual(@as(u21, 'C'), grid.cellAtConst(2, 0).char);
}

test "cursor save and restore via CSI" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("\x1b[5;10H"); // Move to (4,9)
    parser.feed("\x1b[s"); // Save
    parser.feed("\x1b[1;1H"); // Move to (0,0)
    parser.feed("\x1b[u"); // Restore

    try std.testing.expectEqual(@as(u16, 4), grid.cursor_row);
    try std.testing.expectEqual(@as(u16, 9), grid.cursor_col);
}

test "cursor save and restore via DEC" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("\x1b[5;10H"); // Move to (4,9)
    parser.feed("\x1b" ++ "7"); // ESC 7 — save
    parser.feed("\x1b[1;1H"); // Move to (0,0)
    parser.feed("\x1b" ++ "8"); // ESC 8 — restore

    try std.testing.expectEqual(@as(u16, 4), grid.cursor_row);
    try std.testing.expectEqual(@as(u16, 9), grid.cursor_col);
}

test "cursor visibility" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    try std.testing.expect(parser.cursor_visible);

    parser.feed("\x1b[?25l"); // Hide
    try std.testing.expect(!parser.cursor_visible);

    parser.feed("\x1b[?25h"); // Show
    try std.testing.expect(parser.cursor_visible);
}

test "alt screen preserves and restores main content" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("Hello"); // Write some text
    parser.feed("\x1b[5;10H"); // Move cursor

    parser.feed("\x1b[?1049h"); // Alt screen on
    try std.testing.expect(parser.alt_screen);
    // Screen should be cleared (alt screen is blank)
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 0).char);
    // Cursor should be at (0,0) on alt screen
    try std.testing.expectEqual(@as(u16, 0), grid.cursor_row);
    try std.testing.expectEqual(@as(u16, 0), grid.cursor_col);

    // Write something on the alt screen
    parser.feed("Alt!");

    parser.feed("\x1b[?1049l"); // Alt screen off
    try std.testing.expect(!parser.alt_screen);
    // Main screen content should be restored
    try std.testing.expectEqual(@as(u21, 'H'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'e'), grid.cellAtConst(0, 1).char);
    try std.testing.expectEqual(@as(u21, 'l'), grid.cellAtConst(0, 2).char);
    try std.testing.expectEqual(@as(u21, 'l'), grid.cellAtConst(0, 3).char);
    try std.testing.expectEqual(@as(u21, 'o'), grid.cellAtConst(0, 4).char);
    // Cursor should be restored to saved position (4, 9)
    try std.testing.expectEqual(@as(u16, 4), grid.cursor_row);
    try std.testing.expectEqual(@as(u16, 9), grid.cursor_col);
}

test "OSC title" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("\x1b]0;My Terminal Title\x07");
    const expected = "My Terminal Title";
    try std.testing.expectEqualSlices(u8, expected, parser.title[0..parser.title_len]);
}

test "SGR reset with no params" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("\x1b[1mA"); // Bold
    try std.testing.expect(grid.cellAtConst(0, 0).attrs.bold);

    parser.feed("\x1b[mB"); // Reset (no params)
    try std.testing.expect(!grid.cellAtConst(0, 1).attrs.bold);
}

test "multiple CSI params" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // Bold + underline + red fg + blue bg in one sequence
    parser.feed("\x1b[1;4;31;44mX");
    const cell = grid.cellAtConst(0, 0);
    try std.testing.expect(cell.attrs.bold);
    try std.testing.expect(cell.attrs.underline);
    try std.testing.expectEqual(Grid.Color{ .indexed = 1 }, cell.fg);
    try std.testing.expectEqual(Grid.Color{ .indexed = 4 }, cell.bg);
}

test "SGR colon sub-params: undercurl 4:3 underlines without garbling" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // nvim undercurl: ESC[4:3m must underline (style degraded), NOT abort to
    // ground (which would print "3m" literally) and NOT set italic.
    parser.feed("\x1b[4:3mX");
    const c = grid.cellAtConst(0, 0);
    try std.testing.expectEqual(@as(u21, 'X'), c.char); // 'X' landed at col 0 — no literal "3m"
    try std.testing.expect(c.attrs.underline);
    try std.testing.expect(!c.attrs.italic);
    try std.testing.expectEqual(@as(u16, 1), grid.cursor_col); // only one glyph advanced

    // 4:0 turns underline off.
    parser.feed("\x1b[4:0mY");
    try std.testing.expect(!grid.cellAtConst(0, 1).attrs.underline);
}

test "SGR colon sub-params: 58 underline-color is consumed, not misread" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // ESC[58:2:255:0:0m (set underline color) must be swallowed — fg/bg/attrs
    // unchanged, no spurious dim(2)/blink and no literal text.
    parser.feed("\x1b[58:2::255:0:0mZ");
    const c = grid.cellAtConst(0, 0);
    try std.testing.expectEqual(@as(u21, 'Z'), c.char);
    try std.testing.expectEqual(Grid.Color.default, c.fg);
    try std.testing.expectEqual(Grid.Color.default, c.bg);
    try std.testing.expect(!c.attrs.dim);
}

test "SGR colon truecolor 38:2 and 256 38:5 set fg" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // colon truecolor WITH colorspace id: 38:2:0:10:20:30 → rgb(10,20,30)
    parser.feed("\x1b[38:2:0:10:20:30mA");
    try std.testing.expectEqual(Grid.Color{ .rgb = .{ .r = 10, .g = 20, .b = 30 } }, grid.cellAtConst(0, 0).fg);

    // colon 256-color: 48:5:42 → bg indexed 42
    parser.feed("\x1b[48:5:42mB");
    try std.testing.expectEqual(Grid.Color{ .indexed = 42 }, grid.cellAtConst(0, 1).bg);
}

test "forceLeaveAltScreen recovers an orphaned alt screen" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // Enter the alt screen + draw (a TUI / SSH'd app), then the app dies WITHOUT
    // sending ESC[?1049l (broken pipe / SIGKILL).
    parser.feed("\x1b[?1049h\x1b[HGHOST");
    try std.testing.expect(parser.alt_screen);

    // Recovery: leave the orphaned alt screen. Both the parser flag AND the
    // grid must flip (else a later ESC[?1049h won't engage).
    parser.forceLeaveAltScreen();
    try std.testing.expect(!parser.alt_screen);
    try std.testing.expect(!grid.on_alt_screen);

    // A fresh ESC[?1049h must still work (no desync).
    parser.feed("\x1b[?1049h");
    try std.testing.expect(parser.alt_screen);
    try std.testing.expect(grid.on_alt_screen);
}

test "SU/SD/REP clamp huge counts (DoS guard #41)" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // These would loop 65535× unclamped (CPU DoS from pane content). They must
    // complete fast and leave the grid in a sane state — the assertion is that
    // we reach here at all (no hang) plus cursor stays in bounds.
    parser.feed("X\x1b[65535b"); // REP 65535 of 'X' → clamped to one screenful
    parser.feed("\x1b[65535S"); // SU 65535 → clamped to rows
    parser.feed("\x1b[65535T"); // SD 65535 → clamped to rows
    try std.testing.expect(grid.cursor_row < grid.rows);
    try std.testing.expect(grid.cursor_col < grid.cols);
}

test "SGR semicolon 4;3 stays two groups (underline + italic)" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // Regression: a SEMICOLON between 4 and 3 is two separate SGRs.
    parser.feed("\x1b[4;3mX");
    const c = grid.cellAtConst(0, 0);
    try std.testing.expect(c.attrs.underline);
    try std.testing.expect(c.attrs.italic);
}

test "scroll region" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 5, 4);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // Set scroll region to rows 2-4 (1-based)
    parser.feed("\x1b[2;4r");
    try std.testing.expectEqual(@as(u16, 1), grid.scroll_top);
    try std.testing.expectEqual(@as(u16, 3), grid.scroll_bottom);
    // Cursor should go home
    try std.testing.expectEqual(@as(u16, 0), grid.cursor_row);
    try std.testing.expectEqual(@as(u16, 0), grid.cursor_col);
}

// ── SIMD fast-path tests ────────────────────────────────────────

test "SIMD findNextSpecial — ESC at various positions" {
    // ESC at position 0
    try std.testing.expectEqual(@as(usize, 0), findNextSpecial("\x1bHello"));

    // ESC after a few chars
    try std.testing.expectEqual(@as(usize, 5), findNextSpecial("Hello\x1b[31m"));

    // ESC at position 16 (past one SIMD chunk)
    const buf16 = "0123456789ABCDEF\x1b";
    try std.testing.expectEqual(@as(usize, 16), findNextSpecial(buf16));

    // ESC at position 17 (in scalar fallback after one full chunk)
    const buf17 = "0123456789ABCDEFG\x1b";
    try std.testing.expectEqual(@as(usize, 17), findNextSpecial(buf17));
}

test "SIMD findNextSpecial — no special bytes (pure printable text)" {
    // Short buffer (< 16 bytes, scalar only)
    try std.testing.expectEqual(@as(usize, 5), findNextSpecial("Hello"));

    // Exactly 16 bytes
    try std.testing.expectEqual(@as(usize, 16), findNextSpecial("0123456789ABCDEF"));

    // 32 bytes (two full SIMD chunks)
    try std.testing.expectEqual(@as(usize, 32), findNextSpecial("0123456789ABCDEF0123456789ABCDEF"));

    // 20 bytes (one SIMD chunk + 4 scalar)
    try std.testing.expectEqual(@as(usize, 20), findNextSpecial("0123456789ABCDEFGHIJ"));
}

test "SIMD findNextSpecial — control chars other than ESC" {
    // Newline
    try std.testing.expectEqual(@as(usize, 3), findNextSpecial("ABC\n"));

    // Carriage return
    try std.testing.expectEqual(@as(usize, 0), findNextSpecial("\r"));

    // Tab
    try std.testing.expectEqual(@as(usize, 2), findNextSpecial("AB\tC"));

    // BEL
    try std.testing.expectEqual(@as(usize, 4), findNextSpecial("ABCD\x07"));
}

test "SIMD findNextSpecial — empty input" {
    try std.testing.expectEqual(@as(usize, 0), findNextSpecial(""));
}

test "SIMD fast-path — batched ground write produces same result as byte-by-byte" {
    const allocator = std.testing.allocator;

    // Reference: byte-by-byte through processByte
    var grid_ref = try Grid.init(allocator, 24, 80);
    defer grid_ref.deinit(allocator);
    var parser_ref = VtParser.init(allocator, &grid_ref);
    const text = "The quick brown fox jumps over the lazy dog!";
    for (text) |byte| {
        parser_ref.processByte(byte);
    }

    // Test: batched via feed() SIMD fast-path
    var grid_simd = try Grid.init(allocator, 24, 80);
    defer grid_simd.deinit(allocator);
    var parser_simd = VtParser.init(allocator, &grid_simd);
    parser_simd.feed(text);

    // Both grids must match
    try std.testing.expectEqual(grid_ref.cursor_row, grid_simd.cursor_row);
    try std.testing.expectEqual(grid_ref.cursor_col, grid_simd.cursor_col);
    for (0..text.len) |col| {
        const ref_cell = grid_ref.cellAtConst(0, @intCast(col));
        const simd_cell = grid_simd.cellAtConst(0, @intCast(col));
        try std.testing.expectEqual(ref_cell.char, simd_cell.char);
    }
}

/// Feed `input` through the bare state machine one byte at a time, then
/// through `feed` split in two at every position (a read boundary can fall
/// anywhere, including inside a CSI parameter string or a UTF-8 sequence), and
/// require the same grid, cursor, pen and parser state each time.
fn expectFeedMatchesStateMachine(input: []const u8) !void {
    const allocator = std.testing.allocator;
    const rows = 6;
    const cols = 20;

    var grid_ref = try Grid.init(allocator, rows, cols);
    defer grid_ref.deinit(allocator);
    var ref = VtParser.init(allocator, &grid_ref);
    for (input) |byte| ref.processByte(byte);

    var split: usize = 0;
    while (split <= input.len) : (split += 1) {
        var grid = try Grid.init(allocator, rows, cols);
        defer grid.deinit(allocator);
        var parser = VtParser.init(allocator, &grid);
        parser.feed(input[0..split]);
        parser.feed(input[split..]);

        errdefer std.debug.print("feed diverged from the state machine with the input split at byte {d}\n", .{split});
        try std.testing.expectEqual(ref.state, parser.state);
        try std.testing.expectEqual(ref.last_char, parser.last_char);
        try std.testing.expectEqual(ref.param_count, parser.param_count);
        try std.testing.expectEqual(ref.utf8_len, parser.utf8_len);
        try std.testing.expectEqual(grid_ref.cursor_row, grid.cursor_row);
        try std.testing.expectEqual(grid_ref.cursor_col, grid.cursor_col);
        try std.testing.expect(std.meta.eql(grid_ref.pen_fg, grid.pen_fg));
        try std.testing.expect(std.meta.eql(grid_ref.pen_bg, grid.pen_bg));
        try std.testing.expect(std.meta.eql(grid_ref.pen_attrs, grid.pen_attrs));
        for (grid_ref.cells, grid.cells, 0..) |want, got, idx| {
            if (!std.meta.eql(want, got)) {
                std.debug.print("cell {d}: want U+{X}, got U+{X}\n", .{ idx, want.char, got.char });
                return error.TestExpectedEqual;
            }
        }
    }
}

test "CSI parameter fast-path matches the state machine" {
    // The vtebench dense-cells shape: two 256-colour selects plus attributes.
    try expectFeedMatchesStateMachine("\x1b[38;5;102;48;5;353;1;3;4mA\x1b[38;5;103;48;5;352;1;3;4mB\x1b[0mC");
    // Cursor addressing, and a parameter string that ends the input.
    try expectFeedMatchesStateMachine("\x1b[3;7HG\x1b[2;2Hxy\x1b[4;1");
    // Colon sub-parameters, empty parameters, a leading separator.
    try expectFeedMatchesStateMachine("\x1b[38:2::10:20:30mA\x1b[4:3mB\x1b[;;1mC\x1b[:1mD\x1b[58:2:1:2:3;1mE");
    // More parameters than MAX_PARAMS, and a value that saturates u16.
    try expectFeedMatchesStateMachine("\x1b[1;2;3;4;5;6;7;8;9;10;11;12;13;14;15;16;17;18;19;20mA\x1b[99999999999;1mB");
    // Private prefix, intermediate byte, and bytes that abort the sequence.
    try expectFeedMatchesStateMachine("\x1b[?25l\x1b[2 qA\x1b[1;3\x18B\x1b[1;\x1b[7mC\x1b[12\nD");
}

test "UTF-8 fast-path matches the state machine" {
    // 2-, 3- and 4-byte sequences, a wide glyph, a combining mark.
    try expectFeedMatchesStateMachine("\u{e9}\u{436} \u{4f60}\u{597d} \u{1f389} e\u{301} ok");
    // A run long enough to wrap, with a wide glyph landing on the right margin.
    try expectFeedMatchesStateMachine("\u{436}\u{436}\u{436}\u{436}\u{436}\u{436}\u{436}\u{436}\u{436}\u{436}\u{436}\u{436}\u{436}\u{436}\u{436}\u{436}\u{436}\u{436}\u{436}\u{4f60}\u{597d}\u{4f60}");
    // Truncated at the end of input, in each position of a 4-byte sequence.
    try expectFeedMatchesStateMachine("a\xF0");
    try expectFeedMatchesStateMachine("a\xF0\x9F");
    try expectFeedMatchesStateMachine("a\xF0\x9F\x8E");
    // Malformed: lead then ASCII, lead then lead, stray continuation, invalid
    // lead bytes, an overlong form, a codepoint past U+10FFFF.
    try expectFeedMatchesStateMachine("\xC3A\xE4\xC3\xA9\xA9z\xF8\x88\xFFq\xC0\x80\xF4\x90\x80\x80!");
    // An escape sequence between the bytes of one character.
    try expectFeedMatchesStateMachine("\xE4\x1b[1m\xBD\xA0x");
    // Colour changes between non-ASCII characters, as a TUI emits them.
    try expectFeedMatchesStateMachine("\x1b[38;5;45m\u{2500}\u{2500}\x1b[48;2;1;2;3m\u{e0b0}\x1b[0m\u{f00c} \u{4f60}");
}

test "SIMD fast-path — mixed text and escapes" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // Text, then escape, then more text
    parser.feed("Hello\x1b[1mWorld");

    // "Hello" at cols 0-4
    try std.testing.expectEqual(@as(u21, 'H'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'o'), grid.cellAtConst(0, 4).char);
    try std.testing.expect(!grid.cellAtConst(0, 0).attrs.bold);

    // "World" at cols 5-9, bold
    try std.testing.expectEqual(@as(u21, 'W'), grid.cellAtConst(0, 5).char);
    try std.testing.expectEqual(@as(u21, 'd'), grid.cellAtConst(0, 9).char);
    try std.testing.expect(grid.cellAtConst(0, 5).attrs.bold);
}

test "OSC 9998 nested-teru Alt-forward announce toggles the flag" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    try std.testing.expect(!parser.nested_alt_forward);
    parser.feed("\x1b]9998;1\x07"); // inner teru claims Alt-forwarding
    try std.testing.expect(parser.nested_alt_forward);
    parser.feed("\x1b]9998;0\x07"); // inner detaches → release
    try std.testing.expect(!parser.nested_alt_forward);
}

// ── Agent protocol (OSC 9999) tests ─────────────────────────────

test "OSC 9999 agent event with BEL terminator" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // No agent event initially
    try std.testing.expect(parser.consumeAgentEvent() == null);

    // Feed an OSC 9999 sequence
    parser.feed("\x1b]9999;agent:start;name=backend-dev\x07");

    // Should have an agent event
    const payload = parser.consumeAgentEvent() orelse return error.ExpectedAgentEvent;
    try std.testing.expectEqualStrings("agent:start;name=backend-dev", payload);

    // Second consume returns null (already consumed)
    try std.testing.expect(parser.consumeAgentEvent() == null);
}

test "OSC 9999 agent event with ESC backslash terminator" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("\x1b]9999;agent:status;state=working;progress=0.5\x1b");

    const payload = parser.consumeAgentEvent() orelse return error.ExpectedAgentEvent;
    try std.testing.expectEqualStrings("agent:status;state=working;progress=0.5", payload);
}

test "OSC 9999 does not interfere with regular OSC title" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // Regular title OSC
    parser.feed("\x1b]0;My Title\x07");
    try std.testing.expectEqualSlices(u8, "My Title", parser.title[0..parser.title_len]);
    try std.testing.expect(parser.consumeAgentEvent() == null);

    // Agent OSC — should not affect title
    parser.feed("\x1b]9999;agent:start;name=test\x07");
    try std.testing.expectEqualSlices(u8, "My Title", parser.title[0..parser.title_len]);
    try std.testing.expect(parser.consumeAgentEvent() != null);
}

test "OSC 9999 interleaved with text" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // Text, then agent event, then more text
    parser.feed("Hello\x1b]9999;agent:task;task=Building\x07World");

    // Text should be written to grid
    try std.testing.expectEqual(@as(u21, 'H'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'o'), grid.cellAtConst(0, 4).char);
    try std.testing.expectEqual(@as(u21, 'W'), grid.cellAtConst(0, 5).char);

    // Agent event should be captured
    const payload = parser.consumeAgentEvent() orelse return error.ExpectedAgentEvent;
    try std.testing.expectEqualStrings("agent:task;task=Building", payload);
}

// ── UTF-8 decoding tests ────────────────────────────────────────

test "UTF-8 2-byte sequence (é = U+00E9)" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // é = 0xC3 0xA9
    parser.feed(&[_]u8{ 0xC3, 0xA9 });
    try std.testing.expectEqual(@as(u21, 0x00E9), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u16, 1), grid.cursor_col);
}

test "UTF-8 3-byte sequence (→ = U+2192)" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // → = 0xE2 0x86 0x92
    parser.feed(&[_]u8{ 0xE2, 0x86, 0x92 });
    try std.testing.expectEqual(@as(u21, 0x2192), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u16, 1), grid.cursor_col);
}

test "UTF-8 4-byte sequence (U+1F600 grinning face)" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // U+1F600 = 0xF0 0x9F 0x98 0x80 — a wide emoji: two display columns.
    parser.feed(&[_]u8{ 0xF0, 0x9F, 0x98, 0x80 });
    try std.testing.expectEqual(@as(u21, 0x1F600), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 0), grid.cellAtConst(0, 1).char); // wide-glyph trailer
    try std.testing.expectEqual(@as(u16, 2), grid.cursor_col);
}

test "UTF-8 mixed ASCII and multi-byte" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // "Héllo" — H (ASCII), é (2-byte), l, l, o (ASCII)
    parser.feed("H\xC3\xA9llo");
    try std.testing.expectEqual(@as(u21, 'H'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 0x00E9), grid.cellAtConst(0, 1).char);
    try std.testing.expectEqual(@as(u21, 'l'), grid.cellAtConst(0, 2).char);
    try std.testing.expectEqual(@as(u21, 'l'), grid.cellAtConst(0, 3).char);
    try std.testing.expectEqual(@as(u21, 'o'), grid.cellAtConst(0, 4).char);
    try std.testing.expectEqual(@as(u16, 5), grid.cursor_col);
}

test "UTF-8 decodeUtf8 standalone" {
    // 2-byte: é (U+00E9)
    try std.testing.expectEqual(@as(u21, 0x00E9), decodeUtf8(&[_]u8{ 0xC3, 0xA9 }));
    // 3-byte: → (U+2192)
    try std.testing.expectEqual(@as(u21, 0x2192), decodeUtf8(&[_]u8{ 0xE2, 0x86, 0x92 }));
    // 4-byte: U+1F600
    try std.testing.expectEqual(@as(u21, 0x1F600), decodeUtf8(&[_]u8{ 0xF0, 0x9F, 0x98, 0x80 }));
    // Invalid length returns replacement char
    try std.testing.expectEqual(@as(u21, 0xFFFD), decodeUtf8(&[_]u8{0xFF}));
}

test "SIMD findNextSpecial stops at high bytes" {
    // Byte 0x80 at position 3 — SIMD must stop there
    try std.testing.expectEqual(@as(usize, 3), findNextSpecial("ABC\x80"));
    // All ASCII printable — no stop
    try std.testing.expectEqual(@as(usize, 5), findNextSpecial("Hello"));
    // 0xC3 at position 0
    try std.testing.expectEqual(@as(usize, 0), findNextSpecial("\xC3\xA9"));
    // Mixed: 5 ASCII then UTF-8 lead byte
    try std.testing.expectEqual(@as(usize, 5), findNextSpecial("Hello\xC3\xA9"));
    // 0x7F is below 0x80 — treated as printable by SIMD fast-path
    try std.testing.expectEqual(@as(usize, 3), findNextSpecial("AB\x7F"));
    // 0x80 at position 2 — should stop (UTF-8 continuation byte territory)
    try std.testing.expectEqual(@as(usize, 2), findNextSpecial("AB\x80"));
}

// ── Issue 2: Missing VT sequence tests ─────────────────────────

test "CSI L — insert lines" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 4, 4);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // Fill rows: A, B, C, D
    grid.cellAt(0, 0).char = 'A';
    grid.cellAt(1, 0).char = 'B';
    grid.cellAt(2, 0).char = 'C';
    grid.cellAt(3, 0).char = 'D';

    // Move cursor to row 2 (1-based), insert 1 line
    parser.feed("\x1b[2;1H\x1b[L");

    // Row 1 should now be blank (inserted), B moves to row 2, C to row 3
    try std.testing.expectEqual(@as(u21, 'A'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(1, 0).char);
    try std.testing.expectEqual(@as(u21, 'B'), grid.cellAtConst(2, 0).char);
    try std.testing.expectEqual(@as(u21, 'C'), grid.cellAtConst(3, 0).char);
}

test "CSI M — delete lines" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 4, 4);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    grid.cellAt(0, 0).char = 'A';
    grid.cellAt(1, 0).char = 'B';
    grid.cellAt(2, 0).char = 'C';
    grid.cellAt(3, 0).char = 'D';

    // Move cursor to row 2, delete 1 line
    parser.feed("\x1b[2;1H\x1b[M");

    try std.testing.expectEqual(@as(u21, 'A'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'C'), grid.cellAtConst(1, 0).char);
    try std.testing.expectEqual(@as(u21, 'D'), grid.cellAtConst(2, 0).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(3, 0).char);
}

test "CSI P — delete characters" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 5);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("ABCDE");
    // Move to col 2, delete 2 chars
    parser.feed("\x1b[1;3H\x1b[2P");

    try std.testing.expectEqual(@as(u21, 'A'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'B'), grid.cellAtConst(0, 1).char);
    try std.testing.expectEqual(@as(u21, 'E'), grid.cellAtConst(0, 2).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 3).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 4).char);
}

test "CSI @ — insert blank characters" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 5);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("ABCDE");
    // Move to col 2, insert 2 blanks
    parser.feed("\x1b[1;3H\x1b[2@");

    try std.testing.expectEqual(@as(u21, 'A'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'B'), grid.cellAtConst(0, 1).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 2).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 3).char);
    try std.testing.expectEqual(@as(u21, 'C'), grid.cellAtConst(0, 4).char);
}

test "CSI X — erase characters" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 5);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("ABCDE");
    // Move to col 1, erase 3 chars
    parser.feed("\x1b[1;2H\x1b[3X");

    try std.testing.expectEqual(@as(u21, 'A'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 1).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 2).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 3).char);
    try std.testing.expectEqual(@as(u21, 'E'), grid.cellAtConst(0, 4).char);
}

test "CSI b — repeat last character" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 10);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("X\x1b[4b");

    try std.testing.expectEqual(@as(u21, 'X'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'X'), grid.cellAtConst(0, 1).char);
    try std.testing.expectEqual(@as(u21, 'X'), grid.cellAtConst(0, 2).char);
    try std.testing.expectEqual(@as(u21, 'X'), grid.cellAtConst(0, 3).char);
    try std.testing.expectEqual(@as(u21, 'X'), grid.cellAtConst(0, 4).char);
    try std.testing.expectEqual(@as(u16, 5), grid.cursor_col);
}

test "CSI ED/EL out-of-range mode does not crash (clamped, no-op)" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 10);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("Z"); // 'Z' at (0,0)
    // A hostile/garbled `ESC[999J` / `ESC[300K` would panic the old `u8`
    // @intCast in ReleaseSafe (cast truncated bits). Clamped, they fall into
    // the clear* `else => {}` branch (xterm ignores unknown ED/EL modes), so
    // reaching the assertion below at all proves no crash, and 'Z' survives.
    parser.feed("\x1b[999J");
    parser.feed("\x1b[300K");
    try std.testing.expectEqual(@as(u21, 'Z'), grid.cellAtConst(0, 0).char);
}

test "CSI backtick — HPA (same as CHA)" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("\x1b[15`");
    try std.testing.expectEqual(@as(u16, 14), grid.cursor_col);
}

test "bracketed paste mode" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    try std.testing.expect(!parser.bracketed_paste);
    parser.feed("\x1b[?2004h");
    try std.testing.expect(parser.bracketed_paste);
    parser.feed("\x1b[?2004l");
    try std.testing.expect(!parser.bracketed_paste);
}

test "application cursor keys mode" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    try std.testing.expect(!parser.app_cursor_keys);
    parser.feed("\x1b[?1h");
    try std.testing.expect(parser.app_cursor_keys);
    parser.feed("\x1b[?1l");
    try std.testing.expect(!parser.app_cursor_keys);
}

test "auto-wrap mode" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    try std.testing.expect(parser.auto_wrap); // on by default
    parser.feed("\x1b[?7l");
    try std.testing.expect(!parser.auto_wrap);
    try std.testing.expect(!grid.auto_wrap); // mirrored to the grid
    parser.feed("\x1b[?7h");
    try std.testing.expect(parser.auto_wrap);
    try std.testing.expect(grid.auto_wrap);
}

test "auto-wrap off overwrites last column without wrapping" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // DECAWM off, cursor to last column (CUP row 1, col 80 → 0-indexed 0,79).
    parser.feed("\x1b[?7l\x1b[1;80H");
    parser.feed("ABC");
    // No wrap: cursor stays on row 0; the last column holds the final char.
    try std.testing.expectEqual(@as(u16, 0), grid.cursor_row);
    try std.testing.expectEqual(@as(u21, 'C'), grid.cellAtConst(0, 79).char);

    // Sanity: with autowrap back on, the same overflow wraps to the next row.
    parser.feed("\x1b[?7h\x1b[1;80H");
    parser.feed("XY");
    try std.testing.expectEqual(@as(u16, 1), grid.cursor_row);
}

test "DECRQM reports mode state; DECSTR soft-resets" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    const Cap = struct {
        buf: [128]u8 = undefined,
        len: usize = 0,
        fn cb(data: []const u8, ctx: ?*anyopaque) void {
            const c: *@This() = @ptrCast(@alignCast(ctx.?));
            const n = @min(data.len, c.buf.len - c.len);
            @memcpy(c.buf[c.len..][0..n], data[0..n]);
            c.len += n;
        }
    };
    var cap = Cap{};
    parser.response_fn = Cap.cb;
    parser.response_ctx = &cap;

    // Enable bracketed paste, then DECRQM (? 2004 $ p) must report "set" (1).
    parser.feed("\x1b[?2004h");
    parser.feed("\x1b[?2004$p");
    try std.testing.expectEqualStrings("\x1b[?2004;1$y", cap.buf[0..cap.len]);

    // DECSTR (! p) soft-resets bracketed paste; DECRQM then reports "reset" (2).
    cap.len = 0;
    parser.feed("\x1b[!p");
    try std.testing.expect(!parser.bracketed_paste);
    parser.feed("\x1b[?2004$p");
    try std.testing.expectEqualStrings("\x1b[?2004;2$y", cap.buf[0..cap.len]);
}

test "unknown CSI sequences are silently absorbed" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // Feed some unknown CSI sequences — should not produce text
    parser.feed("\x1b[?12h"); // cursor blink (absorbed)
    parser.feed("\x1b[?1006h"); // SGR mouse (absorbed)
    parser.feed("\x1b[999Z"); // unknown final 'Z'
    parser.feed("OK");

    // Only "OK" should appear in the grid
    try std.testing.expectEqual(@as(u21, 'O'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'K'), grid.cellAtConst(0, 1).char);
    try std.testing.expectEqual(@as(u16, 2), grid.cursor_col);
}

test "DECSCUSR: cursor shape block" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // ESC[ 2 SP q -> steady block
    parser.feed("\x1b[2 q");
    try std.testing.expectEqual(Grid.CursorShape.block, grid.cursor_shape);
}

test "DECSCUSR: cursor shape underline" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // ESC[ 4 SP q -> steady underline
    parser.feed("\x1b[4 q");
    try std.testing.expectEqual(Grid.CursorShape.underline, grid.cursor_shape);
}

test "DECSCUSR: cursor shape bar" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // ESC[ 6 SP q -> steady bar
    parser.feed("\x1b[6 q");
    try std.testing.expectEqual(Grid.CursorShape.bar, grid.cursor_shape);
}

test "DECSCUSR: cursor shape blinking variants" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // 0 -> block (default)
    parser.feed("\x1b[0 q");
    try std.testing.expectEqual(Grid.CursorShape.block, grid.cursor_shape);

    // 3 -> blinking underline
    parser.feed("\x1b[3 q");
    try std.testing.expectEqual(Grid.CursorShape.underline, grid.cursor_shape);

    // 5 -> blinking bar
    parser.feed("\x1b[5 q");
    try std.testing.expectEqual(Grid.CursorShape.bar, grid.cursor_shape);

    // 1 -> blinking block
    parser.feed("\x1b[1 q");
    try std.testing.expectEqual(Grid.CursorShape.block, grid.cursor_shape);
}

test "BEL sets bell flag" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    try std.testing.expect(!grid.bell);
    parser.feed("\x07");
    try std.testing.expect(grid.bell);

    // Clearing and re-triggering
    grid.bell = false;
    parser.feed("Hello\x07");
    try std.testing.expect(grid.bell);
}

test "OSC 0 sets title and title_changed flag" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    try std.testing.expect(!parser.title_changed);

    // OSC 0 ; title BEL
    parser.feed("\x1b]0;my window title\x07");
    try std.testing.expect(parser.title_changed);
    try std.testing.expectEqual(@as(u16, 15), parser.title_len);
    try std.testing.expectEqualSlices(u8, "my window title", parser.title[0..parser.title_len]);

    // Clear flag and send another title
    parser.title_changed = false;
    parser.feed("\x1b]0;new title\x07");
    try std.testing.expect(parser.title_changed);
    try std.testing.expectEqualSlices(u8, "new title", parser.title[0..parser.title_len]);
}

test "OSC 52: a multi-screen selection survives — the 3 KB ceiling dropped it silently" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // 12 KB — one screenful of a wide pane, and four times the old cap. This
    // is the regression: a nested `teru -n` over SSH relays its selection as
    // OSC 52, and anything past ~3 KB used to be dropped mid-parse, leaving
    // the clipboard on its PREVIOUS contents with no error at either end.
    const text = try allocator.alloc(u8, 12 * 1024);
    defer allocator.free(text);
    for (text, 0..) |*c, i| c.* = 'a' + @as(u8, @intCast(i % 26));

    const Enc = std.base64.standard.Encoder;
    const b64 = try allocator.alloc(u8, Enc.calcSize(text.len));
    defer allocator.free(b64);
    _ = Enc.encode(b64, text);

    const seq = try std.mem.concat(allocator, u8, &.{ "\x1b]52;c;", b64, "\x1b\\" });
    defer allocator.free(seq);
    parser.feed(seq);

    try std.testing.expect(parser.clipboard_changed);
    try std.testing.expectEqual(text.len, parser.clipboard_len);
    try std.testing.expectEqualSlices(u8, text, parser.clipboard_buf[0..parser.clipboard_len]);
}

test "OSC 52: sender and receiver agree on the limit, so a copy never half-arrives" {
    // tui.zig::copySelectionOsc52 reads at most MAX_OSC52_TEXT and refuses
    // anything longer rather than truncating. The accumulation buffer must
    // therefore hold the base64 of a full-size payload plus its `52;c;`
    // prefix, or the parser would clip a copy the sender considered valid.
    const max_b64 = ((MAX_OSC52_TEXT + 2) / 3) * 4;
    try std.testing.expect(MAX_OSC_BUF >= max_b64 + "52;c;".len);
    // And the decode target must hold what that base64 expands back to.
    const dummy: VtParser = .{ .grid = undefined, .allocator = undefined };
    try std.testing.expectEqual(MAX_OSC52_TEXT, dummy.clipboard_buf.len);
}

test "OSC 52: an oversize payload is dropped, never truncated into the clipboard" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // Seed a known clipboard, then feed a payload past the cap. Half a
    // selection silently replacing a good one is worse than a no-op.
    parser.feed("\x1b]52;c;" ++ "aGVsbG8=" ++ "\x1b\\"); // "hello"
    try std.testing.expectEqualSlices(u8, "hello", parser.clipboard_buf[0..parser.clipboard_len]);
    parser.clipboard_changed = false;

    const huge = try allocator.alloc(u8, MAX_OSC52_TEXT * 2);
    defer allocator.free(huge);
    @memset(huge, 'z');
    const Enc = std.base64.standard.Encoder;
    const b64 = try allocator.alloc(u8, Enc.calcSize(huge.len));
    defer allocator.free(b64);
    _ = Enc.encode(b64, huge);
    const seq = try std.mem.concat(allocator, u8, &.{ "\x1b]52;c;", b64, "\x1b\\" });
    defer allocator.free(seq);
    parser.feed(seq);

    try std.testing.expect(!parser.clipboard_changed);
    try std.testing.expectEqualSlices(u8, "hello", parser.clipboard_buf[0..parser.clipboard_len]);
}

test "OSC 133 A/B/C/D parsing" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // A mark (prompt start)
    parser.feed("\x1b]133;A\x07");
    try std.testing.expectEqual(Grid.PromptMark.prompt_start, grid.row_meta[0].prompt_mark);

    // Move cursor down
    grid.cursor_row = 1;
    parser.feed("\x1b]133;B\x07");
    try std.testing.expectEqual(Grid.PromptMark.input_start, grid.row_meta[1].prompt_mark);

    grid.cursor_row = 2;
    parser.feed("\x1b]133;C\x07");
    try std.testing.expectEqual(Grid.PromptMark.output_start, grid.row_meta[2].prompt_mark);

    grid.cursor_row = 5;
    parser.feed("\x1b]133;D;0\x07");
    try std.testing.expectEqual(Grid.PromptMark.output_end, grid.row_meta[5].prompt_mark);
    try std.testing.expectEqual(@as(?u8, 0), grid.row_meta[5].exit_code);
}

test "OSC 133 D exit code extraction" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // Exit code 0 (success)
    grid.cursor_row = 0;
    parser.feed("\x1b]133;D;0\x07");
    try std.testing.expectEqual(@as(?u8, 0), grid.row_meta[0].exit_code);

    // Exit code 1 (failure)
    grid.cursor_row = 1;
    parser.feed("\x1b]133;D;1\x07");
    try std.testing.expectEqual(@as(?u8, 1), grid.row_meta[1].exit_code);

    // Exit code 127
    grid.cursor_row = 2;
    parser.feed("\x1b]133;D;127\x07");
    try std.testing.expectEqual(@as(?u8, 127), grid.row_meta[2].exit_code);

    // D without exit code
    grid.cursor_row = 3;
    parser.feed("\x1b]133;D\x07");
    try std.testing.expectEqual(Grid.PromptMark.output_end, grid.row_meta[3].prompt_mark);
    try std.testing.expectEqual(@as(?u8, null), grid.row_meta[3].exit_code);

    // D with aid= suffix: "D;0;aid=12345"
    grid.cursor_row = 4;
    parser.feed("\x1b]133;D;0;aid=12345\x07");
    try std.testing.expectEqual(@as(?u8, 0), grid.row_meta[4].exit_code);
}

test "OSC 133 marks do not interfere with text" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // Interleave text with OSC 133 marks
    parser.feed("$ ");
    parser.feed("\x1b]133;A\x07");
    parser.feed("ls");

    try std.testing.expectEqual(@as(u21, '$'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 1).char);
    try std.testing.expectEqual(@as(u21, 'l'), grid.cellAtConst(0, 2).char);
    try std.testing.expectEqual(@as(u21, 's'), grid.cellAtConst(0, 3).char);
    try std.testing.expectEqual(Grid.PromptMark.prompt_start, grid.row_meta[0].prompt_mark);
}

test "DECLRMM: tmux vertical split simulation" {
    // tmux uses smglr from terminfo: ESC[?69h ESC[%i%p1%d;%p2%ds
    // This enables DECLRMM, then sets left/right margins via DECSLRM.
    // tmux draws each pane by: set margins for that pane, CUP to position, write text.
    // Characters must stay within their pane's column range.
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 10, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // Step 1: Enable DECLRMM (left/right margin mode)
    parser.feed("\x1b[?69h");
    try std.testing.expect(grid.margins_enabled);

    // Step 2: Set left pane margins (cols 1-40, 1-based → 0-39 in 0-based)
    // smglr: ESC[%i%p1%d;%p2%ds — %i increments params, so tmux sends 1-based
    parser.feed("\x1b[1;40s");
    try std.testing.expectEqual(@as(u16, 0), grid.left_margin);
    try std.testing.expectEqual(@as(usize, 40), grid.right_margin);

    // Step 3: Position cursor and write left pane content
    parser.feed("\x1b[1;1H"); // CUP to row 1, col 1 (1-based)
    parser.feed("LLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLL"); // 38 L's — should fit in cols 0-39

    // Step 4: Set right pane margins (cols 42-80, 1-based → 41-79 in 0-based)
    parser.feed("\x1b[42;80s");

    // Step 5: Position cursor and write right pane content
    parser.feed("\x1b[1;42H"); // CUP to row 1, col 42 (1-based)
    parser.feed("RRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRR"); // 40 R's

    // Verify: L's should only be in columns 0-37
    var col: u16 = 0;
    while (col < 38) : (col += 1) {
        try std.testing.expectEqual(@as(u21, 'L'), grid.cellAtConst(0, col).char);
    }

    // Verify: No L's past column 39 (right margin of left pane)
    col = 40;
    while (col < 80) : (col += 1) {
        const ch = grid.cellAtConst(0, col).char;
        try std.testing.expect(ch != 'L');
    }

    // Verify: R's should start at column 41 (left margin of right pane)
    const first_r = grid.cellAtConst(0, 41).char;
    try std.testing.expectEqual(@as(u21, 'R'), first_r);

    // Verify: No R's in left pane area (cols 0-39)
    col = 0;
    while (col < 40) : (col += 1) {
        const ch = grid.cellAtConst(0, col).char;
        try std.testing.expect(ch != 'R');
    }
}

test "DECLRMM: writeGroundBatch wraps at right margin" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 10, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // Enable DECLRMM and set narrow margins (cols 1-10)
    parser.feed("\x1b[?69h");
    parser.feed("\x1b[1;10s");

    // Position at start and write more chars than fit
    parser.feed("\x1b[1;1H");
    parser.feed("ABCDEFGHIJKLMNO"); // 15 chars, only 10 fit per line

    // First line: chars in cols 0-9
    try std.testing.expectEqual(@as(u21, 'A'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'J'), grid.cellAtConst(0, 9).char);

    // Should NOT bleed past col 9
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 10).char);

    // Second line: wrapped chars in cols 0-4 (K,L,M,N,O)
    try std.testing.expectEqual(@as(u21, 'K'), grid.cellAtConst(1, 0).char);
    try std.testing.expectEqual(@as(u21, 'O'), grid.cellAtConst(1, 4).char);
}

test "DECLRMM: CUB/CUF respect margin boundaries" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 10, 80);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // Enable margins cols 20-60 (1-based: 21;60)
    parser.feed("\x1b[?69h");
    parser.feed("\x1b[21;60s");

    // CUP to inside margins, then CUF should stop at right margin
    parser.feed("\x1b[1;30H"); // col 29 (0-based), inside margins
    parser.feed("\x1b[100C"); // CUF 100 — should stop at col 59 (right margin - 1)
    try std.testing.expectEqual(@as(u16, 59), grid.cursor_col);

    // CUB from inside margins should stop at left margin
    parser.feed("\x1b[100D"); // CUB 100 — should stop at col 20 (left margin)
    try std.testing.expectEqual(@as(u16, 20), grid.cursor_col);

    // CUP to outside margins (col 5), CUB should go to 0, not left margin
    parser.feed("\x1b[1;6H"); // col 5 (0-based)
    parser.feed("\x1b[3D"); // CUB 3 — should go to col 2, not clamp at 20
    try std.testing.expectEqual(@as(u16, 2), grid.cursor_col);

    // CUP to outside margins (col 70), CUF should go to 79, not right margin
    parser.feed("\x1b[1;71H"); // col 70 (0-based)
    parser.feed("\x1b[100C"); // CUF 100 — should go to col 79
    try std.testing.expectEqual(@as(u16, 79), grid.cursor_col);
}

test "writeGroundBatch: writing onto a stale wide-glyph trailer must not eat the narrow cell before it" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 4, 20);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);
    // Inconsistent leftover state: a real narrow char at col 4 and a stale
    // wide-glyph trailer (char==0) at col 5 with NO width-2 lead at col 4 —
    // the kind of residue a redraw can land on after earlier wide-glyph output.
    grid.cellAt(0, 4).char = 't';
    grid.cellAt(0, 5).char = 0;
    // Cursor jumps straight to col 5 (CUP) and writes 'i' onto the trailer.
    parser.feed("\x1b[1;6H");
    parser.feed("i");
    // The narrow 't' at col 4 is NOT an orphaned wide lead — it must survive.
    try std.testing.expectEqual(@as(u21, 't'), grid.cellAtConst(0, 4).char);
    try std.testing.expectEqual(@as(u21, 'i'), grid.cellAtConst(0, 5).char);
    // And a REAL orphaned wide lead must still be cleaned: 你 (width 2) at
    // col 10 leaves a trailer at col 11; overwriting the trailer blanks the lead.
    grid.cursor_row = 0;
    grid.cursor_col = 10;
    grid.write(0x4F60); // 你 → lead col10, trailer col11
    parser.feed("\x1b[1;12H"); // cursor col 11 (the trailer)
    parser.feed("z");
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 10).char); // lead blanked
    try std.testing.expectEqual(@as(u21, 'z'), grid.cellAtConst(0, 11).char);
}

test "dumpReplaySnapshot: roundtrip restores cells, cursor, pen, and modes" {
    const allocator = std.testing.allocator;
    var grid_a = try Grid.init(allocator, 6, 20);
    defer grid_a.deinit(allocator);
    var pa = VtParser.init(allocator, &grid_a);
    pa.feed("plain \x1b[1;31mBOLDRED\x1b[0m\r\n");
    pa.feed("line2 \x1b[44mbluebg\x1b[0m and \x1b[4;38;5;208munder\x1b[0m\r\n");
    pa.feed("wide: \xe4\xbd\xa0\xe5\xa5\xbd end"); // 你好 — wide glyphs + trailers
    pa.feed("\x1b[?25l\x1b[?2004h\x1b[?1002h\x1b[?1006h\x1b[?1h");
    pa.feed("\x1b[38;2;10;200;30m"); // pen: truecolor green
    pa.feed("\x1b[3;5H"); // park the cursor mid-screen

    var sbuf: [32768]u8 = undefined;
    const n = pa.dumpReplaySnapshot(&sbuf);
    try std.testing.expect(n > 0);

    var grid_b = try Grid.init(allocator, 6, 20);
    defer grid_b.deinit(allocator);
    var pb = VtParser.init(allocator, &grid_b);
    pb.feed(sbuf[0..n]);

    for (0..6) |r| {
        for (0..20) |c| {
            const ca = grid_a.cellAtConst(@intCast(r), @intCast(c));
            const cb = grid_b.cellAtConst(@intCast(r), @intCast(c));
            const same = ca.char == cb.char and std.meta.eql(ca.fg, cb.fg) and
                std.meta.eql(ca.bg, cb.bg) and
                @as(u8, @bitCast(ca.attrs)) == @as(u8, @bitCast(cb.attrs));
            try std.testing.expect(same);
        }
    }
    try std.testing.expectEqual(grid_a.cursor_row, grid_b.cursor_row);
    try std.testing.expectEqual(grid_a.cursor_col, grid_b.cursor_col);
    try std.testing.expect(std.meta.eql(grid_a.pen_fg, grid_b.pen_fg));
    try std.testing.expectEqual(pa.cursor_visible, pb.cursor_visible);
    try std.testing.expectEqual(pa.bracketed_paste, pb.bracketed_paste);
    try std.testing.expectEqual(pa.app_cursor_keys, pb.app_cursor_keys);
    try std.testing.expectEqual(pa.mouse_tracking, pb.mouse_tracking);
    try std.testing.expectEqual(pa.mouse_sgr, pb.mouse_sgr);
}

test "dumpReplaySnapshot: alt-screen pane replays into the alt buffer" {
    const allocator = std.testing.allocator;
    var grid_a = try Grid.init(allocator, 5, 16);
    defer grid_a.deinit(allocator);
    var pa = VtParser.init(allocator, &grid_a);
    pa.feed("main content");
    pa.feed("\x1b[?1049h\x1b[2J\x1b[HALT SCREEN UI\x1b[?1000h");

    var sbuf: [16384]u8 = undefined;
    const n = pa.dumpReplaySnapshot(&sbuf);

    var grid_b = try Grid.init(allocator, 5, 16);
    defer grid_b.deinit(allocator);
    var pb = VtParser.init(allocator, &grid_b);
    pb.feed(sbuf[0..n]);

    try std.testing.expect(pb.alt_screen);
    try std.testing.expectEqual(pa.mouse_tracking, pb.mouse_tracking);
    // The visible (alt) content survives the roundtrip…
    try std.testing.expectEqual(@as(u21, 'A'), grid_b.cellAtConst(0, 0).char);
    // …and leaving the alt screen falls back to a clean (empty) main screen,
    // not a corrupt one.
    pb.feed("\x1b[?1049l");
    try std.testing.expect(!pb.alt_screen);
    try std.testing.expectEqual(@as(u21, ' '), grid_b.cellAtConst(0, 0).char);
}

test "dumpReplaySnapshot: scroll region + DECSC saved cursor survive" {
    const allocator = std.testing.allocator;
    var grid_a = try Grid.init(allocator, 8, 24);
    defer grid_a.deinit(allocator);
    var pa = VtParser.init(allocator, &grid_a);
    pa.feed("\x1b[2;7r"); // DECSTBM rows 2..7
    pa.feed("\x1b[4;3H\x1b7"); // park + DECSC
    pa.feed("\x1b[5;9H"); // live cursor elsewhere

    var sbuf: [16384]u8 = undefined;
    const n = pa.dumpReplaySnapshot(&sbuf);

    var grid_b = try Grid.init(allocator, 8, 24);
    defer grid_b.deinit(allocator);
    var pb = VtParser.init(allocator, &grid_b);
    pb.feed(sbuf[0..n]);

    try std.testing.expectEqual(grid_a.scroll_top, grid_b.scroll_top);
    try std.testing.expectEqual(grid_a.scroll_bottom, grid_b.scroll_bottom);
    try std.testing.expectEqual(grid_a.saved_cursor_row, grid_b.saved_cursor_row);
    try std.testing.expectEqual(grid_a.saved_cursor_col, grid_b.saved_cursor_col);
    try std.testing.expectEqual(grid_a.cursor_row, grid_b.cursor_row);
    try std.testing.expectEqual(grid_a.cursor_col, grid_b.cursor_col);
}

test "dumpReplaySnapshot: narrow non-ASCII survives the round trip" {
    // The daemon's attach re-sync used to hand-roll this repaint with an
    // `cell.char >= 32 and cell.char < 127` filter, replacing every other
    // codepoint with a space — so reattaching to a session turned box-drawing,
    // em dashes and accented letters into blanks. These are exactly the
    // characters a TUI draws its chrome with.
    const a = std.testing.allocator;
    var ga = try Grid.init(a, 4, 40);
    defer ga.deinit(a);
    var pa = VtParser.init(a, &ga);

    pa.feed("Saut\u{00e9}ed \u{2014} box:\u{2500}\u{2502} arrow:\u{25b6}\u{25b6}");

    var sbuf: [replaySnapshotBufSize(4, 40)]u8 = undefined;
    const n = pa.dumpReplaySnapshot(&sbuf);

    var gb = try Grid.init(a, 4, 40);
    defer gb.deinit(a);
    var pb = VtParser.init(a, &gb);
    pb.feed(sbuf[0..n]);

    const expect = "Saut\u{00e9}ed \u{2014} box:\u{2500}\u{2502} arrow:\u{25b6}\u{25b6}";
    var it = std.unicode.Utf8View.initUnchecked(expect).iterator();
    var col: u16 = 0;
    while (it.nextCodepoint()) |cp| : (col += 1) {
        try std.testing.expectEqual(cp, gb.cellAtConst(0, col).char);
    }
}

test "no integer-overflow panic at an extreme terminal width (daemon uncrashable-by-input)" {
    // Regression: a client resize with no upper clamp could set cols to u16 max.
    // A row filled to the last column parks cursor_col at cols via deferred
    // wrap, and then the cursor-position report / tab / erase / snapshot all did
    // checked u16 `cursor_col + 1`, which aborts the whole daemon in ReleaseSafe.
    // decodeResize now clamps, but the arithmetic is also widened so a grid that
    // reaches a large width by any path stays safe. Use the pre-clamp maximum to
    // prove the arithmetic itself no longer traps.
    const a = std.testing.allocator;
    const w: u16 = 65535;
    var grid = try Grid.init(a, 1, w);
    defer grid.deinit(a);
    var pa = VtParser.init(a, &grid);

    // Fill the single row: after the last column the cursor parks at col == w.
    var i: u16 = 0;
    while (i < w) : (i += 1) pa.feed("x");
    try std.testing.expectEqual(w, grid.cursor_col);

    // Each of these used to panic with cursor_col == 65535.
    pa.feed("\x1b[6n"); // DSR cursor-position report
    pa.feed("\x1b[?6n"); // DEC-private DSR
    pa.feed("\t"); // TAB — tab-stop arithmetic
    pa.feed("\x1b[1K"); // EL mode 1 — clearLine start-to-cursor

    var sbuf: [replaySnapshotBufSize(1, 128)]u8 = undefined;
    _ = pa.dumpReplaySnapshot(&sbuf); // trailer scroll-region + cursor CUP

    // Survived — the daemon would have aborted before any of these returned.
    try std.testing.expect(true);
}

// ── Review fixes (2026-11-22) ────────────────────────────────────

test "DEC line drawing applies to text fed in a batch" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 4, 20);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("\x1b(0lqqk\x1b(Bq");
    try std.testing.expectEqual(@as(u21, 0x250C), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 0x2500), grid.cellAtConst(0, 1).char);
    try std.testing.expectEqual(@as(u21, 0x2510), grid.cellAtConst(0, 3).char);
    try std.testing.expectEqual(@as(u21, 'q'), grid.cellAtConst(0, 4).char); // back to ASCII
    // REP repeats the mapped glyph, not the raw byte.
    parser.feed("\x1b(0x\x1b[2b");
    try std.testing.expectEqual(@as(u21, 0x2502), grid.cellAtConst(0, 7).char);
}

test "DECSET and DECRST apply every parameter" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 4, 20);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("\x1b[?1006;1000h"); // ncurses' XM string
    try std.testing.expectEqual(MouseMode.normal, parser.mouse_tracking);
    try std.testing.expect(parser.mouse_sgr);
    parser.feed("\x1b[?1000;1006l");
    try std.testing.expectEqual(MouseMode.none, parser.mouse_tracking);
    try std.testing.expect(!parser.mouse_sgr);
}

test "cursor movement outside the scroll region" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 10, 10);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("\x1b[1;8r"); // region rows 0..7
    parser.feed("\x1b[3;1HX");
    // Below the region: CUD goes to the last row, not up into the region.
    parser.feed("\x1b[9;1H\x1b[B");
    try std.testing.expectEqual(@as(u16, 9), grid.cursor_row);
    // LF on the last row, below the region, does not scroll the region.
    parser.feed("\n");
    try std.testing.expectEqual(@as(u16, 9), grid.cursor_row);
    try std.testing.expectEqual(@as(u21, 'X'), grid.cellAtConst(2, 0).char);
    // IND does the same.
    parser.feed("\x1bD");
    try std.testing.expectEqual(@as(u21, 'X'), grid.cellAtConst(2, 0).char);
    // CUU from below the region stops at the region's top.
    parser.feed("\x1b[20A");
    try std.testing.expectEqual(@as(u16, 0), grid.cursor_row);

    parser.feed("\x1b[5;8r"); // region rows 4..7
    // Above the region: CUU goes to row 0, not down into the region.
    parser.feed("\x1b[2;1H\x1b[A");
    try std.testing.expectEqual(@as(u16, 0), grid.cursor_row);
    // CUD from above the region stops at its bottom.
    parser.feed("\x1b[20B");
    try std.testing.expectEqual(@as(u16, 7), grid.cursor_row);
    // RI on row 0, above the region, neither moves nor scrolls.
    parser.feed("\x1b[1;1HY\x1b[1;1H\x1bM");
    try std.testing.expectEqual(@as(u16, 0), grid.cursor_row);
    try std.testing.expectEqual(@as(u21, 'Y'), grid.cellAtConst(0, 0).char);
}

test "RIS resets modes and leaves the alt screen" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 5, 20);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("main\x1b[?7l\x1b[?1000h\x1b[?1006h\x1b[?1049h\x1b[?2004h\x1b[?1h\x1b[5 q\x1b[2;4r\x1b[41m");
    parser.feed("\x1bc");
    try std.testing.expect(parser.auto_wrap);
    try std.testing.expect(grid.auto_wrap);
    try std.testing.expectEqual(MouseMode.none, parser.mouse_tracking);
    try std.testing.expect(!parser.mouse_sgr);
    try std.testing.expect(!parser.alt_screen);
    try std.testing.expect(!grid.on_alt_screen);
    try std.testing.expect(!parser.bracketed_paste);
    try std.testing.expect(!parser.app_cursor_keys);
    try std.testing.expectEqual(Grid.CursorShape.block, grid.cursor_shape);
    try std.testing.expectEqual(@as(u16, 0), grid.scroll_top);
    try std.testing.expectEqual(@as(u16, 4), grid.scroll_bottom);
    try std.testing.expect(std.meta.eql(Grid.Color.default, grid.pen_bg));
    // The main screen is cleared.
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u16, 0), grid.cursor_row);
}

test "OSC 8 slots are reused per URI and scrubbed before reuse" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 4, 20);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("\x1b]8;;file:///first\x07A\x1b]8;;\x07");
    const first_id = grid.cellAtConst(0, 0).hyperlink_id;
    try std.testing.expect(first_id != 0);
    // The same URI again shares the slot.
    parser.feed("\x1b]8;;file:///first\x07B\x1b]8;;\x07");
    try std.testing.expectEqual(first_id, grid.cellAtConst(0, 1).hyperlink_id);

    // 255 different URIs wrap the table round onto the first slot.
    var buf: [64]u8 = undefined;
    var n: usize = 0;
    while (n < 255) : (n += 1) {
        const seq = try std.fmt.bufPrint(&buf, "\x1b]8;;file:///n{d}\x07\x1b]8;;\x07", .{n});
        parser.feed(seq);
    }
    // The old cells no longer point at a slot that now holds another URI.
    const id = grid.cellAtConst(0, 0).hyperlink_id;
    if (id != 0) {
        const e = grid.hyperlinks[id];
        try std.testing.expectEqualStrings("file:///first", e.uri[0..e.uri_len]);
    }
}

test "C0 controls and ESC inside a CSI sequence" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 4, 20);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    // ESC interrupts the CSI and starts a new one: nothing is printed.
    parser.feed("\x1b[1\x1b[31mX");
    try std.testing.expectEqual(@as(u21, 'X'), grid.cellAtConst(0, 0).char);
    try std.testing.expect(std.meta.eql(Grid.Color{ .indexed = 1 }, grid.cellAtConst(0, 0).fg));

    // A C0 control runs in place and the sequence still completes.
    parser.feed("\x1b[2;\r5HY");
    try std.testing.expectEqual(@as(u21, 'Y'), grid.cellAtConst(1, 4).char);

    // A malformed sequence is swallowed up to its final byte.
    parser.feed("\x1b[1;1H\x1b[1?2hZ");
    try std.testing.expectEqual(@as(u21, 'Z'), grid.cellAtConst(0, 0).char);

    // CAN cancels the sequence.
    parser.feed("\x1b[1\x18W");
    try std.testing.expectEqual(@as(u21, 'W'), grid.cellAtConst(0, 1).char);
}

test "a wide glyph in a one-column grid cannot overrun the edit commands" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 1);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("\xe4\xbd\xa0\x1b[X\x1b[P\x1b[@");
    try std.testing.expect(grid.cursor_col <= grid.cols);

    // Same with a one-column DECSLRM region on a wide grid.
    var wide = try Grid.init(allocator, 3, 20);
    defer wide.deinit(allocator);
    var p2 = VtParser.init(allocator, &wide);
    p2.feed("\x1b[?69h\x1b[20;20s\x1b[1;20H\xe4\xbd\xa0\x1b[X\x1b[P\x1b[@");
    try std.testing.expect(wide.cursor_col <= wide.cols);
}

test "erase uses the current background (bce)" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 4, 10);
    defer grid.deinit(allocator);
    var parser = VtParser.init(allocator, &grid);

    parser.feed("\x1b[44m\x1b[2J");
    try std.testing.expect(std.meta.eql(Grid.Color{ .indexed = 4 }, grid.cellAtConst(3, 9).bg));
    parser.feed("\x1b[42m\x1b[2;1H\x1b[K");
    try std.testing.expect(std.meta.eql(Grid.Color{ .indexed = 2 }, grid.cellAtConst(1, 5).bg));
    // Foreground and attributes are not carried into erased cells.
    parser.feed("\x1b[1;31m\x1b[3;1H\x1b[K");
    try std.testing.expect(std.meta.eql(Grid.Color.default, grid.cellAtConst(2, 0).fg));
    try std.testing.expect(!grid.cellAtConst(2, 0).attrs.bold);
}
