//! Keystroke OSD — shows pressed key combos as a corner overlay, for
//! screencasts and streaming ("what did he just press?").
//!
//! The display logic (combo composition, combos-only privacy filter, repeat
//! collapse, linger/expiry) lives in the vendored `klava` engine; this file
//! is the teruwm consumer: a `wlr_scene_buffer` overlay, fed from the top of
//! `handleKeyEvent`, so it sees every hardware key — including chords the
//! compositor consumes and keys swallowed by leader/launcher modes. The
//! compositor's own xkb state resolves keysyms, so the OSD shows the user's
//! real layout (Dvorak, …) with zero extra processes and zero /dev/input
//! permissions.
//!
//! CPU discipline (.claude/rules and cpu-performance): ONE one-shot
//! wl_event_loop timer, armed only while entries are visible, re-armed to the
//! next expiry deadline; when the display empties, the node is disabled and
//! the timer stays disarmed. Idle cost with the OSD on but no typing: zero
//! wakeups. The timer source is released in Server.releaseTimers (NOT deinit
//! — the loop is already freed there).
//!
//! `render/Keycaps.zig` draws the keys. The buffer is exactly as big as what
//! it shows, so a key press clears and uploads only those pixels.

const std = @import("std");
const teru = @import("teru");
const klava = @import("klava");
const wlr = @import("wlr.zig");
const Server = @import("Server.zig");
const WmConfig = @import("WmConfig.zig");
const Keycaps = teru.render.Keycaps;

const KeysOsd = @This();

engine: klava.Klava = .{},
/// Runtime on/off (keybind `keys_osd:toggle` / MCP). Startup value comes
/// from `wm_config.keys_osd` via applyConfig.
active: bool = false,

/// Keycap painter; null until first shown and after the font changes.
painter: ?Keycaps = null,

// Surface (null until first shown; the buffer is replaced when its size changes).
pixel_buffer: ?*wlr.wlr_buffer = null,
scene_buffer: ?*wlr.wlr_scene_buffer = null,
size: Keycaps.Size = .{},
/// Scene-layout position, cached for the screenshot composite.
pos_x: i32 = 0,
pos_y: i32 = 0,

// ── Config / lifecycle ──────────────────────────────────────────

/// Apply `keys_osd_*` config at init and on hot-reload. Recreates the
/// surface so scale/position changes take effect immediately.
pub fn applyConfig(server: *Server) void {
    const cfg = &server.wm_config;
    const osd = &server.keys_osd;
    osd.engine.setOptions(.{
        .combos_only = cfg.keys_osd_combos_only,
        .linger_ms = cfg.keys_osd_linger_ms,
        .style = .pretty,
    });
    destroySurface(server);
    dropPainter(server);
    if (cfg.keys_osd and !osd.active) {
        osd.active = true;
    }
}

pub fn toggle(server: *Server) void {
    setActive(server, !server.keys_osd.active);
}

pub fn setActive(server: *Server, on: bool) void {
    const osd = &server.keys_osd;
    if (osd.active == on) return;
    osd.active = on;
    if (!on) {
        osd.engine.clear();
        disarmTimer(server);
        hide(osd);
        server.scheduleRender();
    }
    // On: nothing to draw yet — the surface appears on the first combo.
}

/// Tear down the scene node + buffer. Safe to call with none created.
pub fn destroySurface(server: *Server) void {
    const osd = &server.keys_osd;
    if (osd.scene_buffer) |sb| {
        if (wlr.miozu_scene_buffer_node(sb)) |node| wlr.wlr_scene_node_destroy(node);
    }
    if (osd.pixel_buffer) |pb| wlr.wlr_buffer_drop(pb);
    osd.pixel_buffer = null;
    osd.scene_buffer = null;
    osd.size = .{};
}

/// Free the painter; the next paint rebuilds it. Call when the shared font
/// atlas is replaced (the painter reads its font bytes) and at shutdown.
pub fn dropPainter(server: *Server) void {
    const osd = &server.keys_osd;
    if (osd.painter) |*p| p.deinit();
    osd.painter = null;
}

// ── Input feed ──────────────────────────────────────────────────

