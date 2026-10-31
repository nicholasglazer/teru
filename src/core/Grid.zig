const std = @import("std");
const Scrollback = @import("../persist/Scrollback.zig");

/// Character grid for terminal cell data.
/// Stores a flat array of cells (rows * cols) with cursor position
/// and scroll region tracking. The VT parser writes into this grid.
const Grid = @This();

pub const Color = union(enum) {
    default,
    indexed: u8, // 0-255 (standard + 256-color)
    rgb: struct { r: u8, g: u8, b: u8 },
};

pub const Attrs = packed struct {
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    blink: bool = false,
    inverse: bool = false,
    hidden: bool = false,
    strikethrough: bool = false,
};

pub const Cell = struct {
    char: u21 = ' ',
    fg: Color = .default,
    bg: Color = .default,
    attrs: Attrs = .{},
    hyperlink_id: u8 = 0, // 0 = no link, 1-255 = index into hyperlink table

    pub fn blank() Cell {
        return .{};
    }
};

pub const CursorShape = enum { block, underline, bar };

// ── Color helpers for scrollback encoding ────────────────────────

fn colorEql(a: Color, b: Color) bool {
    return std.meta.eql(a, b);
}

/// Encode an SGR foreground color change into buf at position pos.
/// Returns the new position after the sequence.
fn encodeSgr(buf: []u8, pos: usize, color: Color) usize {
    return encodeSgrColor(buf, pos, color, false);
}

/// Encode an SGR color change (foreground or background) into buf.
/// `is_bg` selects 40-47/100-107/48;5;N/48;2;R;G;B instead of 30-37/90-97/38;5;N/38;2;R;G;B.
fn encodeSgrColor(buf: []u8, pos: usize, color: Color, is_bg: bool) usize {
    var p = pos;
    switch (color) {
        .default => {
            const seq = if (is_bg) "\x1b[49m" else "\x1b[39m";
            if (p + seq.len <= buf.len) {
                @memcpy(buf[p..][0..seq.len], seq);
                p += seq.len;
            }
        },
        .indexed => |idx| {
            if (idx < 8) {
                const base: u8 = if (is_bg) '4' else '3';
                const seq = [4]u8{ 0x1b, '[', base, '0' + idx };
                if (p + 5 <= buf.len) {
                    @memcpy(buf[p..][0..4], &seq);
                    buf[p + 4] = 'm';
                    p += 5;
                }
            } else if (idx < 16) {
                if (is_bg) {
                    if (p + 6 <= buf.len) {
                        @memcpy(buf[p..][0..4], "\x1b[10");
                        buf[p + 4] = '0' + idx - 8;
                        buf[p + 5] = 'm';
                        p += 6;
                    }
                } else {
                    const seq = [4]u8{ 0x1b, '[', '9', '0' + idx - 8 };
                    if (p + 5 <= buf.len) {
                        @memcpy(buf[p..][0..4], &seq);
                        buf[p + 4] = 'm';
                        p += 5;
                    }
                }
            } else {
                if (p + 12 <= buf.len) {
                    const written = if (is_bg)
                        std.fmt.bufPrint(buf[p..][0..12], "\x1b[48;5;{d}m", .{idx}) catch return p
                    else
                        std.fmt.bufPrint(buf[p..][0..12], "\x1b[38;5;{d}m", .{idx}) catch return p;
                    p += written.len;
                }
            }
        },
        .rgb => |c| {
            if (p + 19 <= buf.len) {
                const written = if (is_bg)
                    std.fmt.bufPrint(buf[p..][0..19], "\x1b[48;2;{d};{d};{d}m", .{ c.r, c.g, c.b }) catch return p
                else
                    std.fmt.bufPrint(buf[p..][0..19], "\x1b[38;2;{d};{d};{d}m", .{ c.r, c.g, c.b }) catch return p;
                p += written.len;
            }
        },
    }
    return p;
}

/// Encode attribute SGR codes into buf. Covers all eight Attrs bits so a
/// re-fed stream reproduces the cell exactly (underline/blink/hidden/strike
/// were missing before the hot-restart replay snapshot relied on this).
fn encodeAttrs(buf: []u8, pos: usize, attrs: Attrs) usize {
    var p = pos;
    if (attrs.bold) {
        if (p + 4 <= buf.len) { @memcpy(buf[p..][0..4], "\x1b[1m"); p += 4; }
    }
    if (attrs.dim) {
        if (p + 4 <= buf.len) { @memcpy(buf[p..][0..4], "\x1b[2m"); p += 4; }
    }
    if (attrs.italic) {
        if (p + 4 <= buf.len) { @memcpy(buf[p..][0..4], "\x1b[3m"); p += 4; }
    }
    if (attrs.underline) {
        if (p + 4 <= buf.len) { @memcpy(buf[p..][0..4], "\x1b[4m"); p += 4; }
    }
    if (attrs.blink) {
        if (p + 4 <= buf.len) { @memcpy(buf[p..][0..4], "\x1b[5m"); p += 4; }
    }
    if (attrs.inverse) {
        if (p + 4 <= buf.len) { @memcpy(buf[p..][0..4], "\x1b[7m"); p += 4; }
    }
    if (attrs.hidden) {
        if (p + 4 <= buf.len) { @memcpy(buf[p..][0..4], "\x1b[8m"); p += 4; }
    }
    if (attrs.strikethrough) {
        if (p + 4 <= buf.len) { @memcpy(buf[p..][0..4], "\x1b[9m"); p += 4; }
    }
    return p;
}

