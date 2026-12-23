//! Keycap painter for the keystroke overlay: turns combo labels such as
//! "Super+Shift+Enter" into a row of rounded keys.
//!
//! Pure pixels: no wlroots, no I/O, no timers. The caller asks `measure` for a
//! size, hands `paint` a buffer of exactly that size, and shows it.
//!
//! Glyphs are rasterized once each, on first use, at the size they are drawn
//! at, so the text is as sharp as the terminal's instead of an upscaled copy
//! of its atlas. Output is premultiplied ARGB, which is what a wlroots scene
//! buffer expects.

const std = @import("std");
const stbtt = @import("stb.zig");
const ColorScheme = @import("../config/Config.zig").ColorScheme;
const Keycaps = @This();

/// One combo to draw, oldest first in the slices below.
pub const Combo = struct {
    /// Klava label: "Ctrl+Shift+T".
    label: []const u8,
    /// Times it was pressed in a row; 2 and up shows "×N".
    count: u32 = 1,
};

pub const Size = struct { w: u32 = 0, h: u32 = 0 };

/// Super, Ctrl, Alt, Shift and the key itself.
const max_caps = 5;
/// Distinct glyphs kept before the cache starts over. A session of combos uses
/// a few dozen.
const max_glyphs = 160;
const missing: u21 = '?';

const Glyph = struct {
    cp: u21,
    advance: u16,
    /// Inked part of the slot; the rest is empty.
    x: u16,
    y: u16,
    w: u16,
    h: u16,
};

allocator: std.mem.Allocator,
main: stbtt.stbtt_fontinfo,
main_scale: f32,
fallback: ?stbtt.stbtt_fontinfo,
fallback_scale: f32,
/// Glyph bitmap cell, all slots the same size.
slot_w: u32,
slot_h: u32,
baseline: i32,
pixels: []u8,
glyphs: [max_glyphs]Glyph = undefined,
glyph_count: usize = 0,

// Spacing, derived from the text height.
cap_h: u32,
cap_pad: u32,
cap_gap: u32,
panel_pad: u32,
panel_gap: u32,

/// `font_data` and `fallback_data` must outlive the painter. `text_px` is the
/// text height, ascender to descender.
pub fn init(allocator: std.mem.Allocator, font_data: []const u8, fallback_data: ?[]const u8, text_px: u32) !Keycaps {
    const px = @max(8, text_px);
    var main: stbtt.stbtt_fontinfo = .{};
    if (stbtt.stbtt_InitFont(&main, font_data.ptr, 0) == 0) return error.FontInitFailed;
    const main_scale = stbtt.stbtt_ScaleForPixelHeight(&main, @floatFromInt(px));

    var fallback: ?stbtt.stbtt_fontinfo = null;
    var fallback_scale: f32 = 0;
    if (fallback_data) |data| {
        var fb: stbtt.stbtt_fontinfo = .{};
        if (stbtt.stbtt_InitFont(&fb, data.ptr, 0) != 0) {
            fallback_scale = stbtt.stbtt_ScaleForPixelHeight(&fb, @floatFromInt(px));
            fallback = fb;
        }
    }

    var ascent: c_int = 0;
    var descent: c_int = 0;
    var line_gap: c_int = 0;
    stbtt.stbtt_GetFontVMetrics(&main, &ascent, &descent, &line_gap);
    // Two text heights is wider than any single glyph a key label uses.
    const slot_w = px * 2;
    const slot_h = px + 2;
    const pixels = try allocator.alloc(u8, @as(usize, slot_w) * slot_h * max_glyphs);

    return .{
        .allocator = allocator,
        .main = main,
        .main_scale = main_scale,
        .fallback = fallback,
        .fallback_scale = fallback_scale,
        .slot_w = slot_w,
        .slot_h = slot_h,
        .baseline = @intFromFloat(@round(@as(f32, @floatFromInt(ascent)) * main_scale)),
        .pixels = pixels,
        .cap_h = px + 2 * @max(2, px / 5),
        .cap_pad = @max(3, px * 2 / 5),
        .cap_gap = @max(2, px / 6),
        .panel_pad = @max(3, px / 4),
        .panel_gap = @max(4, px / 3),
    };
}