/// Tap for Keyboard.handleKeyEvent: resolve modifiers from the event's own
/// xkb state and feed the engine. Called only while `active`.
pub fn feedFromXkb(server: *Server, keysym: u32, xkb_st: *wlr.xkb_state, pressed: bool) void {
    const mods = klava.Mods{
        .super = wlr.xkb_state_mod_name_is_active(xkb_st, wlr.XKB_MOD_NAME_LOGO, wlr.XKB_STATE_MODS_EFFECTIVE) > 0,
        .ctrl = wlr.xkb_state_mod_name_is_active(xkb_st, wlr.XKB_MOD_NAME_CTRL, wlr.XKB_STATE_MODS_EFFECTIVE) > 0,
        .alt = wlr.xkb_state_mod_name_is_active(xkb_st, wlr.XKB_MOD_NAME_ALT, wlr.XKB_STATE_MODS_EFFECTIVE) > 0,
        .shift = wlr.xkb_state_mod_name_is_active(xkb_st, wlr.XKB_MOD_NAME_SHIFT, wlr.XKB_STATE_MODS_EFFECTIVE) > 0,
    };
    feed(server, keysym, mods, pressed);
}

/// Feed one key event (also the MCP test-tool entry point — same path as
/// the live tap, minus the xkb decode).
pub fn feed(server: *Server, keysym: u32, mods: klava.Mods, pressed: bool) void {
    const osd = &server.keys_osd;
    if (!osd.active) return;
    const now = nowMs();
    if (osd.engine.feed(.{ .keysym = keysym, .mods = mods, .pressed = pressed, .time_ms = now }) == .ignored) return;
    render(server, now);
    armTimer(server, now);
    server.scheduleRender();
}

// ── Expiry timer (one-shot, re-armed; never ticks while idle) ───

fn nowMs() u64 {
    return @intCast(@divTrunc(teru.compat.monotonicNow(), std.time.ns_per_ms));
}

fn armTimer(server: *Server, now: u64) void {
    const deadline = server.keys_osd.engine.nextDeadlineMs(now) orelse {
        disarmTimer(server);
        return;
    };
    if (server.keys_osd_timer_src == null) {
        const loop = server.event_loop orelse return;
        server.keys_osd_timer_src = wlr.wl_event_loop_add_timer(loop, onTimer, @ptrCast(server));
    }
    if (server.keys_osd_timer_src) |src| {
        // +1 so the deadline has strictly passed when the callback prunes.
        const delay_ms: c_int = @intCast(@min(deadline - now + 1, std.math.maxInt(c_int)));
        _ = wlr.wl_event_source_timer_update(src, delay_ms);
    }
}

fn disarmTimer(server: *Server) void {
    if (server.keys_osd_timer_src) |src| {
        _ = wlr.wl_event_source_timer_update(src, 0);
    }
}

fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
    const server: *Server = @ptrCast(@alignCast(data orelse return 0));
    const osd = &server.keys_osd;
    const now = nowMs();
    _ = osd.engine.pruneExpired(now);
    if (osd.engine.count() == 0) {
        hide(osd);
    } else {
        render(server, now);
        armTimer(server, now);
    }
    server.scheduleRender();
    return 0;
}

fn hide(osd: *KeysOsd) void {
    if (osd.scene_buffer) |sb| {
        if (wlr.miozu_scene_buffer_node(sb)) |node| wlr.wlr_scene_node_set_enabled(node, false);
    }
}

// ── Surface + render ────────────────────────────────────────────

/// True while the overlay is on screen (used by the screenshot composite).
pub fn isShown(osd: *const KeysOsd) bool {
    return osd.active and osd.scene_buffer != null and osd.engine.count() > 0;
}

/// The overlay's premultiplied ARGB pixels, `size.w` × `size.h`.
pub fn pixels(osd: *const KeysOsd) ?[]u32 {
    const data = wlr.miozu_pixel_buffer_data(osd.pixel_buffer orelse return null) orelse return null;
    return data[0 .. @as(usize, osd.size.w) * osd.size.h];
}

fn ensurePainter(server: *Server) ?*Keycaps {
    const osd = &server.keys_osd;
    if (osd.painter == null) {
        const fa = server.font_atlas orelse return null;
        // Text at 3/4 of the scaled cell: drawn at its real size it reads as
        // well as a full cell did, and leaves room for the key around it.
        const text_px = fa.cell_height * std.math.clamp(server.wm_config.keys_osd_scale, 1, 4) * 3 / 4;
        osd.painter = Keycaps.init(server.zig_allocator, fa.font_data, fa.fallback_font_data, text_px) catch return null;
    }
    return &osd.painter.?;
}