/// Encode a u21 codepoint as UTF-8 into buf at position pos.
fn encodeUtf8(buf: []u8, pos: usize, cp: u21) usize {
    if (cp < 0x80) {
        if (pos < buf.len) { buf[pos] = @intCast(cp); return pos + 1; }
    } else if (cp < 0x800) {
        if (pos + 2 <= buf.len) {
            buf[pos] = @intCast(0xC0 | (cp >> 6));
            buf[pos + 1] = @intCast(0x80 | (cp & 0x3F));
            return pos + 2;
        }
    } else if (cp < 0x10000) {
        if (pos + 3 <= buf.len) {
            buf[pos] = @intCast(0xE0 | (cp >> 12));
            buf[pos + 1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
            buf[pos + 2] = @intCast(0x80 | (cp & 0x3F));
            return pos + 3;
        }
    } else {
        if (pos + 4 <= buf.len) {
            buf[pos] = @intCast(0xF0 | (cp >> 18));
            buf[pos + 1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
            buf[pos + 2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
            buf[pos + 3] = @intCast(0x80 | (cp & 0x3F));
            return pos + 4;
        }
    }
    return pos;
}

/// Encode one visible row as a self-contained ANSI fragment: CUP to the row
/// start, then SGR-delta cells (colors/attrs emitted only on change), with
/// trailing fully-default blank cells trimmed (the snapshot's ED2 clear
/// already gives those). Feeding the fragment through a fresh parser
/// reproduces the row — this is the per-row piece of the hot-restart replay
/// snapshot (VtParser.dumpReplaySnapshot). Bounds-checked: truncates at
/// buf.len rather than overflowing. Returns bytes written.
pub fn dumpRowAnsi(self: *const Grid, row: u16, buf: []u8) usize {
    if (row >= self.rows) return 0;
    // Find the last cell worth emitting; a fully-blank row needs nothing.
    var last: i32 = -1;
    var scan: u16 = 0;
    while (scan < self.cols) : (scan += 1) {
        const cell = self.cellAtConst(row, scan);
        const blank = (cell.char == ' ' or cell.char == 0) and
            colorEql(cell.fg, .default) and colorEql(cell.bg, .default) and
            @as(u8, @bitCast(cell.attrs)) == 0;
        if (!blank) last = scan;
    }
    if (last < 0) return 0;

    var pos: usize = 0;
    var cup: [20]u8 = undefined;
    // Reset the pen after the CUP: the fragment's SGR-delta tracking starts
    // from default, but on replay the parser's pen still holds whatever the
    // PREVIOUS row's last cell set — without this a default-colored cell at
    // the start of this row would inherit the prior row's colors.
    const cup_s = std.fmt.bufPrint(&cup, "\x1b[{d};1H\x1b[0m", .{@as(u32, row) + 1}) catch return 0;
    if (cup_s.len <= buf.len) {
        @memcpy(buf[0..cup_s.len], cup_s);
        pos = cup_s.len;
    } else return 0;

    var prev_fg: Color = .default;
    var prev_bg: Color = .default;
    var prev_attrs: Attrs = .{};
    var col: u16 = 0;
    while (col <= @as(u16, @intCast(last))) : (col += 1) {
        const cell = self.cellAtConst(row, col);
        // Attrs change → reset + reapply (same shape as the scrollback
        // line encoder above; attrs have no individual "off" codes we
        // can rely on across all terminals).
        const attrs_changed = @as(u8, @bitCast(cell.attrs)) != @as(u8, @bitCast(prev_attrs));
        if (attrs_changed) {
            if (pos + 4 <= buf.len) { @memcpy(buf[pos..][0..4], "\x1b[0m"); pos += 4; }
            pos = encodeAttrs(buf, pos, cell.attrs);
            if (!colorEql(cell.fg, .default)) pos = encodeSgrColor(buf, pos, cell.fg, false);
            if (!colorEql(cell.bg, .default)) pos = encodeSgrColor(buf, pos, cell.bg, true);
            prev_fg = cell.fg;
            prev_bg = cell.bg;
            prev_attrs = cell.attrs;
        } else {
            if (!colorEql(cell.fg, prev_fg)) {
                pos = encodeSgrColor(buf, pos, cell.fg, false);
                prev_fg = cell.fg;
            }
            if (!colorEql(cell.bg, prev_bg)) {
                pos = encodeSgrColor(buf, pos, cell.bg, true);
                prev_bg = cell.bg;
            }
        }
        // Wide-glyph trailer (char == 0): the wide char before it re-creates
        // the trailer when the stream is re-fed — emit nothing. An ORPHAN
        // trailer (left neighbor isn't width-2 — residue this codebase has
        // seen in live corruption) gets a space instead, otherwise every
        // cell to its right would replay one column left of where it was.
        if (cell.char == 0) {
            const has_wide_lead = col > 0 and
                displayWidth(self.cellAtConst(row, col - 1).char) == 2;
            if (!has_wide_lead) {
                if (pos < buf.len) { buf[pos] = ' '; pos += 1; }
            }
            continue;
        }
        if (cell.char < 32) {
            if (pos < buf.len) { buf[pos] = ' '; pos += 1; }
            continue;
        }
        pos = encodeUtf8(buf, pos, cell.char);
    }
    return pos;
}

/// Encode the current pen (SGR reset + attrs + colors) so an app's next
/// unstyled output continues with the colors it had before a hot-restart.
pub fn dumpPenAnsi(self: *const Grid, buf: []u8) usize {
    var pos: usize = 0;
    if (pos + 4 <= buf.len) { @memcpy(buf[pos..][0..4], "\x1b[0m"); pos += 4; }
    pos = encodeAttrs(buf, pos, self.pen_attrs);
    if (!colorEql(self.pen_fg, .default)) pos = encodeSgrColor(buf, pos, self.pen_fg, false);
    if (!colorEql(self.pen_bg, .default)) pos = encodeSgrColor(buf, pos, self.pen_bg, true);
    return pos;
}

/// OSC 133 shell integration: semantic prompt marks.
pub const PromptMark = enum {
    none,
    prompt_start, // A: shell is drawing prompt
    input_start, // B: user is typing
    output_start, // C: command executing, output begins
    output_end, // D: command finished
};

/// OSC 8 hyperlink storage. Max URI length 256 bytes.
pub const HyperlinkEntry = struct {
    uri: [256]u8 = @splat(0),
    uri_len: u16 = 0,
    active: bool = false,
};

/// Per-row metadata for shell integration (OSC 133).
pub const RowMeta = struct {
    prompt_mark: PromptMark = .none,
    exit_code: ?u8 = null, // set on D mark
};

cells: []Cell,
/// Allocation the main screen's `cells` slides through: twice the screen.
/// A full-screen scroll moves the `cells` window down one row instead of
/// copying every row up, and copies the screen back to the start only
/// when the window reaches the end, so scrolling costs about one row of
/// copying per line instead of the whole screen. Empty when `cells` is a
/// plain allocation (grids built without `init`, zero-sized grids).
cells_backing: []Cell = &.{},
rows: u16,
cols: u16,
cursor_row: u16 = 0,
cursor_col: u16 = 0,
scroll_top: u16 = 0,
scroll_bottom: u16,
left_margin: u16 = 0,
right_margin: u16 = 0, // 0 means "use cols" (full width)
margins_enabled: bool = false,
dirty: bool = true,
dirty_row_min: u16 = 0,
dirty_row_max: u16 = 0, // inclusive; reset by renderer after paint
cursor_shape: CursorShape = .block,
bell: bool = false,
tab_width: u8 = 8,

/// Optional scrollback buffer. When set, lines that scroll off the top
/// are captured as text and pushed to the scrollback.
scrollback: ?*Scrollback = null,

/// Pen: current attributes applied to newly written cells.
pen_fg: Color = .default,
pen_bg: Color = .default,
pen_attrs: Attrs = .{},

/// Active hyperlink ID (0 = none). Set by OSC 8; applied to new cells.
pen_hyperlink_id: u8 = 0,

/// DECAWM (auto-wrap mode). When false (`ESC[?7l`), writing past the right
/// margin overwrites the last column instead of wrapping. Kept on the Grid
/// (not just VtParser) so the non-ASCII Grid.write path honours it too;
/// VtParser mirrors its mode bit here on DECSET/DECRST 7.
auto_wrap: bool = true,

/// Hyperlink URI table. Index 0 is unused (means "no link"). Cells hold the
/// slot index; `openHyperlink` reuses the slot of an identical URI and clears
/// a slot's cells before it gives the slot to a different URI.
hyperlinks: [256]HyperlinkEntry = @splat(.{}),
hyperlink_next_id: u8 = 1,

/// Saved cursor state (ESC 7 / ESC[s).
saved_cursor_row: u16 = 0,
saved_cursor_col: u16 = 0,

/// Alt screen buffer. When non-null, this holds the INACTIVE screen's cells.
/// On alt-screen switch, `cells` and `alt_cells` are swapped.
alt_cells: ?[]Cell = null,
/// True while the ALT screen is the active buffer. Distinct from
/// `alt_cells != null` (which stays non-null after switching back, since the
/// buffers are just swapped). Used to suppress scrollback capture on the alt
/// screen — full-screen apps (vim, htop, less, tmux) must not leak their UI
/// into the user's scrollback history.
on_alt_screen: bool = false,
/// Cursor position saved for the alt screen's paired main screen.
alt_saved_cursor_row: u16 = 0,
alt_saved_cursor_col: u16 = 0,
alt_saved_left_margin: u16 = 0,
alt_saved_right_margin: u16 = 0,
alt_saved_margins_enabled: bool = false,

/// Per-row metadata for OSC 133 shell integration.
/// Allocated alongside cells, one entry per row.
row_meta: []RowMeta = &.{},

pub fn init(allocator: std.mem.Allocator, rows: u16, cols: u16) !Grid {
    const total = @as(usize, rows) * @as(usize, cols);
    const backing = try allocator.alloc(Cell, total * 2);
    errdefer allocator.free(backing);
    const cells = backing[0..total];
    for (cells) |*c| c.* = Cell.blank();

    const meta = try allocator.alloc(RowMeta, rows);
    for (meta) |*m| m.* = .{};

    return .{
        .cells = cells,
        .cells_backing = backing,
        .rows = rows,
        .cols = cols,
        .scroll_bottom = rows -| 1,
        .dirty_row_max = rows -| 1,
        .row_meta = meta,
    };
}

pub fn deinit(self: *Grid, allocator: std.mem.Allocator) void {
    if (!self.isWindow(self.cells)) allocator.free(self.cells);
    if (self.row_meta.len > 0) allocator.free(self.row_meta);
    self.row_meta = &.{};
    if (self.alt_cells) |alt| {
        if (!self.isWindow(alt)) allocator.free(alt);
        self.alt_cells = null;
    }
    allocator.free(self.cells_backing);
    self.cells_backing = &.{};
    self.cells = &.{};
}

/// True when `buf` is the main-screen window inside `cells_backing`.
/// `cells` and `alt_cells` swap on alt-screen switches, so either may be it.
fn isWindow(self: *const Grid, buf: []const Cell) bool {
    if (self.cells_backing.len == 0 or buf.len == 0) return false;
    const start = @intFromPtr(self.cells_backing.ptr);
    const p = @intFromPtr(buf.ptr);
    return p >= start and p < start + self.cells_backing.len * @sizeOf(Cell);
}

/// Scroll a full-screen window up one row without copying the screen:
/// move `cells` one row further into `cells_backing`. At the end of the
/// backing, copy rows 1.. back to its start (once per `rows` lines).
/// The caller has already captured the top row and clears the new bottom row.
fn slideWindowUp(self: *Grid) void {
    const total = self.cells.len;
    const w: usize = self.cols;
    const off = (@intFromPtr(self.cells.ptr) - @intFromPtr(self.cells_backing.ptr)) / @sizeOf(Cell);
    if (off + w + total <= self.cells_backing.len) {
        self.cells = self.cells_backing[off + w ..][0..total];
    } else {
        std.mem.copyForwards(Cell, self.cells_backing[0 .. total - w], self.cells[w..]);
        self.cells = self.cells_backing[0..total];
    }
}

/// Slot for an OSC 8 link to `uri`. An identical URI that is still in the
/// table gets its old slot back. Otherwise the next slot is taken round-robin,
/// and cells on either screen that still point at it lose the link first, so
/// a click never opens a newer, different URI (`ls --hyperlink` in a large
/// directory). That scan runs at most once per 255 new URIs.
pub fn openHyperlink(self: *Grid, uri: []const u8) u8 {
    const stored = uri[0..@min(uri.len, @as(usize, 256))];
    for (self.hyperlinks[1..], 1..) |*e, i| {
        if (e.active and std.mem.eql(u8, e.uri[0..e.uri_len], stored)) return @intCast(i);
    }
    const id = self.hyperlink_next_id;
    const entry = &self.hyperlinks[id];
    if (entry.active) {
        for (self.cells) |*c| {
            if (c.hyperlink_id == id) c.hyperlink_id = 0;
        }
        if (self.alt_cells) |alt| for (alt) |*c| {
            if (c.hyperlink_id == id) c.hyperlink_id = 0;
        };
        self.markAllDirty();
    }
    @memcpy(entry.uri[0..stored.len], stored);
    entry.uri_len = @intCast(stored.len);
    entry.active = true;
    self.hyperlink_next_id +%= 1;
    if (self.hyperlink_next_id == 0) self.hyperlink_next_id = 1;
    return id;
}

/// Return a pointer to the cell at (row, col). Clamps to grid bounds.
pub fn cellAt(self: *Grid, row: u16, col: u16) *Cell {
    const r: usize = @min(row, self.rows -| 1);
    const c: usize = @min(col, self.cols -| 1);
    return &self.cells[r * @as(usize, self.cols) + c];
}

/// Return a const pointer to the cell at (row, col). Clamps to grid bounds.
pub fn cellAtConst(self: *const Grid, row: u16, col: u16) *const Cell {
    const r: usize = @min(row, self.rows -| 1);
    const c: usize = @min(col, self.cols -| 1);
    return &self.cells[r * @as(usize, self.cols) + c];
}

const WidthRange = struct { lo: u21, hi: u21 };

/// Linear scan over ASCENDING, non-overlapping ranges. Early-exits once cp
/// falls below a range's low bound (the ranges are sorted), so the common
/// not-found case is cheap.
fn inSortedRanges(cp: u21, ranges: []const WidthRange) bool {
    for (ranges) |r| {
        if (cp < r.lo) return false;
        if (cp <= r.hi) return true;
    }
    return false;
}

// Combining marks, joiners and variation selectors — zero display columns.
// (Compact, high-value subset: Latin/Hebrew/Arabic/Thai marks, ZWJ/ZWNJ,
// VS1-16, symbol marks. Extend as needed.)
const zero_width_ranges = [_]WidthRange{
    .{ .lo = 0x0300, .hi = 0x036F },
    .{ .lo = 0x0483, .hi = 0x0489 },
    .{ .lo = 0x0591, .hi = 0x05BD },
    .{ .lo = 0x0610, .hi = 0x061A },
    .{ .lo = 0x064B, .hi = 0x065F },
    .{ .lo = 0x0670, .hi = 0x0670 },
    .{ .lo = 0x06D6, .hi = 0x06DC },
    .{ .lo = 0x0E31, .hi = 0x0E31 },
    .{ .lo = 0x0E34, .hi = 0x0E3A },
    .{ .lo = 0x1AB0, .hi = 0x1AFF },
    .{ .lo = 0x1DC0, .hi = 0x1DFF },
    .{ .lo = 0x200B, .hi = 0x200F },
    .{ .lo = 0x202A, .hi = 0x202E },
    .{ .lo = 0x2060, .hi = 0x2064 },
    .{ .lo = 0x20D0, .hi = 0x20FF },
    .{ .lo = 0xFE00, .hi = 0xFE0F },
    .{ .lo = 0xFE20, .hi = 0xFE2F },
};

// East-Asian Wide/Fullwidth + the emoji codepoints terminals render two cells
// wide (incl. the BMP emoji-presentation set). NOTE: powerline / Nerd-Font
// Private-Use glyphs are intentionally ABSENT — they are single-cell in every
// common terminal, so marking them wide would itself misalign.
const wide_ranges = [_]WidthRange{
    .{ .lo = 0x1100, .hi = 0x115F },
    .{ .lo = 0x231A, .hi = 0x231B },
    .{ .lo = 0x2329, .hi = 0x232A },
    .{ .lo = 0x23E9, .hi = 0x23EC },
    .{ .lo = 0x23F0, .hi = 0x23F0 },
    .{ .lo = 0x23F3, .hi = 0x23F3 },
    .{ .lo = 0x25FD, .hi = 0x25FE },
    .{ .lo = 0x2614, .hi = 0x2615 },
    .{ .lo = 0x2648, .hi = 0x2653 },
    .{ .lo = 0x267F, .hi = 0x267F },
    .{ .lo = 0x2693, .hi = 0x2693 },
    .{ .lo = 0x26A1, .hi = 0x26A1 },
    .{ .lo = 0x26AA, .hi = 0x26AB },
    .{ .lo = 0x26BD, .hi = 0x26BE },
    .{ .lo = 0x26C4, .hi = 0x26C5 },
    .{ .lo = 0x26CE, .hi = 0x26CE },
    .{ .lo = 0x26D4, .hi = 0x26D4 },
    .{ .lo = 0x26EA, .hi = 0x26EA },
    .{ .lo = 0x26F2, .hi = 0x26F3 },
    .{ .lo = 0x26F5, .hi = 0x26F5 },
    .{ .lo = 0x26FA, .hi = 0x26FA },
    .{ .lo = 0x26FD, .hi = 0x26FD },
    .{ .lo = 0x2705, .hi = 0x2705 },
    .{ .lo = 0x270A, .hi = 0x270B },
    .{ .lo = 0x2728, .hi = 0x2728 },
    .{ .lo = 0x274C, .hi = 0x274C },
    .{ .lo = 0x274E, .hi = 0x274E },
    .{ .lo = 0x2753, .hi = 0x2755 },
    .{ .lo = 0x2757, .hi = 0x2757 },
    .{ .lo = 0x2795, .hi = 0x2797 },
    .{ .lo = 0x27B0, .hi = 0x27B0 },
    .{ .lo = 0x27BF, .hi = 0x27BF },
    .{ .lo = 0x2B1B, .hi = 0x2B1C },
    .{ .lo = 0x2B50, .hi = 0x2B50 },
    .{ .lo = 0x2B55, .hi = 0x2B55 },
    .{ .lo = 0x2E80, .hi = 0x303E },
    .{ .lo = 0x3041, .hi = 0x33FF },
    .{ .lo = 0x3400, .hi = 0x4DBF },
    .{ .lo = 0x4E00, .hi = 0x9FFF },
    .{ .lo = 0xA000, .hi = 0xA4CF },
    .{ .lo = 0xA960, .hi = 0xA97F },
    .{ .lo = 0xAC00, .hi = 0xD7A3 },
    .{ .lo = 0xF900, .hi = 0xFAFF },
    .{ .lo = 0xFE10, .hi = 0xFE19 },
    .{ .lo = 0xFE30, .hi = 0xFE6F },
    .{ .lo = 0xFF00, .hi = 0xFF60 },
    .{ .lo = 0xFFE0, .hi = 0xFFE6 },
    .{ .lo = 0x1F000, .hi = 0x1F02F },
    .{ .lo = 0x1F0A0, .hi = 0x1F0FF },
    .{ .lo = 0x1F100, .hi = 0x1F1FF },
    .{ .lo = 0x1F200, .hi = 0x1F2FF },
    .{ .lo = 0x1F300, .hi = 0x1F64F },
    .{ .lo = 0x1F680, .hi = 0x1F6FF },
    .{ .lo = 0x1F700, .hi = 0x1FAFF },
    .{ .lo = 0x20000, .hi = 0x3FFFD },
};

/// Display width (terminal columns) of a codepoint: 0 for combining marks /
/// joiners / variation selectors, 2 for East-Asian Wide/Fullwidth + the emoji
/// blocks terminals render double-wide, otherwise 1. This MUST agree with how
/// the *host* terminal advances its cursor — if it doesn't, teru's grid-column
/// model drifts ahead/behind and the diff renderer paints the rest of the line
/// at the wrong column (the "half renders when I type" bug).
pub fn displayWidth(cp: u21) u16 {
    if (cp < 0x0300) return 1; // ASCII + Latin-1: always one cell — the hot path
    return tableWidth(cp);
}

/// Kept out of line so the ASCII paths that call `displayWidth` stay small
/// enough to inline; measured, inlining this costs them about 10%.
noinline fn tableWidth(cp: u21) u16 {
    if (cp >= width_table_limit) return 1; // no range reaches this far (checked at comptime)
    const class = width_table.class[cp >> 8];
    if (class < width_mixed_base) return class;
    const slot: u8 = @truncate(cp);
    const pairs = width_table.mixed[class - width_mixed_base][slot >> 2];
    return (pairs >> (@as(u3, @intCast(slot & 3)) * 2)) & 3;
}

/// The range lists scanned directly. `displayWidth` must agree with this for
/// every codepoint; the lists stay the single source of truth.
fn displayWidthScan(cp: u21) u16 {
    if (cp < 0x0300) return 1;
    if (inSortedRanges(cp, &zero_width_ranges)) return 0;
    if (inSortedRanges(cp, &wide_ranges)) return 2;
    return 1;
}

// ── Width lookup table ───────────────────────────────────────────
//
// `displayWidth` runs for every non-Latin codepoint written to the grid, and
// scanning the range lists costs up to ~80 compares for the codepoints TUIs
// use most (CJK, box drawing, Nerd Font icons). So the lists are compiled into
// a two-level table: one class byte per 256-codepoint page, plus a 2-bit width
// per codepoint for the few pages that mix widths. About 3 KB of read-only data.

const width_table_limit = 0x40000;
const width_page_count = width_table_limit >> 8;
/// Class bytes below this are the width shared by the whole page; the rest
/// are `width_mixed_base + index` into the mixed-page table.
const width_mixed_base = 3;

const width_sets = [_]struct { ranges: []const WidthRange, width: u2 }{
    .{ .ranges = &zero_width_ranges, .width = 0 },
    .{ .ranges = &wide_ranges, .width = 2 },
};

/// Per page: the width if one range covers it whole, and whether any range
/// covers it only in part.
fn widthPageKinds() struct { width: [width_page_count]u8, mixed: [width_page_count]bool } {
    @setEvalBranchQuota(50_000);
    var width: [width_page_count]u8 = @splat(1);
    var mixed: [width_page_count]bool = @splat(false);
    for (width_sets) |set| {
        for (set.ranges) |r| {
            if (r.hi >= width_table_limit) @compileError("width range beyond width_table_limit");
            var page: usize = @as(usize, r.lo) >> 8;
            while (page <= @as(usize, r.hi) >> 8) : (page += 1) {
                const first = page << 8;
                if (r.lo <= first and r.hi >= first + 0xFF) width[page] = set.width else mixed[page] = true;
            }
        }
    }
    return .{ .width = width, .mixed = mixed };
}

const width_mixed_count = blk: {
    var n: usize = 0;
    for (widthPageKinds().mixed) |is_mixed| n += @intFromBool(is_mixed);
    if (n > 255 - width_mixed_base) @compileError("too many mixed-width pages for a u8 class");
    break :blk n;
};

const WidthTable = struct {
    class: [width_page_count]u8,
    mixed: [width_mixed_count][64]u8,
};

const width_table: WidthTable = blk: {
    @setEvalBranchQuota(400_000);
    const kinds = widthPageKinds();
    var class: [width_page_count]u8 = kinds.width;
    var mixed: [width_mixed_count][64]u8 = @splat(@splat(0b01_01_01_01)); // width 1 everywhere
    var next: u8 = 0;
    for (kinds.mixed, 0..) |is_mixed, page| {
        if (!is_mixed) continue;
        class[page] = width_mixed_base + next;
        next += 1;
    }
    for (width_sets) |set| {
        for (set.ranges) |r| {
            var page: usize = @as(usize, r.lo) >> 8;
            while (page <= @as(usize, r.hi) >> 8) : (page += 1) {
                if (!kinds.mixed[page]) continue;
                const pairs = &mixed[class[page] - width_mixed_base];
                var cp: usize = @max(@as(usize, r.lo), page << 8);
                const last: usize = @min(@as(usize, r.hi), (page << 8) | 0xFF);
                while (cp <= last) : (cp += 1) {
                    const slot = cp & 0xFF;
                    const shift: u3 = @intCast((slot & 3) * 2);
                    pairs[slot >> 2] = (pairs[slot >> 2] & ~(@as(u8, 3) << shift)) | (@as(u8, set.width) << shift);
                }
            }
        }
    }
    break :blk .{ .class = class, .mixed = mixed };
};

/// The other column of the wide glyph that covers (row, col): the trailer's
/// column for a lead cell, the lead's for a trailer. Null for a narrow cell,
/// and for a trailer left behind with no wide glyph before it.
pub fn widePartner(self: *const Grid, row: u16, col: u16) ?u16 {
    const cp = self.cellAtConst(row, col).char;
    if (cp == 0) {
        if (col > 0 and displayWidth(self.cellAtConst(row, col - 1).char) == 2) return col - 1;
        return null;
    }
    if (cp < 0x1100 or displayWidth(cp) != 2) return null;
    if (col + 1 < self.cols and self.cellAtConst(row, col + 1).char == 0) return col + 1;
    return null;
}

/// Write a character at the current cursor position with pen attributes, then
/// advance the cursor by the glyph's DISPLAY WIDTH (1 or 2). Wraps at the right
/// margin; a double-width glyph never straddles the margin. Zero-width
/// codepoints (combining marks) take no column and are dropped (a Cell holds a
/// single codepoint), keeping column counting in lockstep with the host.
pub fn write(self: *Grid, char_in: u21) void {
    var char = char_in;
    var cw: u16 = displayWidth(char);

    if (cw == 0) {
        // Combining mark / joiner / variation selector: occupies no column.
        self.markRowDirty(self.cursor_row);
        return;
    }

    const wrap_col: u16 = @intCast(self.getRightMargin());
    // A wide glyph that cannot fit between the margins at all (a one-column
    // pane, or a one-column DECSLRM region) becomes U+FFFD. Otherwise the
    // cursor would land past the right edge and the next ECH/DCH/ICH would
    // underflow its column arithmetic.
    if (cw > wrap_col -| @as(u16, @intCast(self.getLeftMargin()))) {
        char = 0xFFFD;
        cw = 1;
    }
    if (@as(u32, self.cursor_col) + cw > wrap_col) {
        if (self.auto_wrap) {
            // Wrap the whole glyph to the next line (never split a wide glyph).
            self.cursor_col = @intCast(self.getLeftMargin());
            self.cursorDown();
        } else {
            // DECAWM reset (ESC[?7l): keep the glyph within the last cw columns.
            self.cursor_col = wrap_col -| cw;
        }
    }

    const col = self.cursor_col;

    // Overwrite cleanup (left): if we land on the trailing half of an existing
    // wide glyph, blank its now-orphaned leading cell to the left. Guard on the
    // actual display width: a stale char==0 trailer (leftover from earlier
    // wide-glyph output) sitting over a freshly-written NARROW char at col-1 is
    // NOT an orphaned wide lead — blanking it eats a cell ("text is" → "textis").
    if (col > 0 and self.cellAt(self.cursor_row, col).char == 0 and displayWidth(self.cellAt(self.cursor_row, col - 1).char) == 2) {
        const lead = self.cellAt(self.cursor_row, col - 1);
        lead.* = .{ .bg = lead.bg };
    }

    const cell = self.cellAt(self.cursor_row, col);
    cell.char = char;
    cell.fg = self.pen_fg;
    cell.bg = self.pen_bg;
    cell.attrs = self.pen_attrs;
    cell.hyperlink_id = self.pen_hyperlink_id; // OSC 8 link, matching writeGroundBatch

    if (cw == 2 and col + 1 < self.cols) {
        // Trailer cell: char == 0 marks "owned by the wide glyph to the left".
        // It carries the same pen so the background stays contiguous; the
        // renderer, scrollback encoder and clipboard all skip char == 0.
        const trailer = self.cellAt(self.cursor_row, col + 1);
        trailer.* = .{ .char = 0, .fg = self.pen_fg, .bg = self.pen_bg, .attrs = self.pen_attrs };
    }

    // Overwrite cleanup (right): if the cell just past this glyph is now an
    // orphaned trailer (its lead sat inside the span we just wrote), blank it.
    const past = col + cw;
    if (past < self.cols and self.cellAt(self.cursor_row, past).char == 0) {
        const orphan = self.cellAt(self.cursor_row, past);
        orphan.* = .{ .bg = orphan.bg };
    }

    self.cursor_col = col + cw;
    self.markRowDirty(self.cursor_row);
}

/// Move the cursor down one row. On the scroll region's bottom row, scroll
/// the region up instead. Below the region the cursor moves down to the last
/// screen row and never scrolls (xterm), so a status line drawn under a
/// DECSTBM region does not scroll the region.
pub fn cursorDown(self: *Grid) void {
    if (self.cursor_row == self.scroll_bottom) {
        self.scrollUp();
    } else if (self.cursor_row + 1 < self.rows) {
        self.cursor_row += 1;
    }
}

/// Handle line feed: move cursor down one row (with scroll). Does NOT change column.
/// Per VT100/VT510: LF only moves down. CR (0x0D) handles column reset separately.
pub fn lineFeed(self: *Grid) void {
    self.cursorDown();
    self.markRowDirty(self.cursor_row);
}

/// Handle newline (CR+LF combined): move to left margin and down.
/// Used internally by Grid (e.g., write overflow). External callers should
/// use lineFeed() for LF and handle CR separately.
pub fn newline(self: *Grid) void {
    self.cursor_col = @intCast(self.getLeftMargin());
    self.cursorDown();
    self.markRowDirty(self.cursor_row);
}

/// Scroll the scroll region up by one line (content moves up, new blank line at bottom).
pub fn scrollUp(self: *Grid) void {
    self.scrollUpN(1);
}

/// Encode one row as SGR + UTF-8 text and append it to the scrollback, if
/// there is one. Shared by scrolling and by a resize that drops rows off the
/// top of the main screen. Best-effort: OOM drops the line.
fn pushRowToScrollback(self: *Grid, row_cells: []const Cell) void {
    const sb = self.scrollback orelse return;
    var line_buf: [4096]u8 = undefined;
    var len: usize = 0;
    var prev_fg: Color = .default;
    var prev_bg: Color = .default;
    var prev_attrs: Attrs = .{};

    for (row_cells) |*cell| {
        // Emit attribute reset + re-apply when attrs change
        const attrs_changed = @as(u8, @bitCast(cell.attrs)) != @as(u8, @bitCast(prev_attrs));
        if (attrs_changed) {
            // Reset all attrs, then re-apply active ones
            if (len + 4 <= line_buf.len) {
                @memcpy(line_buf[len..][0..4], "\x1b[0m");
                len += 4;
            }
            len = encodeAttrs(&line_buf, len, cell.attrs);
            // After reset, fg/bg need re-emitting
            if (!colorEql(cell.fg, .default))
                len = encodeSgrColor(&line_buf, len, cell.fg, false);
            if (!colorEql(cell.bg, .default))
                len = encodeSgrColor(&line_buf, len, cell.bg, true);
            prev_fg = cell.fg;
            prev_bg = cell.bg;
            prev_attrs = cell.attrs;
        } else {
            if (!colorEql(cell.fg, prev_fg)) {
                len = encodeSgrColor(&line_buf, len, cell.fg, false);
                prev_fg = cell.fg;
            }
            if (!colorEql(cell.bg, prev_bg)) {
                len = encodeSgrColor(&line_buf, len, cell.bg, true);
                prev_bg = cell.bg;
            }
        }

        // Encode character as UTF-8 (not just ASCII)
        if (cell.char >= 32) {
            len = encodeUtf8(&line_buf, len, cell.char);
        }
    }
    // Trim trailing spaces (but not SGR sequences)
    while (len > 0 and line_buf[len - 1] == ' ') {
        len -= 1;
    }
    _ = sb.pushLine(line_buf[0..len], self) catch null;
}

/// Scroll the scroll region up by n lines.
pub fn scrollUpN(self: *Grid, n: u16) void {
    const top: usize = self.scroll_top;
    const bottom: usize = self.scroll_bottom;
    const w: usize = self.cols;

    var i: u16 = 0;
    while (i < n) : (i += 1) {
        // Push the top line to scrollback before it's overwritten.
        // Only for full-width scrolls at screen top (not margin-bounded), and
        // NEVER on the alt screen — vim/htop/less/tmux scroll their full-screen
        // UI constantly, and that transient content must not leak into the
        // user's real scrollback history.
        const lm_check = self.getLeftMargin();
        const rm_check = self.getRightMargin();
        const is_margin_scroll = self.margins_enabled and (lm_check > 0 or rm_check < w);
        // Margin scrolls are left out, and so is a region that does not
        // start at the top row: lines leaving it are not leaving the screen.
        if (!is_margin_scroll and !self.on_alt_screen and top == 0) {
            self.pushRowToScrollback(self.cells[top * w ..][0..w]);
        }

        const lm = self.getLeftMargin();
        const rm = self.getRightMargin();
        if (self.margins_enabled and (lm > 0 or rm < w)) {
            // Margin-bounded scroll: shift only cells within margin columns
            const span = rm - lm;
            var row = top;
            while (row < bottom) : (row += 1) {
                const dst_start = row * w + lm;
                const src_start = (row + 1) * w + lm;
                @memcpy(self.cells[dst_start..][0..span], self.cells[src_start..][0..span]);
            }
            // Clear only margin columns in bottom row
            const clear_start = bottom * w + lm;
            for (self.cells[clear_start..][0..span]) |*c| c.* = self.erased();
        } else if (top == 0 and bottom + 1 == self.rows and self.isWindow(self.cells)) {
            // Whole screen scrolls: slide the window instead of copying.
            self.slideWindowUp();
            self.clearRow(@intCast(bottom));
        } else {
            // Full-width scroll (fast path)
            var row = top;
            while (row < bottom) : (row += 1) {
                const dst_start = row * w;
                const src_start = (row + 1) * w;
                @memcpy(self.cells[dst_start..][0..w], self.cells[src_start..][0..w]);
            }
            // Clear the bottom row of the scroll region
            self.clearRow(@intCast(bottom));
        }
        // Shift row_meta up within the scroll region
        if (self.row_meta.len > bottom) {
            var mr = top;
            while (mr < bottom) : (mr += 1) {
                self.row_meta[mr] = self.row_meta[mr + 1];
            }
            self.row_meta[bottom] = .{};
        }
    }
    self.markAllDirty();
}

/// Scroll the scroll region down by one line (content moves down, new blank line at top).
pub fn scrollDown(self: *Grid) void {
    self.scrollDownN(1);
}

/// Scroll the scroll region down by n lines.
pub fn scrollDownN(self: *Grid, n: u16) void {
    const top: usize = self.scroll_top;
    const bottom: usize = self.scroll_bottom;
    const w: usize = self.cols;

    var i: u16 = 0;
    while (i < n) : (i += 1) {
        const lm = self.getLeftMargin();
        const rm = self.getRightMargin();
        if (self.margins_enabled and (lm > 0 or rm < w)) {
            // Margin-bounded scroll: shift only cells within margin columns
            const span = rm - lm;
            var row = bottom;
            while (row > top) : (row -= 1) {
                const dst_start = row * w + lm;
                const src_start = (row - 1) * w + lm;
                @memcpy(self.cells[dst_start..][0..span], self.cells[src_start..][0..span]);
            }
            // Clear only margin columns in top row
            const clear_start = top * w + lm;
            for (self.cells[clear_start..][0..span]) |*c| c.* = self.erased();
        } else {
            // Full-width scroll (fast path)
            var row = bottom;
            while (row > top) : (row -= 1) {
                const dst_start = row * w;
                const src_start = (row - 1) * w;
                @memcpy(self.cells[dst_start..][0..w], self.cells[src_start..][0..w]);
            }
            // Clear the top row of the scroll region
            self.clearRow(@intCast(top));
        }
        // Shift row_meta down within the scroll region
        if (self.row_meta.len > bottom) {
            var mr = bottom;
            while (mr > top) : (mr -= 1) {
                self.row_meta[mr] = self.row_meta[mr - 1];
            }
            self.row_meta[top] = .{};
        }
    }
    self.markAllDirty();
}

/// The cell an erase leaves behind. teru exports TERM=xterm-256color, which
/// declares `bce` (back-color erase): erased, inserted and scrolled-in cells
/// take the current background color, and nothing else from the pen (xterm).
/// Resize and alt-screen setup use `Cell.blank()` instead.
pub inline fn erased(self: *const Grid) Cell {
    return .{ .bg = self.pen_bg };
}

/// Clear a single row to erased cells.
fn clearRow(self: *Grid, row: u16) void {
    const start: usize = @as(usize, row) * @as(usize, self.cols);
    const end = start + @as(usize, self.cols);
    const e = self.erased();
    for (self.cells[start..end]) |*c| c.* = e;
}

/// Clear an entire line (0 = cursor to end, 1 = start to cursor, 2 = whole line).
pub fn clearLine(self: *Grid, row: u16, mode: u8) void {
    const r: usize = @min(row, self.rows -| 1);
    const w: usize = self.cols;
    const row_start = r * w;

    switch (mode) {
        0 => {
            // Cursor to end of line
            const start = row_start + @as(usize, @min(self.cursor_col, self.cols));
            for (self.cells[start..row_start + w]) |*c| c.* = self.erased();
        },
        1 => {
            // Start of line to cursor (inclusive). Widen before +1: cursor_col
            // can equal cols after a deferred wrap, and at a large width the u16
            // `cursor_col + 1` traps before @min clamps it.
            const end = row_start + @min(@as(usize, self.cursor_col) + 1, @as(usize, self.cols));
            for (self.cells[row_start..end]) |*c| c.* = self.erased();
        },
        2 => {
            // Whole line
            self.clearRow(@intCast(r));
        },
        else => {},
    }
    self.markRowDirty(self.cursor_row);
}

/// Clear the screen (0 = cursor to end, 1 = start to cursor, 2 = whole screen, 3 = whole screen + scrollback).
pub fn clearScreen(self: *Grid, mode: u8) void {
    switch (mode) {
        0 => {
            // Cursor to end: clear rest of current line + all lines below
            self.clearLine(self.cursor_row, 0);
            var r = self.cursor_row + 1;
            while (r < self.rows) : (r += 1) {
                self.clearRow(r);
            }
        },
        1 => {
            // Start to cursor: clear all lines above + start of current line
            var r: u16 = 0;
            while (r < self.cursor_row) : (r += 1) {
                self.clearRow(r);
            }
            self.clearLine(self.cursor_row, 1);
        },
        2, 3 => {
            // Whole screen
            for (self.cells) |*c| c.* = self.erased();
        },
        else => {},
    }
    self.markAllDirty();
}

/// Copy the overlap of an old screen buffer into a new one (already blank),
/// starting at old row `shift`.
fn copyScreen(dst: []Cell, src: []const Cell, old_rows: u16, old_cols: u16, new_rows: u16, new_cols: u16, shift: u16) void {
    const rows_avail: usize = old_rows -| shift;
    const copy_rows = @min(rows_avail, @as(usize, new_rows));
    const copy_cols: usize = @min(old_cols, new_cols);
    var r: usize = 0;
    while (r < copy_rows) : (r += 1) {
        const old_start = (r + shift) * @as(usize, old_cols);
        const new_start = r * @as(usize, new_cols);
        @memcpy(dst[new_start..][0..copy_cols], src[old_start..][0..copy_cols]);
    }
}

/// Resize the grid, preserving content where possible.
///
/// When the main screen loses rows, the rows above the cursor go first (into
/// scrollback), so the cursor line and the newest output stay visible, as in
/// xterm and kitty. The inactive buffer is resized too, not blanked: while an
/// alt-screen program runs it holds the shell's main screen. Everything is
/// allocated before anything is freed, so an OOM leaves the grid unchanged.
pub fn resize(self: *Grid, allocator: std.mem.Allocator, new_rows: u16, new_cols: u16) !void {
    const new_total = @as(usize, new_rows) * @as(usize, new_cols);
    // Only one of `cells` / `alt_cells` can be the main-screen window.
    const cells_was_window = self.isWindow(self.cells);
    const alt_was_window = if (self.alt_cells) |alt| self.isWindow(alt) else false;

    const new_alloc = try allocator.alloc(Cell, if (cells_was_window) new_total * 2 else new_total);
    errdefer allocator.free(new_alloc);
    const new_alt_alloc: ?[]Cell = if (self.alt_cells != null)
        try allocator.alloc(Cell, if (alt_was_window) new_total * 2 else new_total)
    else
        null;
    errdefer if (new_alt_alloc) |a| allocator.free(a);
    const new_meta = try allocator.alloc(RowMeta, new_rows);
    // Nothing below can fail.

    // Rows the main screen drops off its top to keep its cursor line visible.
    const main_cursor_row = if (self.on_alt_screen) self.alt_saved_cursor_row else self.cursor_row;
    const shift: u16 = if (new_rows < self.rows)
        (@min(main_cursor_row, self.rows -| 1) + 1) -| new_rows
    else
        0;

    // The dropped rows go to scrollback only from the active main screen:
    // the keyframe encoder reads the active buffer.
    if (!self.on_alt_screen and shift > 0) {
        var r: usize = 0;
        while (r < shift) : (r += 1) {
            self.pushRowToScrollback(self.cells[r * @as(usize, self.cols) ..][0..self.cols]);
        }
    }

    const new_cells = new_alloc[0..new_total];
    for (new_cells) |*c| c.* = Cell.blank();
    copyScreen(new_cells, self.cells, self.rows, self.cols, new_rows, new_cols, if (self.on_alt_screen) 0 else shift);

    var new_alt: ?[]Cell = null;
    if (new_alt_alloc) |a| {
        const buf = a[0..new_total];
        for (buf) |*c| c.* = Cell.blank();
        copyScreen(buf, self.alt_cells.?, self.rows, self.cols, new_rows, new_cols, if (self.on_alt_screen) shift else 0);
        new_alt = buf;
    }

    // Free the old buffers. The window, if any, is freed through its backing.
    if (cells_was_window or alt_was_window) allocator.free(self.cells_backing);
    if (!cells_was_window) allocator.free(self.cells);
    if (self.alt_cells) |old_alt| {
        if (!alt_was_window) allocator.free(old_alt);
    }
    self.cells_backing = if (cells_was_window) new_alloc else if (alt_was_window) new_alt_alloc.? else self.cells_backing;
    self.cells = new_cells;
    self.alt_cells = new_alt;

    // Resize row_meta, shifted with the main screen, preserving existing marks
    for (new_meta) |*m| m.* = .{};
    const meta_avail = self.row_meta.len -| shift;
    const copy_meta = @min(meta_avail, @as(usize, new_rows));
    if (copy_meta > 0) {
        @memcpy(new_meta[0..copy_meta], self.row_meta[shift..][0..copy_meta]);
    }
    if (self.row_meta.len > 0) allocator.free(self.row_meta);
    self.row_meta = new_meta;

    self.rows = new_rows;
    self.cols = new_cols;
    self.scroll_bottom = new_rows -| 1;
    self.scroll_top = 0;
    // Clamp margins to new dimensions (reset if out of bounds)
    if (self.right_margin > new_cols or self.left_margin >= new_cols) {
        self.left_margin = 0;
        self.right_margin = 0;
        self.margins_enabled = false;
    }
    // The main screen's margins are parked in alt_saved_* while alt is active
    // and come back on leave. Clamp them with the same rule, or a resize while
    // on alt would restore out-of-range margins.
    if (self.alt_saved_right_margin > new_cols or self.alt_saved_left_margin >= new_cols) {
        self.alt_saved_left_margin = 0;
        self.alt_saved_right_margin = 0;
        self.alt_saved_margins_enabled = false;
    }

    // Move the cursors with the main screen's content, then clamp.
    if (self.on_alt_screen) {
        self.alt_saved_cursor_row -|= shift;
    } else {
        self.cursor_row -|= shift;
        self.saved_cursor_row -|= shift;
    }
    self.cursor_row = @min(self.cursor_row, new_rows -| 1);
    self.cursor_col = @min(self.cursor_col, new_cols -| 1);
    self.alt_saved_cursor_row = @min(self.alt_saved_cursor_row, new_rows -| 1);
    self.alt_saved_cursor_col = @min(self.alt_saved_cursor_col, new_cols -| 1);
    self.markAllDirty();
}

// ── Dirty tracking helpers ────────────────────────────────────

/// Mark a single row as dirty (expands the dirty range).
pub inline fn markRowDirty(self: *Grid, row: u16) void {
    if (!self.dirty) {
        self.dirty = true;
        self.dirty_row_min = row;
        self.dirty_row_max = row;
    } else if (self.dirty_row_min <= self.dirty_row_max) {
        // Only expand a valid tracked range. When dirty is already set but the
        // range is the inverted sentinel (min > max), external code requested a
        // full repaint via `grid.dirty = true` — narrowing it to one row here
        // would silently drop that request (renderDirty reads min > max as
        // "all rows dirty"). Leave the sentinel intact.
        if (row < self.dirty_row_min) self.dirty_row_min = row;
        if (row > self.dirty_row_max) self.dirty_row_max = row;
    }
}

/// Mark all rows dirty (resize, scroll, clear screen).
pub inline fn markAllDirty(self: *Grid) void {
    self.dirty = true;
    self.dirty_row_min = 0;
    self.dirty_row_max = self.rows -| 1;
}

/// Reset dirty state after rendering.
/// Sets inverted range so that external `grid.dirty = true` (without
/// markRowDirty) is detected as "all rows dirty" by renderDirty.
pub inline fn clearDirty(self: *Grid) void {
    self.dirty = false;
    self.dirty_row_min = self.rows; // sentinel: min > max means "no tracked range"
    self.dirty_row_max = 0;
}

// ── Left/right margin helpers (DECLRMM / DECSLRM) ──────────────

/// Return the effective left margin column (0-based).
pub fn getLeftMargin(self: *const Grid) usize {
    return if (self.margins_enabled) self.left_margin else 0;
}

/// Return the effective right margin column (exclusive, so the range is [left..right)).
pub fn getRightMargin(self: *const Grid) usize {
    return if (self.margins_enabled and self.right_margin > 0) self.right_margin else self.cols;
}

/// Set left/right margins (0-based left, exclusive right).
/// Ignores invalid values (left >= right, out of bounds).
pub fn setMargins(self: *Grid, left: u16, right: u16) void {
    const r = if (right == 0 or right > self.cols) self.cols else right;
    if (left >= r) return; // invalid: ignore per VT510 spec
    self.left_margin = left;
    self.right_margin = r;
}

/// Set cursor position (1-based coordinates, as per VT convention).
/// Clamps to grid bounds. Pass 0 or 1 for top-left.
pub fn setCursorPos(self: *Grid, row: u16, col: u16) void {
    self.cursor_row = if (row == 0) 0 else @min(row - 1, self.rows -| 1);
    self.cursor_col = if (col == 0) 0 else @min(col - 1, self.cols -| 1);
}

/// Reset pen attributes to defaults.
pub fn resetPen(self: *Grid) void {
    self.pen_fg = .default;
    self.pen_bg = .default;
    self.pen_attrs = .{};
}

/// Save cursor position.
pub fn saveCursor(self: *Grid) void {
    self.saved_cursor_row = self.cursor_row;
    self.saved_cursor_col = self.cursor_col;
}

/// Restore saved cursor position.
pub fn restoreCursor(self: *Grid) void {
    self.cursor_row = @min(self.saved_cursor_row, self.rows -| 1);
    self.cursor_col = @min(self.saved_cursor_col, self.cols -| 1);
}

/// Switch to alternate screen buffer. Saves cursor and main cells,
/// clears the alt screen, and positions cursor at (0,0).
/// If alt_cells hasn't been allocated yet, allocates them.
pub fn switchToAltScreen(self: *Grid, allocator: std.mem.Allocator) !void {
    // Save main screen cursor
    self.alt_saved_cursor_row = self.cursor_row;
    self.alt_saved_cursor_col = self.cursor_col;

    const total = @as(usize, self.rows) * @as(usize, self.cols);

    if (self.alt_cells) |alt| {
        // Alt buffer already allocated — swap cells into it
        // Store main cells in alt_cells, use alt as active cells
        const main_cells = self.cells;
        self.cells = alt;
        self.alt_cells = main_cells;
    } else {
        // First time: allocate alt buffer, swap main into it
        const alt = try allocator.alloc(Cell, total);
        // Move main cells to alt storage
        const main_cells = self.cells;
        self.alt_cells = main_cells;
        self.cells = alt;
    }

    // Save margin state from main screen
    self.alt_saved_left_margin = self.left_margin;
    self.alt_saved_right_margin = self.right_margin;
    self.alt_saved_margins_enabled = self.margins_enabled;

    // Clear the now-active alt screen + reset margins
    for (self.cells) |*c| c.* = Cell.blank();
    self.cursor_row = 0;
    self.cursor_col = 0;
    self.scroll_top = 0;
    self.scroll_bottom = self.rows -| 1;
    self.left_margin = 0;
    self.right_margin = 0;
    self.margins_enabled = false;
    self.on_alt_screen = true;
    self.markAllDirty();
}

/// Switch back to the main screen buffer. Restores saved cursor and
/// swaps the main cells back into active use.
pub fn switchToMainScreen(self: *Grid) void {
    if (self.alt_cells) |main_cells| {
        // Swap: alt_cells holds main, cells is alt
        const alt = self.cells;
        self.cells = main_cells;
        self.alt_cells = alt;
    }

    // Restore main screen cursor and margin state
    self.cursor_row = @min(self.alt_saved_cursor_row, self.rows -| 1);
    self.cursor_col = @min(self.alt_saved_cursor_col, self.cols -| 1);
    self.scroll_top = 0;
    self.scroll_bottom = self.rows -| 1;
    self.left_margin = self.alt_saved_left_margin;
    self.right_margin = self.alt_saved_right_margin;
    self.margins_enabled = self.alt_saved_margins_enabled;
    self.on_alt_screen = false;
    self.markAllDirty();
}

/// Insert n blank lines at the cursor row (within scroll region).
/// Lines below shift down; lines pushed past scroll_bottom are lost.
/// When L/R margins are active and cursor is within them, only cells
/// within [left_margin..right_margin) are shifted; cursor moves to left_margin.
pub fn insertLines(self: *Grid, n: u16) void {
    if (self.cursor_row < self.scroll_top or self.cursor_row > self.scroll_bottom) return;
    const count = @min(n, self.scroll_bottom - self.cursor_row + 1);
    const w: usize = self.cols;
    const lm = self.getLeftMargin();
    const rm = self.getRightMargin();
    const margin_bounded = self.margins_enabled and (lm > 0 or rm < w);

    // If margins are active, no-op if cursor is outside L/R margins
    if (margin_bounded) {
        if (self.cursor_col < lm or self.cursor_col >= rm) return;
    }

    var i: u16 = 0;
    while (i < count) : (i += 1) {
        if (margin_bounded) {
            const span = rm - lm;
            // Shift margin cells down from scroll_bottom toward cursor_row
            var row: usize = self.scroll_bottom;
            while (row > self.cursor_row) : (row -= 1) {
                const dst = row * w + lm;
                const src = (row - 1) * w + lm;
                @memcpy(self.cells[dst..][0..span], self.cells[src..][0..span]);
            }
            // Clear only margin columns at cursor_row
            const clear_start = @as(usize, self.cursor_row) * w + lm;
            for (self.cells[clear_start..][0..span]) |*c| c.* = self.erased();
        } else {
            // Full-width: shift entire rows
            var row: usize = self.scroll_bottom;
            while (row > self.cursor_row) : (row -= 1) {
                const dst = row * w;
                const src = (row - 1) * w;
                @memcpy(self.cells[dst..][0..w], self.cells[src..][0..w]);
            }
            self.clearRow(self.cursor_row);
        }
    }
    if (margin_bounded) {
        self.cursor_col = @intCast(lm);
    }
    self.markAllDirty();
}

/// Delete n lines at the cursor row (within scroll region).
/// Lines below shift up; blank lines appear at scroll_bottom.
/// When L/R margins are active and cursor is within them, only cells
/// within [left_margin..right_margin) are shifted; cursor moves to left_margin.
pub fn deleteLines(self: *Grid, n: u16) void {
    if (self.cursor_row < self.scroll_top or self.cursor_row > self.scroll_bottom) return;
    const count = @min(n, self.scroll_bottom - self.cursor_row + 1);
    const w: usize = self.cols;
    const lm = self.getLeftMargin();
    const rm = self.getRightMargin();
    const margin_bounded = self.margins_enabled and (lm > 0 or rm < w);

    // If margins are active, no-op if cursor is outside L/R margins
    if (margin_bounded) {
        if (self.cursor_col < lm or self.cursor_col >= rm) return;
    }

    var i: u16 = 0;
    while (i < count) : (i += 1) {
        if (margin_bounded) {
            const span = rm - lm;
            // Shift margin cells up from cursor_row toward scroll_bottom
            var row: usize = self.cursor_row;
            while (row < self.scroll_bottom) : (row += 1) {
                const dst = row * w + lm;
                const src = (row + 1) * w + lm;
                @memcpy(self.cells[dst..][0..span], self.cells[src..][0..span]);
            }
            // Clear only margin columns at scroll_bottom
            const clear_start = @as(usize, self.scroll_bottom) * w + lm;
            for (self.cells[clear_start..][0..span]) |*c| c.* = self.erased();
        } else {
            // Full-width: shift entire rows
            var row: usize = self.cursor_row;
            while (row < self.scroll_bottom) : (row += 1) {
                const dst = row * w;
                const src = (row + 1) * w;
                @memcpy(self.cells[dst..][0..w], self.cells[src..][0..w]);
            }
            self.clearRow(@intCast(self.scroll_bottom));
        }
    }
    if (margin_bounded) {
        self.cursor_col = @intCast(lm);
    }
    self.markAllDirty();
}

/// Delete n characters at cursor position, shifting the rest of the line left.
/// Blank cells appear at the right edge (or right margin when margins active).
pub fn deleteChars(self: *Grid, n: u16) void {
    const row: usize = self.cursor_row;
    const col: usize = @min(self.cursor_col, self.cols);
    const w: usize = self.cols;
    const lm = self.getLeftMargin();
    const rm = self.getRightMargin();
    const margin_bounded = self.margins_enabled and (lm > 0 or rm < w);

    // No-op if cursor outside [left_margin..right_margin)
    if (margin_bounded) {
        if (col < lm or col >= rm) return;
    }

    const right_edge = if (margin_bounded) rm else w;
    const count: usize = @min(n, right_edge - col);
    const row_start = row * w;

    // Shift cells left from cursor+count..right_edge to cursor
    if (col + count < right_edge) {
        const remaining = right_edge - col - count;
        const dst = row_start + col;
        const src = row_start + col + count;
        var j: usize = 0;
        while (j < remaining) : (j += 1) {
            self.cells[dst + j] = self.cells[src + j];
        }
    }
    // Blank the rightmost cells within the bounded region
    const blank_start = row_start + right_edge - count;
    for (self.cells[blank_start..row_start + right_edge]) |*c| c.* = self.erased();
    self.markRowDirty(self.cursor_row);
}

/// Insert n blank characters at cursor position, shifting existing chars right.
/// Characters pushed past the right edge (or right margin) are lost.
pub fn insertBlanks(self: *Grid, n: u16) void {
    const row: usize = self.cursor_row;
    const col: usize = @min(self.cursor_col, self.cols);
    const w: usize = self.cols;
    const lm = self.getLeftMargin();
    const rm = self.getRightMargin();
    const margin_bounded = self.margins_enabled and (lm > 0 or rm < w);

    // No-op if cursor outside [left_margin..right_margin)
    if (margin_bounded) {
        if (col < lm or col >= rm) return;
    }

    const right_edge = if (margin_bounded) rm else w;
    const count: usize = @min(n, right_edge - col);
    const row_start = row * w;

    // Shift cells right (from end to avoid overlap), bounded by right_edge
    if (col + count < right_edge) {
        const remaining = right_edge - col - count;
        var j: usize = remaining;
        while (j > 0) {
            j -= 1;
            self.cells[row_start + col + count + j] = self.cells[row_start + col + j];
        }
    }
    // Blank the inserted cells
    for (self.cells[row_start + col ..][0..count]) |*c| c.* = self.erased();
    self.markRowDirty(self.cursor_row);
}

/// Erase n characters at cursor position (overwrite with blanks, no shift).
/// ECH — erase characters. Per VT510, NOT bounded by left/right margins.
pub fn eraseChars(self: *Grid, n: u16) void {
    const row: usize = self.cursor_row;
    const col: usize = @min(self.cursor_col, self.cols);
    const w: usize = self.cols;
    const count: usize = @min(n, w - col);
    const row_start = row * w;

    for (self.cells[row_start + col ..][0..count]) |*c| c.* = self.erased();
    self.markRowDirty(self.cursor_row);
}

// ── Tests ────────────────────────────────────────────────────────

test "init and deinit" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);

    try std.testing.expectEqual(@as(u16, 24), grid.rows);
    try std.testing.expectEqual(@as(u16, 80), grid.cols);
    try std.testing.expectEqual(@as(u16, 0), grid.cursor_row);
    try std.testing.expectEqual(@as(u16, 0), grid.cursor_col);
    try std.testing.expectEqual(@as(u16, 23), grid.scroll_bottom);
    try std.testing.expectEqual(@as(usize, 24 * 80), grid.cells.len);

    // All cells should be blank spaces
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(23, 79).char);
}