pub fn deinit(self: *Keycaps) void {
    self.allocator.free(self.pixels);
    self.* = undefined;
}

// ── Layout ──────────────────────────────────────────────────────

/// How many of the newest combos fit in `max_w`, and the size they need. The
/// newest is always kept, cropped when it alone is too wide.
pub fn measure(self: *Keycaps, combos: []const Combo, max_w: u32) struct { keep: usize, size: Size } {
    var w: u32 = 0;
    var keep: usize = 0;
    while (keep < combos.len) : (keep += 1) {
        const need = self.comboWidth(combos[combos.len - 1 - keep]) + if (keep > 0) self.panel_gap else 0;
        if (keep > 0 and w + need > max_w) break;
        w += need;
    }
    if (keep == 0) return .{ .keep = 0, .size = .{} };
    return .{ .keep = keep, .size = .{ .w = @min(w, @max(1, max_w)), .h = self.cap_h + self.panel_pad * 2 } };
}

fn comboWidth(self: *Keycaps, combo: Combo) u32 {
    var caps: [max_caps][]const u8 = undefined;
    const n = splitCombo(combo.label, &caps);
    var w: u32 = self.panel_pad * 2;
    for (caps[0..n], 0..) |cap, i| w += self.capWidth(cap) + if (i > 0) self.cap_gap else 0;
    if (combo.count > 1) w += self.countWidth(combo.count);
    return w;
}

fn capWidth(self: *Keycaps, cap: []const u8) u32 {
    // Never narrower than tall, so single letters are square keys.
    return @max(self.cap_h, self.textWidth(cap) + self.cap_pad * 2);
}

/// Room for "×N". Sized for two digits from the start, so the overlay does not
/// shift when a repeat goes from 9 to 10.
fn countWidth(self: *Keycaps, count: u32) u32 {
    var buf: [16]u8 = undefined;
    return self.cap_pad + @max(self.textWidth("×00"), self.textWidth(countText(count, &buf)));
}

fn countText(count: u32, buf: *[16]u8) []const u8 {
    return std.fmt.bufPrint(buf, "×{d}", .{count}) catch unreachable;
}

/// Split "Ctrl+Shift+T" into its keys. Only the known modifier prefixes are
/// split off, so a key whose own label holds a '+' ("Ctrl++", "KP+") survives.
fn splitCombo(label: []const u8, out: *[max_caps][]const u8) usize {
    var rest = label;
    var n: usize = 0;
    for ([_][]const u8{ "Super+", "Ctrl+", "Alt+", "Shift+" }) |mod| {
        if (rest.len > mod.len and std.mem.startsWith(u8, rest, mod)) {
            out[n] = mod[0 .. mod.len - 1];
            n += 1;
            rest = rest[mod.len..];
        }
    }
    if (rest.len > 0) {
        out[n] = rest;
        n += 1;
    }
    return n;
}

// ── Painting ────────────────────────────────────────────────────