/// Make the pixel buffer exactly `size`. A new buffer is only allocated when
/// the size changes; the scene keeps its own reference to the old one.
fn ensureBuffer(server: *Server, size: Keycaps.Size) bool {
    const osd = &server.keys_osd;
    if (osd.scene_buffer != null and osd.size.w == size.w and osd.size.h == size.h) return true;
    const fresh = wlr.miozu_pixel_buffer_create(@intCast(size.w), @intCast(size.h)) orelse return false;
    if (osd.scene_buffer == null) {
        const root = wlr.miozu_scene_tree(server.scene);
        osd.scene_buffer = if (root) |r| wlr.wlr_scene_buffer_create(r, null) else null;
        if (osd.scene_buffer == null) {
            wlr.wlr_buffer_drop(fresh);
            return false;
        }
    }
    if (osd.pixel_buffer) |old| wlr.wlr_buffer_drop(old);
    osd.pixel_buffer = fresh;
    osd.size = size;
    return true;
}

/// Anchor the surface to the configured edge or corner, inset by the bars so the
/// OSD never sits on top of them.
fn positionSurface(server: *Server) void {
    const osd = &server.keys_osd;
    const sb = osd.scene_buffer orelse return;
    const dims = server.activeOutputDims();
    const margin: i32 = server.wm_config.keys_osd_margin;
    var top_inset: i32 = margin;
    var bottom_inset: i32 = margin;
    if (server.bar) |b| {
        if (b.top.enabled) top_inset += @intCast(b.bar_height);
        if (b.bottom.enabled) bottom_inset += @intCast(b.bar_height);
    }
    const w: i32 = @intCast(osd.size.w);
    const h: i32 = @intCast(osd.size.h);
    const out_w: i32 = @intCast(dims.w);
    const out_h: i32 = @intCast(dims.h);
    const pos: WmConfig.KeysOsdPos = server.wm_config.keys_osd_pos;
    osd.pos_x = switch (pos) {
        .bottom_right, .top_right => @max(0, out_w - w - margin),
        .bottom_center, .top_center => @divTrunc(@max(0, out_w - w), 2),
        .bottom_left, .top_left => margin,
    };
    osd.pos_y = switch (pos) {
        .bottom_right, .bottom_center, .bottom_left => @max(0, out_h - h - bottom_inset),
        .top_right, .top_center, .top_left => top_inset,
    };
    if (wlr.miozu_scene_buffer_node(sb)) |node| {
        wlr.wlr_scene_node_set_position(node, osd.pos_x, osd.pos_y);
    }
}

fn render(server: *Server, now: u64) void {
    const osd = &server.keys_osd;
    const painter = ensurePainter(server) orelse return;

    var combos: [8]Keycaps.Combo = undefined;
    var n: usize = 0;
    var it = osd.engine.iterator(now);
    while (it.next()) |entry| {
        if (n == combos.len) break;
        combos[n] = .{ .label = entry.text(), .count = entry.count };
        n += 1;
    }
    if (n == 0) return hide(osd);

    // At most half the screen, so a burst of keys never covers a whole edge.
    const fit = painter.measure(combos[0..n], @max(1, server.activeOutputDims().w / 2));
    if (!ensureBuffer(server, fit.size)) return;
    painter.paint(pixels(osd) orelse return, fit.size, combos[n - fit.keep .. n], &server.color_scheme);

    const sb = osd.scene_buffer orelse return;
    wlr.wlr_scene_buffer_set_buffer_with_damage(sb, osd.pixel_buffer, null);
    positionSurface(server);
    if (wlr.miozu_scene_buffer_node(sb)) |node| {
        wlr.wlr_scene_node_set_enabled(node, true);
        // Re-raise every paint: windows mapped after the OSD's node would
        // otherwise stack above it (scene z = child order).
        wlr.wlr_scene_node_raise_to_top(node);
    }
}

// ── Tests (drawing is tested in render/Keycaps.zig, display in the e2e) ──

test "klava engine is reachable through the vendored module" {
    var eng = klava.Klava.init(.{});
    _ = eng.feed(.{ .keysym = 'x', .mods = .{ .super = true }, .pressed = true, .time_ms = 10 });
    try std.testing.expectEqual(@as(usize, 1), eng.count());
}