test "write characters and cursor advance" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);

    grid.write('H');
    grid.write('i');
    grid.write('!');

    try std.testing.expectEqual(@as(u21, 'H'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'i'), grid.cellAtConst(0, 1).char);
    try std.testing.expectEqual(@as(u21, '!'), grid.cellAtConst(0, 2).char);
    try std.testing.expectEqual(@as(u16, 0), grid.cursor_row);
    try std.testing.expectEqual(@as(u16, 3), grid.cursor_col);
}

test "write: writing onto a stale wide-glyph trailer must not eat the narrow cell before it" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 4, 20);
    defer grid.deinit(allocator);

    // Inconsistent leftover state: a real narrow char at col 4 and a stale
    // wide-glyph trailer (char==0) at col 5 with NO width-2 lead at col 4 —
    // the kind of residue a redraw can land on after earlier wide-glyph output.
    grid.cellAt(0, 4).char = 't';
    grid.cellAt(0, 5).char = 0;
    // Cursor lands on the trailer (col 5) and writes a narrow 'i' onto it.
    grid.cursor_row = 0;
    grid.cursor_col = 5;
    grid.write('i');
    // The narrow 't' at col 4 is NOT an orphaned wide lead — it must survive.
    try std.testing.expectEqual(@as(u21, 't'), grid.cellAtConst(0, 4).char);
    try std.testing.expectEqual(@as(u21, 'i'), grid.cellAtConst(0, 5).char);

    // And a REAL orphaned wide lead must still be cleaned: 你 (width 2) at
    // col 10 leaves a trailer at col 11; overwriting the trailer blanks the lead.
    grid.cursor_row = 0;
    grid.cursor_col = 10;
    grid.write(0x4F60); // 你 → lead col10, trailer col11
    grid.cursor_row = 0;
    grid.cursor_col = 11;
    grid.write('z');
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 10).char); // lead blanked
    try std.testing.expectEqual(@as(u21, 'z'), grid.cellAtConst(0, 11).char);
}