/// Draw `combos` into `fb`, a `size.w` × `size.h` buffer. Pass the slice and
/// size `measure` settled on.
pub fn paint(self: *Keycaps, fb: []u32, size: Size, combos: []const Combo, scheme: *const ColorScheme) void {
    @memset(fb, 0);
    const canvas: Canvas = .{ .px = fb, .w = size.w, .h = size.h };
    const panel_r = self.cap_h / 4 + self.panel_pad;
    const cap_r = self.cap_h / 4;

    // Slightly see-through, so the overlay sits on the picture behind it.
    const panel = lerp(0, opaqueColor(scheme.bg), 0xe6);

    var x: u32 = 0;
    for (combos, 0..) |combo, i| {
        const newest = i + 1 == combos.len;
        const panel_w = self.comboWidth(combo);
        canvas.roundRect(x, 0, panel_w, size.h, panel_r, panel);

        var caps: [max_caps][]const u8 = undefined;
        const n = splitCombo(combo.label, &caps);
        var cx = x + self.panel_pad;
        for (caps[0..n], 0..) |cap, c| {
            const is_key = c + 1 == n;
            const w = self.capWidth(cap);
            // The pressed key of the latest combo carries the accent.
            const lit = is_key and newest;
            const face = if (lit) opaqueColor(scheme.cursor) else mix(scheme.bg, scheme.fg, 28);
            const edge = if (lit) mix(scheme.cursor, scheme.bg, 90) else mix(scheme.bg, scheme.fg, 70);
            const text = if (lit) scheme.bg else if (newest or is_key) scheme.fg else mix(scheme.bg, scheme.fg, 170);
            // Edge first, then the face on top of it: a border, thicker below.
            const line = @max(1, self.cap_h / 24);
            canvas.roundRect(cx, self.panel_pad, w, self.cap_h, cap_r, edge);
            canvas.roundRect(cx + line, self.panel_pad + line, w - line * 2, self.cap_h - line * 3, cap_r -| line, face);
            const tw = self.textWidth(cap);
            self.drawText(canvas, cap, cx + (w -| tw) / 2, self.textTop(line), text);
            cx += w + self.cap_gap;
        }
        if (combo.count > 1) {
            var buf: [16]u8 = undefined;
            const color = if (newest) scheme.cursor else scheme.fg;
            self.drawText(canvas, countText(combo.count, &buf), cx - self.cap_gap + self.cap_pad, self.textTop(0), color);
        }
        x += panel_w + self.panel_gap;
    }
}

/// Top of the text box that centres it on a key face `line` px off the bottom.
fn textTop(self: *const Keycaps, line: u32) u32 {
    return self.panel_pad + (self.cap_h - line -| (self.slot_h - 2)) / 2;
}

const Canvas = struct {
    px: []u32,
    w: u32,
    h: u32,

    /// Fill a rounded rectangle with a premultiplied colour. It replaces what
    /// is there; only the anti-aliased corner pixels mix with it.
    fn roundRect(self: Canvas, x0: u32, y0: u32, w: u32, h: u32, radius: u32, fill: u32) void {
        const right = @min(x0 + w, self.w);
        if (x0 >= right) return;
        const r = @min(radius, @min(w, h) / 2);
        for (0..@min(h, self.h -| y0)) |yy| {
            const y: u32 = @intCast(yy);
            const row = self.px[@as(usize, y0 + y) * self.w ..][0..self.w];
            const from_edge = @min(y, h - 1 - y);
            if (from_edge >= r) {
                @memset(row[x0..right], fill);
                continue;
            }
            const inner_end = @min(x0 + w - r, right);
            if (x0 + r < inner_end) @memset(row[x0 + r .. inner_end], fill);
            for (0..r) |xx| {
                const x: u32 = @intCast(xx);
                const cover = cornerCover(x, from_edge, r);
                for ([_]u32{ x0 + x, x0 + w - 1 - x }) |px| {
                    if (px < right) row[px] = lerp(row[px], fill, cover);
                }
            }
        }
    }
};

/// Coverage 0..255 of a pixel inside the top-left corner square of radius `r`.
fn cornerCover(x: u32, y: u32, r: u32) u32 {
    const rf: f32 = @floatFromInt(r);
    const dx = rf - (@as(f32, @floatFromInt(x)) + 0.5);
    const dy = rf - (@as(f32, @floatFromInt(y)) + 0.5);
    const edge = rf - @sqrt(dx * dx + dy * dy) + 0.5;
    return @intFromFloat(std.math.clamp(edge, 0, 1) * 255);
}

/// `a` moved `amount`/255 of the way to `b`, all four channels.
fn lerp(a: u32, b: u32, amount: u32) u32 {
    if (amount == 0) return a;
    if (amount >= 255) return b;
    // Two channels at a time, 16 bits apart, so neither overflows the other.
    const low = lerpPair(a & 0x00ff_00ff, b & 0x00ff_00ff, amount);
    const high = lerpPair((a >> 8) & 0x00ff_00ff, (b >> 8) & 0x00ff_00ff, amount);
    return low | (high << 8);
}

fn lerpPair(a: u32, b: u32, amount: u32) u32 {
    const sum = b * amount + a * (255 - amount) + 0x0080_0080;
    // Rounded division by 255 in each half.
    return ((sum + ((sum >> 8) & 0x00ff_00ff)) >> 8) & 0x00ff_00ff;
}