test "write wraps at right margin" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 4);
    defer grid.deinit(allocator);

    // Write 5 chars into a 4-col grid
    grid.write('A');
    grid.write('B');
    grid.write('C');
    grid.write('D');
    // cursor_col is now 4, which == cols. Next write triggers wrap.
    grid.write('E');

    try std.testing.expectEqual(@as(u21, 'A'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'D'), grid.cellAtConst(0, 3).char);
    try std.testing.expectEqual(@as(u21, 'E'), grid.cellAtConst(1, 0).char);
    try std.testing.expectEqual(@as(u16, 1), grid.cursor_row);
    try std.testing.expectEqual(@as(u16, 1), grid.cursor_col);
}

test "newline moves cursor and scrolls" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 4);
    defer grid.deinit(allocator);

    grid.write('A');
    grid.newline();
    grid.write('B');
    grid.newline();
    grid.write('C');

    try std.testing.expectEqual(@as(u21, 'A'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'B'), grid.cellAtConst(1, 0).char);
    try std.testing.expectEqual(@as(u21, 'C'), grid.cellAtConst(2, 0).char);

    // One more newline should scroll: row 0 ('A') gone, 'B' moves to row 0
    grid.newline();
    grid.write('D');

    try std.testing.expectEqual(@as(u21, 'B'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'C'), grid.cellAtConst(1, 0).char);
    try std.testing.expectEqual(@as(u21, 'D'), grid.cellAtConst(2, 0).char);
}

test "scrollUp shifts content up" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 4);
    defer grid.deinit(allocator);

    // Fill rows: row 0 = 'A', row 1 = 'B', row 2 = 'C'
    grid.cellAt(0, 0).char = 'A';
    grid.cellAt(1, 0).char = 'B';
    grid.cellAt(2, 0).char = 'C';

    grid.scrollUp();

    try std.testing.expectEqual(@as(u21, 'B'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'C'), grid.cellAtConst(1, 0).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(2, 0).char); // cleared
}

test "full-screen scrolls keep content across the window wrapping back" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 2);
    defer grid.deinit(allocator);

    // Write one numbered line per scroll; the window wraps every 3 lines,
    // so 20 scrolls cross the end of the backing several times.
    var n: u21 = 0;
    while (n < 20) : (n += 1) {
        grid.cellAt(2, 0).char = 'a' + n;
        grid.cellAt(2, 1).char = 'A' + n;
        grid.scrollUp();
        try std.testing.expectEqual(@as(u21, 'a' + n), grid.cellAtConst(1, 0).char);
        try std.testing.expectEqual(@as(u21, 'A' + n), grid.cellAtConst(1, 1).char);
        try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(2, 0).char);
        if (n > 0) try std.testing.expectEqual(@as(u21, 'a' + n - 1), grid.cellAtConst(0, 0).char);
    }

    // Alt screen round trip keeps the main screen, wherever its window is.
    try grid.switchToAltScreen(allocator);
    grid.scrollUp();
    grid.switchToMainScreen();
    try std.testing.expectEqual(@as(u21, 'a' + 19), grid.cellAtConst(1, 0).char);

    // Resizing on either screen must not leak or double-free the backing.
    try grid.resize(allocator, 4, 3);
    try std.testing.expectEqual(@as(u21, 'a' + 19), grid.cellAtConst(1, 0).char);
    try grid.switchToAltScreen(allocator);
    try grid.resize(allocator, 2, 2);
    grid.switchToMainScreen();
    grid.scrollUp();
    grid.scrollUp();
}