fn opaqueColor(color: u32) u32 {
    return color | 0xff00_0000;
}

fn mix(a: u32, b: u32, amount: u32) u32 {
    return lerp(opaqueColor(a), opaqueColor(b), amount);
}

// ── Text ────────────────────────────────────────────────────────

/// Codepoints as they are printed on a key: a lone letter is upper case.
const Text = struct {
    bytes: []const u8,
    i: usize = 0,
    lone: bool,

    fn init(bytes: []const u8) Text {
        return .{ .bytes = bytes, .lone = bytes.len == 1 };
    }

    fn next(self: *Text) ?u21 {
        if (self.i >= self.bytes.len) return null;
        const first = self.bytes[self.i];
        const len = std.unicode.utf8ByteSequenceLength(first) catch 1;
        // A label klava cut short can end inside a sequence.
        const end = @min(self.i + len, self.bytes.len);
        defer self.i = end;
        if (self.lone) return std.ascii.toUpper(first);
        if (end - self.i != len) return missing;
        return std.unicode.utf8Decode(self.bytes[self.i..end]) catch missing;
    }
};

fn textWidth(self: *Keycaps, bytes: []const u8) u32 {
    var w: u32 = 0;
    var it = Text.init(bytes);
    while (it.next()) |cp| w += self.glyphs[self.glyph(cp)].advance;
    return w;
}

fn drawText(self: *Keycaps, canvas: Canvas, bytes: []const u8, x0: u32, y0: u32, color: u32) void {
    const ink = opaqueColor(color);
    var x = x0;
    var it = Text.init(bytes);
    while (it.next()) |cp| {
        const slot = self.glyph(cp);
        const g = self.glyphs[slot];
        const bitmap = self.slotPixels(slot);
        const left = x + g.x;
        // The rest of a label too wide for the canvas is cropped.
        if (left >= canvas.w) return;
        const cols = @min(g.w, canvas.w - left);
        for (0..@min(g.h, canvas.h -| (y0 + g.y))) |y| {
            const cover = bitmap[(g.y + y) * self.slot_w + g.x ..][0..cols];
            const row = canvas.px[(y0 + g.y + y) * canvas.w + left ..][0..cols];
            for (row, cover) |*px, c| px.* = lerp(px.*, ink, c);
        }
        x += g.advance;
    }
}

fn slotPixels(self: *const Keycaps, slot: usize) []u8 {
    const len = @as(usize, self.slot_w) * self.slot_h;
    return self.pixels[slot * len ..][0..len];
}

/// Slot of `cp`, rasterizing it the first time it is seen.
fn glyph(self: *Keycaps, cp: u21) usize {
    for (self.glyphs[0..self.glyph_count], 0..) |g, i| {
        if (g.cp == cp) return i;
    }
    if (self.glyph_count == max_glyphs) self.glyph_count = 0;
    const slot = self.glyph_count;
    self.glyph_count += 1;

    var font = &self.main;
    var scale = self.main_scale;
    var draw_cp: c_int = cp;
    if (stbtt.stbtt_FindGlyphIndex(font, draw_cp) == 0) {
        if (self.fallback != null and stbtt.stbtt_FindGlyphIndex(&self.fallback.?, draw_cp) != 0) {
            font = &self.fallback.?;
            scale = self.fallback_scale;
        } else draw_cp = missing;
    }

    var advance: c_int = 0;
    var lsb: c_int = 0;
    stbtt.stbtt_GetCodepointHMetrics(font, draw_cp, &advance, &lsb);
    const bitmap = self.slotPixels(slot);
    @memset(bitmap, 0);
    var x0: c_int = 0;
    var y0: c_int = 0;
    var x1: c_int = 0;
    var y1: c_int = 0;
    stbtt.stbtt_GetCodepointBitmapBox(font, draw_cp, scale, scale, &x0, &y0, &x1, &y1);
    const left: u32 = @intCast(std.math.clamp(x0, 0, @as(c_int, @intCast(self.slot_w))));
    const top: u32 = @intCast(std.math.clamp(self.baseline + y0, 0, @as(c_int, @intCast(self.slot_h))));
    const w = @min(@max(0, x1 - x0), @as(c_int, @intCast(self.slot_w - left)));
    const h = @min(@max(0, y1 - y0), @as(c_int, @intCast(self.slot_h - top)));
    if (w > 0 and h > 0) {
        stbtt.stbtt_MakeCodepointBitmap(font, bitmap[@as(usize, top) * self.slot_w + left ..].ptr, w, h, @intCast(self.slot_w), scale, scale, draw_cp);
    }
    self.glyphs[slot] = .{
        .cp = cp,
        .advance = @intFromFloat(@max(0, @round(@as(f32, @floatFromInt(advance)) * scale))),
        .x = @intCast(left),
        .y = @intCast(top),
        .w = @intCast(w),
        .h = @intCast(h),
    };
    return slot;
}