test "scrollDown shifts content down" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 4);
    defer grid.deinit(allocator);

    grid.cellAt(0, 0).char = 'A';
    grid.cellAt(1, 0).char = 'B';
    grid.cellAt(2, 0).char = 'C';

    grid.scrollDown();

    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 0).char); // cleared
    try std.testing.expectEqual(@as(u21, 'A'), grid.cellAtConst(1, 0).char);
    try std.testing.expectEqual(@as(u21, 'B'), grid.cellAtConst(2, 0).char);
}

test "clearScreen mode 2 clears all" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 4);
    defer grid.deinit(allocator);

    grid.write('X');
    grid.write('Y');
    grid.clearScreen(2);

    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 1).char);
}

test "clearLine modes" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 5);
    defer grid.deinit(allocator);

    // Fill row 0
    var col: u16 = 0;
    while (col < 5) : (col += 1) {
        grid.cellAt(0, col).char = 'A' + @as(u21, col);
    }
    // Position cursor at column 2
    grid.cursor_row = 0;
    grid.cursor_col = 2;

    // Mode 0: clear from cursor to end
    grid.clearLine(0, 0);
    try std.testing.expectEqual(@as(u21, 'A'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'B'), grid.cellAtConst(0, 1).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 2).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 3).char);
}

test "resize preserves content" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 4);
    defer grid.deinit(allocator);

    grid.cellAt(0, 0).char = 'X';
    grid.cellAt(1, 1).char = 'Y';

    try grid.resize(allocator, 5, 6);

    try std.testing.expectEqual(@as(u16, 5), grid.rows);
    try std.testing.expectEqual(@as(u16, 6), grid.cols);
    try std.testing.expectEqual(@as(u21, 'X'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'Y'), grid.cellAtConst(1, 1).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(4, 5).char);
}

test "resize shrinks and clamps cursor" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 10, 10);
    defer grid.deinit(allocator);

    grid.cursor_row = 8;
    grid.cursor_col = 9;

    try grid.resize(allocator, 5, 5);

    try std.testing.expectEqual(@as(u16, 4), grid.cursor_row);
    try std.testing.expectEqual(@as(u16, 4), grid.cursor_col);
}

test "setCursorPos 1-based" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);

    grid.setCursorPos(5, 10);
    try std.testing.expectEqual(@as(u16, 4), grid.cursor_row);
    try std.testing.expectEqual(@as(u16, 9), grid.cursor_col);

    // Clamp to bounds
    grid.setCursorPos(100, 200);
    try std.testing.expectEqual(@as(u16, 23), grid.cursor_row);
    try std.testing.expectEqual(@as(u16, 79), grid.cursor_col);

    // 0 means 1 (VT convention)
    grid.setCursorPos(0, 0);
    try std.testing.expectEqual(@as(u16, 0), grid.cursor_row);
    try std.testing.expectEqual(@as(u16, 0), grid.cursor_col);
}

test "pen attributes applied to written cells" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 10);
    defer grid.deinit(allocator);

    grid.pen_attrs.bold = true;
    grid.pen_fg = .{ .indexed = 1 };
    grid.write('B');

    const cell = grid.cellAtConst(0, 0);
    try std.testing.expect(cell.attrs.bold);
    try std.testing.expectEqual(Color{ .indexed = 1 }, cell.fg);

    grid.resetPen();
    grid.write('N');
    const cell2 = grid.cellAtConst(0, 1);
    try std.testing.expect(!cell2.attrs.bold);
    try std.testing.expectEqual(Color.default, cell2.fg);
}

test "save and restore cursor" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit(allocator);

    grid.cursor_row = 5;
    grid.cursor_col = 10;
    grid.saveCursor();

    grid.cursor_row = 20;
    grid.cursor_col = 70;
    grid.restoreCursor();

    try std.testing.expectEqual(@as(u16, 5), grid.cursor_row);
    try std.testing.expectEqual(@as(u16, 10), grid.cursor_col);
}

test "scrollUp pushes line to scrollback" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 10);
    defer grid.deinit(allocator);

    var sb = Scrollback.init(allocator, .{ .keyframe_interval = 100 });
    defer sb.deinit();
    grid.scrollback = &sb;

    // Fill row 0 with "Hello"
    grid.cellAt(0, 0).char = 'H';
    grid.cellAt(0, 1).char = 'e';
    grid.cellAt(0, 2).char = 'l';
    grid.cellAt(0, 3).char = 'l';
    grid.cellAt(0, 4).char = 'o';
    // Columns 5-9 are spaces (should be trimmed)

    grid.scrollUp();

    // Scrollback should have captured one line
    try std.testing.expectEqual(@as(u64, 1), sb.total_lines);
    // The delta should contain "Hello" (5 bytes, trailing spaces trimmed)
    try std.testing.expectEqual(@as(usize, 1), sb.deltas.items.len);
    try std.testing.expectEqualStrings("Hello", sb.deltas.items[0].vt_bytes);
}

test "alt screen scroll does NOT pollute scrollback" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 10);
    defer grid.deinit(allocator);

    var sb = Scrollback.init(allocator, .{ .keyframe_interval = 100 });
    defer sb.deinit();
    grid.scrollback = &sb;

    // On the alt screen (vim/htop), scrolling the full-screen UI must NOT
    // capture lines into the user's history.
    try grid.switchToAltScreen(allocator);
    grid.cellAt(0, 0).char = 'V'; // pretend a full-screen app drew here
    grid.scrollUp();
    grid.scrollUp();
    try std.testing.expectEqual(@as(u64, 0), sb.total_lines);

    // Back on the main screen, capture resumes normally.
    grid.switchToMainScreen();
    grid.cellAt(0, 0).char = 'H';
    grid.scrollUp();
    try std.testing.expectEqual(@as(u64, 1), sb.total_lines);
}

test "scrollUp with no scrollback is safe" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 4);
    defer grid.deinit(allocator);

    // scrollback is null by default — scrollUp should not crash
    grid.cellAt(0, 0).char = 'X';
    grid.scrollUp();

    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(2, 0).char);
}

test "insertLines" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 4, 3);
    defer grid.deinit(allocator);

    grid.cellAt(0, 0).char = 'A';
    grid.cellAt(1, 0).char = 'B';
    grid.cellAt(2, 0).char = 'C';
    grid.cellAt(3, 0).char = 'D';

    grid.cursor_row = 1;
    grid.insertLines(1);

    try std.testing.expectEqual(@as(u21, 'A'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(1, 0).char);
    try std.testing.expectEqual(@as(u21, 'B'), grid.cellAtConst(2, 0).char);
    try std.testing.expectEqual(@as(u21, 'C'), grid.cellAtConst(3, 0).char);
}

test "deleteLines" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 4, 3);
    defer grid.deinit(allocator);

    grid.cellAt(0, 0).char = 'A';
    grid.cellAt(1, 0).char = 'B';
    grid.cellAt(2, 0).char = 'C';
    grid.cellAt(3, 0).char = 'D';

    grid.cursor_row = 1;
    grid.deleteLines(1);

    try std.testing.expectEqual(@as(u21, 'A'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'C'), grid.cellAtConst(1, 0).char);
    try std.testing.expectEqual(@as(u21, 'D'), grid.cellAtConst(2, 0).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(3, 0).char);
}

test "deleteChars" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 5);
    defer grid.deinit(allocator);

    grid.cellAt(0, 0).char = 'A';
    grid.cellAt(0, 1).char = 'B';
    grid.cellAt(0, 2).char = 'C';
    grid.cellAt(0, 3).char = 'D';
    grid.cellAt(0, 4).char = 'E';

    grid.cursor_row = 0;
    grid.cursor_col = 1;
    grid.deleteChars(2);

    try std.testing.expectEqual(@as(u21, 'A'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'D'), grid.cellAtConst(0, 1).char);
    try std.testing.expectEqual(@as(u21, 'E'), grid.cellAtConst(0, 2).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 3).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 4).char);
}

test "insertBlanks" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 5);
    defer grid.deinit(allocator);

    grid.cellAt(0, 0).char = 'A';
    grid.cellAt(0, 1).char = 'B';
    grid.cellAt(0, 2).char = 'C';
    grid.cellAt(0, 3).char = 'D';
    grid.cellAt(0, 4).char = 'E';

    grid.cursor_row = 0;
    grid.cursor_col = 1;
    grid.insertBlanks(2);

    try std.testing.expectEqual(@as(u21, 'A'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 1).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 2).char);
    try std.testing.expectEqual(@as(u21, 'B'), grid.cellAtConst(0, 3).char);
    try std.testing.expectEqual(@as(u21, 'C'), grid.cellAtConst(0, 4).char);
}

test "eraseChars" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 5);
    defer grid.deinit(allocator);

    grid.cellAt(0, 0).char = 'A';
    grid.cellAt(0, 1).char = 'B';
    grid.cellAt(0, 2).char = 'C';
    grid.cellAt(0, 3).char = 'D';
    grid.cellAt(0, 4).char = 'E';

    grid.cursor_row = 0;
    grid.cursor_col = 1;
    grid.eraseChars(3);

    try std.testing.expectEqual(@as(u21, 'A'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 1).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 2).char);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 3).char);
    try std.testing.expectEqual(@as(u21, 'E'), grid.cellAtConst(0, 4).char);
}

test "switchToAltScreen and switchToMainScreen" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 4);
    defer grid.deinit(allocator);

    // Write content to main screen
    grid.cellAt(0, 0).char = 'M';
    grid.cellAt(0, 1).char = 'A';
    grid.cellAt(0, 2).char = 'I';
    grid.cellAt(0, 3).char = 'N';
    grid.cursor_row = 2;
    grid.cursor_col = 3;

    // Switch to alt screen
    try grid.switchToAltScreen(allocator);

    // Alt screen should be blank
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u16, 0), grid.cursor_row);
    try std.testing.expectEqual(@as(u16, 0), grid.cursor_col);

    // Write on alt screen
    grid.cellAt(1, 0).char = 'A';
    grid.cellAt(1, 1).char = 'L';
    grid.cellAt(1, 2).char = 'T';

    // Switch back to main
    grid.switchToMainScreen();

    // Main content should be restored
    try std.testing.expectEqual(@as(u21, 'M'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'A'), grid.cellAtConst(0, 1).char);
    try std.testing.expectEqual(@as(u21, 'I'), grid.cellAtConst(0, 2).char);
    try std.testing.expectEqual(@as(u21, 'N'), grid.cellAtConst(0, 3).char);
    // Main cursor should be restored
    try std.testing.expectEqual(@as(u16, 2), grid.cursor_row);
    try std.testing.expectEqual(@as(u16, 3), grid.cursor_col);
}

test "row_meta initialized to none" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 5, 10);
    defer grid.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 5), grid.row_meta.len);
    for (grid.row_meta) |meta| {
        try std.testing.expectEqual(PromptMark.none, meta.prompt_mark);
        try std.testing.expectEqual(@as(?u8, null), meta.exit_code);
    }
}

test "row_meta scrolls with content" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 4);
    defer grid.deinit(allocator);

    // Set prompt marks
    grid.row_meta[0].prompt_mark = .prompt_start;
    grid.row_meta[1].prompt_mark = .output_start;
    grid.row_meta[2].prompt_mark = .output_end;
    grid.row_meta[2].exit_code = 0;

    // Scroll up: row 0 lost, rows shift up, new bottom row cleared
    grid.scrollUp();

    try std.testing.expectEqual(PromptMark.output_start, grid.row_meta[0].prompt_mark);
    try std.testing.expectEqual(PromptMark.output_end, grid.row_meta[1].prompt_mark);
    try std.testing.expectEqual(@as(?u8, 0), grid.row_meta[1].exit_code);
    try std.testing.expectEqual(PromptMark.none, grid.row_meta[2].prompt_mark);
    try std.testing.expectEqual(@as(?u8, null), grid.row_meta[2].exit_code);
}