// ── Tests ───────────────────────────────────────────────────────

const t = std.testing;

fn expectSplit(label: []const u8, want: []const []const u8) !void {
    var caps: [max_caps][]const u8 = undefined;
    const n = splitCombo(label, &caps);
    try t.expectEqual(want.len, n);
    for (want, caps[0..n]) |w, got| try t.expectEqualStrings(w, got);
}

test "splitCombo separates modifiers from the key" {
    try expectSplit("Super+Ctrl+Alt+Shift+Enter", &.{ "Super", "Ctrl", "Alt", "Shift", "Enter" });
    try expectSplit("a", &.{"a"});
    try expectSplit("", &.{});
}

test "splitCombo keeps keys that contain a plus" {
    try expectSplit("Ctrl++", &.{ "Ctrl", "+" });
    try expectSplit("Ctrl+KP+", &.{ "Ctrl", "KP+" });
    try expectSplit("+", &.{"+"});
}

test "lerp matches rounded per-channel division" {
    try t.expectEqual(@as(u32, 0x80808080), lerp(0, 0xffffffff, 0x80));
    const a: u32 = 0x00ff_1780;
    const b: u32 = 0xff03_fe41;
    for (0..256) |amount| {
        const got = lerp(a, b, @intCast(amount));
        inline for (.{ 0, 8, 16, 24 }) |shift| {
            const want = (((b >> shift) & 0xff) * amount + ((a >> shift) & 0xff) * (255 - amount) + 127) / 255;
            try t.expectEqual(want, (got >> shift) & 0xff);
        }
    }
}

test "roundRect stays inside its rectangle and the buffer" {
    var px: [12 * 10]u32 = @splat(0);
    const canvas: Canvas = .{ .px = &px, .w = 12, .h = 10 };
    canvas.roundRect(2, 2, 8, 6, 3, 0xffffffff);
    try t.expectEqual(@as(u32, 0), px[1 * 12 + 5]);
    try t.expectEqual(@as(u32, 0), px[5 * 12 + 1]);
    try t.expectEqual(@as(u32, 0xffffffff), px[5 * 12 + 5]);
    try t.expect(px[2 * 12 + 2] != 0xffffffff);
    // Wider and taller than the buffer: cropped, not out of bounds.
    canvas.roundRect(6, 6, 40, 40, 5, 0xffffffff);
    canvas.roundRect(20, 20, 4, 4, 1, 0xffffffff);
}

test "cornerCover: outside, inside, and in between" {
    try t.expectEqual(@as(u32, 0), cornerCover(0, 0, 10));
    try t.expectEqual(@as(u32, 255), cornerCover(9, 9, 10));
    var partial = false;
    for (0..10) |x| {
        const c = cornerCover(@intCast(x), 0, 10);
        if (c > 0 and c < 255) partial = true;
    }
    try t.expect(partial);
}

test "Text: a lone letter is upper case, words are not, cut UTF-8 is safe" {
    var one = Text.init("v");
    try t.expectEqual(@as(?u21, 'V'), one.next());
    var word = Text.init("up");
    try t.expectEqual(@as(?u21, 'u'), word.next());
    var cut = Text.init("\xd0\xb2\xd0");
    try t.expectEqual(@as(?u21, 'в'), cut.next());
    try t.expectEqual(@as(?u21, missing), cut.next());
    try t.expectEqual(@as(?u21, null), cut.next());
}