test "row_meta preserved on resize" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 4, 10);
    defer grid.deinit(allocator);

    grid.row_meta[0].prompt_mark = .prompt_start;
    grid.row_meta[1].prompt_mark = .input_start;
    grid.row_meta[2].prompt_mark = .output_start;
    grid.row_meta[3].prompt_mark = .output_end;
    grid.row_meta[3].exit_code = 1;

    // Grow: marks preserved
    try grid.resize(allocator, 6, 10);
    try std.testing.expectEqual(@as(usize, 6), grid.row_meta.len);
    try std.testing.expectEqual(PromptMark.prompt_start, grid.row_meta[0].prompt_mark);
    try std.testing.expectEqual(PromptMark.output_end, grid.row_meta[3].prompt_mark);
    try std.testing.expectEqual(@as(?u8, 1), grid.row_meta[3].exit_code);
    try std.testing.expectEqual(PromptMark.none, grid.row_meta[5].prompt_mark);

    // Shrink: only first 3 rows survive
    try grid.resize(allocator, 3, 10);
    try std.testing.expectEqual(@as(usize, 3), grid.row_meta.len);
    try std.testing.expectEqual(PromptMark.prompt_start, grid.row_meta[0].prompt_mark);
    try std.testing.expectEqual(PromptMark.output_start, grid.row_meta[2].prompt_mark);
}

test "scrollDown shifts row_meta down" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 4);
    defer grid.deinit(allocator);

    grid.row_meta[0].prompt_mark = .prompt_start;
    grid.row_meta[1].prompt_mark = .output_start;
    grid.row_meta[2].prompt_mark = .output_end;

    grid.scrollDown();

    // Row 0 should be cleared (new blank line at top)
    try std.testing.expectEqual(PromptMark.none, grid.row_meta[0].prompt_mark);
    // Old rows shift down
    try std.testing.expectEqual(PromptMark.prompt_start, grid.row_meta[1].prompt_mark);
    try std.testing.expectEqual(PromptMark.output_start, grid.row_meta[2].prompt_mark);
}

test "displayWidth: narrow, wide, zero-width, and PUA stays narrow" {
    try std.testing.expectEqual(@as(u16, 1), displayWidth('A'));
    try std.testing.expectEqual(@as(u16, 1), displayWidth(0x00E9)); // é precomposed
    try std.testing.expectEqual(@as(u16, 2), displayWidth(0x4F60)); // 你 CJK
    try std.testing.expectEqual(@as(u16, 2), displayWidth(0xFF21)); // fullwidth A
    try std.testing.expectEqual(@as(u16, 2), displayWidth(0x1F389)); // 🎉
    try std.testing.expectEqual(@as(u16, 2), displayWidth(0x2728)); // ✨ (BMP emoji-presentation)
    try std.testing.expectEqual(@as(u16, 2), displayWidth(0x2705)); // ✅
    try std.testing.expectEqual(@as(u16, 0), displayWidth(0x0301)); // combining acute
    try std.testing.expectEqual(@as(u16, 0), displayWidth(0x200D)); // ZWJ
    try std.testing.expectEqual(@as(u16, 0), displayWidth(0xFE0F)); // VS16
    // Powerline/Nerd PUA must NOT be width 2, or it re-introduces misalignment.
    try std.testing.expectEqual(@as(u16, 1), displayWidth(0xE0B0)); // powerline separator
    try std.testing.expectEqual(@as(u16, 1), displayWidth(0xF00C)); // nerd check
}

test "displayWidth: the lookup table agrees with the range lists for every codepoint" {
    var cp: u21 = 0;
    while (true) : (cp += 1) {
        if (displayWidth(cp) != displayWidthScan(cp)) {
            std.debug.print("width mismatch at U+{X}: table {d}, ranges {d}\n", .{ cp, displayWidth(cp), displayWidthScan(cp) });
            return error.TestExpectedEqual;
        }
        if (cp == 0x10FFFF) break;
    }
}

test "write: wide glyph occupies two cells with a trailer and advances by 2" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 2, 10);
    defer grid.deinit(allocator);

    grid.write('A');
    grid.write(0x4F60); // 你 (wide)
    grid.write('B');

    try std.testing.expectEqual(@as(u21, 'A'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 0x4F60), grid.cellAtConst(0, 1).char); // lead
    try std.testing.expectEqual(@as(u21, 0), grid.cellAtConst(0, 2).char); // trailer sentinel
    try std.testing.expectEqual(@as(u21, 'B'), grid.cellAtConst(0, 3).char);
    try std.testing.expectEqual(@as(u16, 4), grid.cursor_col); // 1 + 2 + 1
}

test "write: combining mark consumes no column" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 2, 10);
    defer grid.deinit(allocator);

    grid.write('e');
    grid.write(0x0301); // combining acute — dropped, no advance
    grid.write('x');

    try std.testing.expectEqual(@as(u21, 'e'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'x'), grid.cellAtConst(0, 1).char);
    try std.testing.expectEqual(@as(u16, 2), grid.cursor_col);
}

test "write: narrow overwriting a wide glyph clears the orphaned trailer" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 2, 10);
    defer grid.deinit(allocator);

    grid.write(0x4F60); // 你 at cols 0-1 (lead + trailer)
    grid.cursor_col = 0;
    grid.write('X'); // overwrite the lead with a narrow char

    try std.testing.expectEqual(@as(u21, 'X'), grid.cellAtConst(0, 0).char);
    // The old trailer at col 1 must be re-blanked to a space, never left char=0.
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAtConst(0, 1).char);
}

test "resize while on alt clamps the parked main-screen margins" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 80);
    defer grid.deinit(allocator);

    // Main screen has DECSLRM margins 10..70, parked while alt is active.
    grid.left_margin = 9;
    grid.right_margin = 70;
    grid.margins_enabled = true;
    try grid.switchToAltScreen(allocator);
    try grid.resize(allocator, 3, 40);

    // Leaving alt must not restore margins that no longer fit the grid.
    grid.switchToMainScreen(allocator);
    try std.testing.expect(grid.right_margin <= grid.cols);
    try std.testing.expect(grid.left_margin < grid.cols);
    try std.testing.expect(!grid.margins_enabled);
}

test "write: wide glyph wraps whole at the right margin, never split" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 3, 4); // 4 columns
    defer grid.deinit(allocator);

    grid.write('a');
    grid.write('b');
    grid.write('c'); // cursor now at col 3 — only 1 column left
    grid.write(0x4F60); // wide glyph cannot fit in 1 col -> wraps to row 1

    try std.testing.expectEqual(@as(u21, 0x4F60), grid.cellAtConst(1, 0).char);
    try std.testing.expectEqual(@as(u21, 0), grid.cellAtConst(1, 1).char); // trailer
    try std.testing.expectEqual(@as(u16, 1), grid.cursor_row);
    try std.testing.expectEqual(@as(u16, 2), grid.cursor_col);
}

test "markRowDirty preserves the external all-dirty sentinel" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 10, 20);
    defer grid.deinit(allocator);

    // Simulate a rendered frame, then an external full-repaint request
    // (mouse selection / MCP): clearDirty sets the inverted sentinel, and the
    // caller flips dirty = true WITHOUT calling markRowDirty.
    grid.clearDirty();
    try std.testing.expect(grid.dirty_row_min > grid.dirty_row_max); // inverted sentinel
    grid.dirty = true;

    // A single-row mark (e.g. PTY output landing in the same frame) must NOT
    // collapse the all-dirty request down to that one row.
    grid.markRowDirty(4);
    try std.testing.expect(grid.dirty);
    try std.testing.expect(grid.dirty_row_min > grid.dirty_row_max); // still all-dirty

    // But from a clean state, markRowDirty tracks the single row as before.
    grid.clearDirty();
    grid.markRowDirty(4);
    try std.testing.expectEqual(@as(u16, 4), grid.dirty_row_min);
    try std.testing.expectEqual(@as(u16, 4), grid.dirty_row_max);
    grid.markRowDirty(7);
    try std.testing.expectEqual(@as(u16, 4), grid.dirty_row_min);
    try std.testing.expectEqual(@as(u16, 7), grid.dirty_row_max);
}

// ── Review fixes (2026-11-22) ────────────────────────────────────

fn writeRow(grid: *Grid, row: u16, text: []const u8) void {
    grid.cursor_row = row;
    grid.cursor_col = 0;
    for (text) |ch| grid.write(ch);
}

test "shrinking rows keeps the cursor line and pushes the top to scrollback" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 10, 12);
    defer grid.deinit(allocator);
    var sb = Scrollback.init(allocator, .{ .keyframe_interval = 1000 });
    defer sb.deinit();
    grid.scrollback = &sb;

    var buf: [4]u8 = undefined;
    var r: u16 = 0;
    while (r < 9) : (r += 1) writeRow(&grid, r, std.fmt.bufPrint(&buf, "L{d}", .{r}) catch unreachable);
    writeRow(&grid, 9, "$ prompt");
    grid.saved_cursor_row = 7;

    try grid.resize(allocator, 5, 12);
    // Rows L5..L8 and the prompt remain; the cursor stays on the prompt.
    try std.testing.expectEqual(@as(u21, 'L'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, '5'), grid.cellAtConst(0, 1).char);
    try std.testing.expectEqual(@as(u21, '$'), grid.cellAtConst(4, 0).char);
    try std.testing.expectEqual(@as(u16, 4), grid.cursor_row);
    try std.testing.expectEqual(@as(u16, 2), grid.saved_cursor_row);
    // L0..L4 went to scrollback, newest last.
    try std.testing.expectEqual(@as(usize, 5), sb.lineCount());
    try std.testing.expectEqualStrings("L4", sb.getLineByOffset(0).?);
    try std.testing.expectEqualStrings("L0", sb.getLineByOffset(4).?);
}

test "resize during the alt screen keeps the main screen" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 6, 20);
    defer grid.deinit(allocator);

    writeRow(&grid, 0, "SHELL");
    writeRow(&grid, 1, "$ ");
    try grid.switchToAltScreen(allocator);
    writeRow(&grid, 0, "vim");
    try grid.resize(allocator, 5, 22);
    grid.switchToMainScreen();
    try std.testing.expectEqual(@as(u21, 'S'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, '$'), grid.cellAtConst(1, 0).char);
    try std.testing.expectEqual(@as(u16, 1), grid.cursor_row);

    // Shrinking below the main cursor shifts the main screen, not the alt one.
    try grid.switchToAltScreen(allocator);
    writeRow(&grid, 0, "top");
    try grid.resize(allocator, 1, 22);
    try std.testing.expectEqual(@as(u21, 't'), grid.cellAtConst(0, 0).char);
    grid.switchToMainScreen();
    try std.testing.expectEqual(@as(u21, '$'), grid.cellAtConst(0, 0).char);
    try std.testing.expectEqual(@as(u16, 0), grid.cursor_row);
}

test "lines leaving a scroll region below the top row stay out of scrollback" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 6, 10);
    defer grid.deinit(allocator);
    var sb = Scrollback.init(allocator, .{ .keyframe_interval = 1000 });
    defer sb.deinit();
    grid.scrollback = &sb;

    grid.scroll_top = 2;
    grid.scroll_bottom = 4;
    grid.scrollUp();
    try std.testing.expectEqual(@as(usize, 0), sb.lineCount());
    grid.scroll_top = 0;
    grid.scrollUp();
    try std.testing.expectEqual(@as(usize, 1), sb.lineCount());
}
