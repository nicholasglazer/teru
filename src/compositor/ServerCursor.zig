//! Pointer handling for teruwm.
//!
//! Cursor path summary:
//!
//!   listener → handleCursorMotion / handleCursorButton / etc.
//!          → processCursorMotion / processCursorButton
//!          → endGrab / tryBeginFloatDrag / tryBeginBorderDrag /
//!            forwardAndFocus (seat notify + focus update)
//!          → fallbackPointerToTiledView (hit-test misses)
//!
//! processCursorMotion + processCursorButton are pub free functions
//! so ServerMouse (the MCP human-like mouse tool) can drive synthetic
//! pointer events through the same dispatch as libinput.
//!
//! Invariants this file upholds:
//!
//!   * ALWAYS latch `last_pointer_surface` on every motion that
//!     reaches a live surface — focusView's leaf-subsurface target
//!     depends on it.
//!   * Every button notify is followed by a frame notify.
//!   * Focus update precedes the button notify (chromium Ozone state
//!     machine bug: configure+enter must arrive before the triggering
//!     press).
//!   * request_set_cursor is rejected from any client that doesn't
//!     own pointer focus, and from any stale (resource-destroyed)
//!     surface — see `miozu_surface_is_live`.

const std = @import("std");
const teru = @import("teru");
const Selection = teru.Selection;
const mouse_report = teru.mouse_report;
const wlr = @import("wlr.zig");
const Server = @import("Server.zig");
const ServerDebounce = @import("ServerDebounce.zig");
const Scratchpad = @import("ServerScratchpad.zig");
const XdgView = @import("XdgView.zig");
const Focus = @import("ServerFocus.zig");
const Chrome = @import("Chrome.zig");
const Layout = @import("ServerLayout.zig");
const ServerClipboard = @import("ServerClipboard.zig");

// ── Signal handlers ──────────────────────────────────────────

pub fn handleCursorMotion(listener: *wlr.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server = wlr.listenerParent(Server, "cursor_motion", listener);
    const event: *wlr.wlr_pointer_motion_event = @ptrCast(@alignCast(data orelse return));
    const dx = wlr.miozu_pointer_motion_dx(event);
    const dy = wlr.miozu_pointer_motion_dy(event);
    const time = wlr.miozu_pointer_motion_time(event);

    // Measured FIRST, before any handling work, so it reflects queue latency
    // rather than anything this handler goes on to do.
    recordPointerLatency(server, time);

    // relative-pointer-v1: deliver raw motion to the focused client (games
    // reading mouselook). No-op when no client has bound a relative pointer.
    if (server.relative_pointer_mgr) |m| {
        wlr.wlr_relative_pointer_manager_v1_send_relative_motion(
            m,
            server.seat,
            @as(u64, time) * 1000,
            dx,
            dy,
            wlr.miozu_pointer_motion_unaccel_dx(event),
            wlr.miozu_pointer_motion_unaccel_dy(event),
        );
    }

    // pointer-constraints-v1 LOCK: freeze the hardware cursor — the client
    // already got relative motion above; don't move it or re-dispatch focus.
    if (server.pointerLocked()) {
        server.notifyActivity();
        return;
    }
    // A lock whose client lost keyboard focus is not enforced, so tell the
    // client: an "activated" lock with a moving cursor makes Xwayland's warp
    // emulation fight the absolute motion (camera spins).
    if (server.active_constraint) |c| {
        if (!server.constraintHasKeyboardFocus(c)) deactivateConstraint(server);
    }

    wlr.wlr_cursor_move(server.cursor, null, dx, dy);
    server.notifyActivity();
    processCursorMotion(server, time);
}

/// Diagnostic: how long did this motion event sit queued before we ran?
///
/// libinput stamps `time_msec` from CLOCK_MONOTONIC and `compat.monotonicNow`
/// reads the same clock, so the delta is meaningful — it is NOT a cross-clock
/// comparison. Healthy is 0-2 ms; a spike means the wl_display event loop was
/// busy elsewhere when the event arrived.
///
/// Deliberately isolates ONE layer. The hardware/evdev side is measured
/// separately (raw /dev/input reads), and rendering can't be implicated because
/// the cursor lives on a DRM hardware plane and never waits on a frame. So a
/// spike here points squarely at teruwm's event-loop scheduling.
fn recordPointerLatency(server: *Server, event_time_ms: u32) void {
    if (!server.wm_config.pointer_latency_debug) return;

    const now_ns: i64 = @intCast(teru.compat.monotonicNow());
    const now_ms: i64 = @divTrunc(now_ns, std.time.ns_per_ms);
    const ev_ms: i64 = @intCast(event_time_ms);
    const lat: i64 = now_ms - ev_ms;

    // time_msec is u32 and wraps every ~49.7 days of uptime; across a wrap the
    // delta is garbage. Drop implausible samples rather than report nonsense.
    if (lat < 0 or lat > 10_000) return;
    const lat_ms: u64 = @intCast(lat);

    server.ptr_lat_n += 1;
    server.ptr_lat_sum_ms += lat_ms;
    if (lat_ms > server.ptr_lat_max_ms) server.ptr_lat_max_ms = lat_ms;

    if (lat_ms >= server.wm_config.pointer_latency_stall_ms) {
        server.ptr_lat_stalls += 1;
        std.log.scoped(.compositor).warn(
            "pointer STALL: event sat {d} ms in the queue before dispatch",
            .{lat_ms},
        );
    }

    // Periodic summary so a clean run is also visible, not just stalls.
    if (server.ptr_lat_next_report_ns == 0) {
        server.ptr_lat_next_report_ns = now_ns + 10 * std.time.ns_per_s;
        return;
    }
    if (now_ns < server.ptr_lat_next_report_ns) return;
    server.ptr_lat_next_report_ns = now_ns + 10 * std.time.ns_per_s;

    const n = server.ptr_lat_n;
    if (n > 0) {
        std.log.scoped(.compositor).info(
            "pointer latency: n={d} mean={d}ms max={d}ms stalls>={d}ms={d}",
            .{ n, server.ptr_lat_sum_ms / n, server.ptr_lat_max_ms, server.wm_config.pointer_latency_stall_ms, server.ptr_lat_stalls },
        );
    }
    server.ptr_lat_n = 0;
    server.ptr_lat_sum_ms = 0;
    server.ptr_lat_max_ms = 0;
    server.ptr_lat_stalls = 0;
}

pub fn handleCursorMotionAbsolute(listener: *wlr.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server = wlr.listenerParent(Server, "cursor_motion_absolute", listener);
    const event: *wlr.wlr_pointer_motion_absolute_event = @ptrCast(@alignCast(data orelse return));
    server.notifyActivity();
    // A locked pointer freezes absolute motion too (touchpad must not move
    // the cursor while a game holds the lock).
    if (server.pointerLocked()) return;
    wlr.wlr_cursor_warp_absolute(server.cursor, null, wlr.miozu_pointer_motion_abs_x(event), wlr.miozu_pointer_motion_abs_y(event));
    processCursorMotion(server, wlr.miozu_pointer_motion_abs_time(event));
}

pub fn handleCursorButton(listener: *wlr.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server = wlr.listenerParent(Server, "cursor_button", listener);
    const event: *wlr.wlr_pointer_button_event = @ptrCast(@alignCast(data orelse return));
    server.notifyActivity();

    const button = wlr.miozu_pointer_button_button(event);
    const state = wlr.miozu_pointer_button_state(event);
    const time = wlr.miozu_pointer_button_time(event);

    // Chatter guard for a worn micro-switch — holds a release briefly so a
    // bouncing contact can't break a hold. No-op unless configured on; the
    // deferred release re-enters processCursorButton from its timer.
    if (ServerDebounce.gate(server, button, state, time)) return;

    processCursorButton(server, button, state, time, null); // null = read live xkb state
}

/// Number of font-zoom steps for a wheel `delta_discrete` value. wlroots 0.18
/// reports discrete axis motion in v120 units (one notch = 120), so a raw
/// `@abs(discrete)` meant 120 steps per notch. One notch = one step; a
/// high-resolution sub-notch still counts as at least one so tiny wheels aren't
/// dead. Pure so it's unit-testable without a pointer event.
fn zoomStepsForDiscrete(discrete: i32) u32 {
    if (discrete == 0) return 0;
    const mag: u32 = @abs(discrete);
    const step: u32 = @intCast(wlr.WLR_POINTER_AXIS_DISCRETE_STEP);
    return @max(1, mag / step);
}

pub fn handleCursorAxis(listener: *wlr.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server = wlr.listenerParent(Server, "cursor_axis", listener);
    const event: *wlr.wlr_pointer_axis_event = @ptrCast(@alignCast(data orelse return));
    server.notifyActivity();

    const orientation = wlr.miozu_pointer_axis_orientation(event);
    const delta = wlr.miozu_pointer_axis_delta(event);

    // Alt+scroll wheel → font zoom. A compositor-chrome action: when a
    // native terminal pane is focused and Alt is held, the wheel resizes
    // the shared font instead of scrolling scrollback, and the event is
    // not forwarded to any client. Scroll up zooms in, down zooms out
    // (independent of touchpad_scroll_invert — matches standalone teru).
    if (orientation == 0 and server.wm_config.alt_scroll_zoom and
        server.focused_terminal != null and delta != 0 and readAltHeld(server))
    {
        const tp = server.focused_terminal.?;
        // Per-pane zoom: only the focused terminal's font changes — the bars
        // and other panes are untouched, and only one pane's atlas is
        // re-rasterized (no whole-compositor re-raster lag).
        const discrete = wlr.miozu_pointer_axis_delta_discrete(event);
        if (discrete != 0) {
            // Mouse wheel: exactly one font step per notch (crisp, expected).
            // delta_discrete is in v120 units (one notch = 120), so the old
            // `@abs(discrete)` loop ran 120 zoom steps per notch — runaway.
            const target: teru.render.FontAtlas.ZoomTarget = if (delta < 0) .in else .out;
            var n = zoomStepsForDiscrete(discrete);
            while (n > 0) : (n -= 1) _ = tp.zoomFont(target);
            server.zoom_accum = 0; // reset the continuous accumulator
            return;
        }
        // Touchpad / continuous: a single pinch-less zoom gesture fires a dense
        // stream of small deltas. Stepping the font on EVERY event made zoom
        // runaway-sensitive and jumpy. Accumulate and step once per
        // `zoom_units_per_step` of travel — proportional + smooth.
        server.zoom_accum += delta;
        const step: f64 = @max(1.0, @as(f64, @floatFromInt(server.wm_config.zoom_units_per_step)));
        while (@abs(server.zoom_accum) >= step) {
            const target: teru.render.FontAtlas.ZoomTarget = if (server.zoom_accum < 0) .in else .out;
            _ = tp.zoomFont(target);
            server.zoom_accum -= if (server.zoom_accum < 0) -step else step;
        }
        return;
    }

    // delta != 0: a touchpad scroll-stop arrives as a 0-delta axis event;
    // without this guard it scrolled the focused terminal by 3 lines. A 0
    // delta falls through to the seat notify below (axis-stop for clients).
    if (orientation == 0 and delta != 0 and server.focused_terminal != null) {
        const tp = server.focused_terminal.?;
        // App-owned wheel: a mouse-tracking program (Claude Code, vim, htop,
        // less +mouse) or alternate-scroll on the alt screen wants the wheel
        // itself, not teruwm's scrollback. Native panes have no wl_surface, so
        // this PTY-write path is the only way the wheel reaches them — mirrors
        // src/input/mouse.zig (windowed teru), which the compositor never
        // ported. This also subsumes the old blanket alt-screen guard: an alt
        // screen keeps no scrollback of its own, so the buffer still holds the
        // MAIN screen's now-stale history and scrolling it dragged that dead
        // history over the live TUI. classifyWheel returns .swallow for that
        // case (alt screen, no tracking, no 1007) instead of returning early
        // for every alt-screen pane — which silently ate the wheel in any app
        // that WAS tracking the mouse.
        if (forwardWheelToApp(server, tp, event, delta)) return;
        const max_offset: u32 = @intCast(tp.pane.scrollback.total_lines);
        if (max_offset > 0) {
            const cell_h: u32 = if (server.font_atlas) |fa| fa.cell_height else 16;
            // TUI convention: physical scroll-down → newer scrollback.
            // Invert via touchpad_scroll_invert for traditional scrolling.
            const sign: i32 = if (server.wm_config.touchpad_scroll_invert) 1 else -1;
            const discrete = wlr.miozu_pointer_axis_delta_discrete(event);

            if (discrete != 0) {
                // ── Notched mouse wheel ──────────────────────────────
                // Fixed lines/notch. With smooth_scroll the discrete jump
                // GLIDES via the frame callback (tickScrollAnim); else it's
                // applied instantly. (A wheel notch is the case that benefits
                // from animation — a touchpad is already continuous.)
                const pixel_delta = teru.Pane.axisScrollPixels(
                    delta,
                    discrete,
                    cell_h,
                    sign,
                    server.wm_config.wheel_scroll_lines,
                    1.0,
                );
                if (pixel_delta == 0) return;
                if (server.wm_config.smooth_scroll) {
                    const max_px: i64 = @as(i64, max_offset) * @as(i64, cell_h);
                    const cur_px: i64 = @as(i64, tp.pane.scroll_offset) * @as(i64, cell_h) + tp.pane.scroll_pixel;
                    const base: i64 = if (tp.scroll_anim_active) tp.scroll_anim_target_px else cur_px;
                    tp.scroll_anim_target_px = std.math.clamp(base + pixel_delta, 0, max_px);
                    tp.scroll_anim_active = true;
                    server.scheduleRender();
                } else if (tp.pane.scrollBy(pixel_delta, cell_h, max_offset)) {
                    tp.pane.grid.markAllDirty();
                    server.scheduleRender();
                }
                return;
            }

            // ── Touchpad / continuous scroll ─────────────────────────
            // Direct, fractional, sub-pixel — NOT animated. The animation +
            // the old ±1px floor turned near-rest sensor noise into a 1-2px
            // back-and-forth jitter on slow scrolls. Fractional accumulation
            // tracks the finger 1:1 and lets noise cancel (see
            // Pane.fractionalScrollStep). A live touchpad gesture already
            // arrives as a dense event stream, so per-vsync coalescing in the
            // frame callback keeps it smooth without a target-chasing animation.
            const px = teru.Pane.fractionalScrollStep(
                &tp.scroll_frac_px,
                delta,
                server.wm_config.touchpad_scroll_factor,
                sign,
            );
            // A continuous gesture supersedes any in-flight wheel glide.
            tp.scroll_anim_active = false;
            if (px != 0 and tp.pane.scrollBy(px, cell_h, max_offset)) {
                tp.pane.grid.markAllDirty();
                server.scheduleRender();
            }
            return;
        }
    }

    // Client forward. Scale CONTINUOUS (touchpad) deltas only: a notched
    // wheel carries a non-zero delta_discrete and clients scale those
    // themselves, so touching it would desync delta from delta_discrete.
    // Native panes get touchpad_scroll_factor in the branch above; before
    // client_scroll_factor existed, clients got libinput's raw delta and so
    // scrolled at a visibly different speed from a terminal.
    const client_discrete = wlr.miozu_pointer_axis_delta_discrete(event);
    const client_delta: f64 = if (client_discrete == 0)
        delta * @as(f64, server.wm_config.client_scroll_factor)
    else
        delta;

    wlr.wlr_seat_pointer_notify_axis(
        server.seat,
        wlr.miozu_pointer_axis_time(event),
        orientation,
        client_delta,
        client_discrete,
        wlr.miozu_pointer_axis_source(event),
        0,
    );
}

pub fn handleCursorFrame(listener: *wlr.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const server = wlr.listenerParent(Server, "cursor_frame", listener);
    wlr.wlr_seat_pointer_notify_frame(server.seat);
}

/// request_set_cursor guard. Only the client that currently owns
/// pointer focus may set the cursor image. Before v0.4.25 we accepted
/// from ANY client — a defocused chromium pushing a stale wlr_surface
/// built a scene-cursor node whose invariant (`active_outputs implies
/// primary_output`) blew up on the next cursor-motion scene update
/// (coredump 429591, Shift+Alt trigger).
pub fn handleRequestSetCursor(listener: *wlr.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server = wlr.listenerParent(Server, "request_set_cursor", listener);
    const event_ptr = data orelse return;

    if (wlr.miozu_set_cursor_event_from_focused(event_ptr, server.seat) == 0) return;

    const surface = wlr.miozu_set_cursor_event_surface(event_ptr);
    const hx = wlr.miozu_set_cursor_event_hotspot_x(event_ptr);
    const hy = wlr.miozu_set_cursor_event_hotspot_y(event_ptr);
    if (surface) |s| {
        // Resource-only guard: a freed resource is the crash class (see
        // miozu_surface_is_live), but an UNMAPPED cursor surface is legal —
        // clients may send set_cursor before the surface's first commit,
        // and wlr_cursor_set_surface handles that. Requiring `mapped` here
        // made hide (null) always land while re-show could be silently
        // dropped — a stuck-invisible pointer.
        if (wlr.miozu_surface_has_resource(s) == 0) return; // stale surface
        wlr.wlr_cursor_set_surface(server.cursor, s, hx, hy);
    } else {
        wlr.wlr_cursor_set_surface(server.cursor, null, 0, 0);
    }
    // The client now owns the on-screen cursor image (possibly hidden it —
    // video players send set_cursor(null) during fullscreen playback).
    // Drop the xcursor dedup cache: wlr_cursor no longer shows whatever
    // `last_xcursor_name` says, so the next setXcursorIfChanged("default")
    // — a cursor-shape-v1 re-show on mouse motion, or motion onto a native
    // pane/bar — must reach wlr_cursor_set_xcursor instead of early-
    // returning as a "no change". Stale cache here = pointer permanently
    // invisible after fullscreen video until some non-"default" shape
    // happens to be requested.
    server.last_xcursor_name = "";
}

/// wp_cursor_shape_v1.request_set_shape — the modern alternative to
/// wl_pointer.set_cursor(surface). Chromium/GTK send the requested shape
/// as an enum (default, text, pointer, grab, resize_*, etc.) and we map
/// that to an xcursor theme name so wlr_cursor can draw it. Without this
/// path hovering over links / text inputs / resize edges in a browser
/// leaves the default arrow — looks broken even when clicks land.
pub fn handleRequestSetShape(listener: *wlr.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server = wlr.listenerParent(Server, "request_set_shape", listener);
    const event_ptr: *wlr.wlr_cursor_shape_manager_v1_request_set_shape_event =
        @ptrCast(@alignCast(data orelse return));

    // Same focused-client gate as request_set_cursor — a stale client
    // pushing a shape after losing focus mustn't override the live one.
    if (wlr.miozu_cursor_shape_event_from_focused(event_ptr, server.seat) == 0) return;

    const shape = wlr.miozu_cursor_shape_event_shape(event_ptr);
    const name_ptr = wlr.miozu_cursor_shape_name(shape) orelse return;
    setXcursorIfChanged(server, name_ptr);
}

// ── Button dispatch ──────────────────────────────────────────

/// Pointer button dispatch. Shared by wlroots and MCP test tools.
/// `super_override = null` reads live xkb state; `true/false` forces
/// the Super-held value (E2E tests + ServerMouse synthetic clicks).
///
/// Split into four phases; the parent just sequences them. Each sub-
/// function returns true if it claimed the event.
pub fn processCursorButton(server: *Server, button: u32, state: u32, time: u32, super_override: ?bool) void {
    // Native area-select owns the pointer while active: press anchors the box,
    // release crops + saves. Don't forward the click to panes/clients.
    if (server.cursor_mode == .area_select) {
        if (state == 1) areaSelectPress(server) else areaSelectRelease(server);
        return;
    }
    if (state == 0) {
        endGrab(server, button, state, time);
        return;
    }

    const cx = wlr.miozu_cursor_x(server.cursor);
    const cy = wlr.miozu_cursor_y(server.cursor);
    const super_held = readSuperHeld(server, super_override);

    if (super_held and tryBeginFloatDrag(server, button, cx, cy)) return;
    if (!super_held and tryBeginBorderDrag(server, cx)) return;

    forwardAndFocus(server, button, state, time, super_held, cx, cy);
}

/// Phase A — button release. Drop any active grab, arrange if we
/// were border-dragging, flush button + frame to the seat.
fn endGrab(server: *Server, button: u32, state: u32, time: u32) void {
    if (server.cursor_mode == .border_drag) {
        server.arrangeworkspace(server.layout_engine.active_workspace);
    }
    if (server.cursor_mode != .normal) {
        // Final authoritative geometry sync on release: applyRect keeps the
        // dual-write contract (registry + scene + X11 configure), so an X11
        // float can never end a move/resize drag with the X server's idea
        // of its position diverged from where it is rendered.
        if (server.cursor_mode == .move or server.cursor_mode == .resize) {
            if (server.grab_node_id) |id| {
                if (server.nodes.findById(id)) |slot| {
                    server.nodes.applyRect(
                        slot,
                        server.nodes.pos_x[slot],
                        server.nodes.pos_y[slot],
                        server.nodes.width[slot],
                        server.nodes.height[slot],
                    );
                    // If this was a scratchpad, the drag just became its
                    // preferred placement. Without this, show() would rebuild
                    // the rect from the config rule on the next toggle and
                    // throw the move away (no-op for non-scratchpads).
                    Scratchpad.rememberRect(server, slot);
                }
            }
        }
        server.cursor_mode = .normal;
        server.grab_node_id = null;
    }
    // Finalize any in-progress terminal drag-select. Selection stays
    // painted (user can copy / refine); mouse_down toggles off.
    if (server.drag_terminal) |tp| {
        if (server.drag_reports_to_app) {
            // The app took the press, so it must see the release — otherwise it
            // is left believing the button is still down.
            forwardMouseReleaseToApp(server, tp, button, wlr.miozu_cursor_x(server.cursor), wlr.miozu_cursor_y(server.cursor));
            return;
        }
        terminalMouseRelease(server, tp);
        // The release closes the terminal's exclusive grab — it belongs to
        // the pane, not to any client. Forwarding it let the window
        // underneath finalize the phantom selection it should never have
        // started (see processCursorMotion / forwardAndFocus). Returning
        // here is safe: drag_terminal is only ever set by a press that
        // landed on a pane, so no client is waiting on this release.
        return;
    }
    _ = wlr.wlr_seat_pointer_notify_button(server.seat, time, button, state);
    // Every button notify must be followed by a frame, or clients
    // that batch (chromium, GTK) never dispatch the click. libinput
    // normally sends it via cursor_frame, but MCP test events and
    // some touchpad timings bypass that — flush explicitly.
    wlr.wlr_seat_pointer_notify_frame(server.seat);
}

/// Read the effective Super-held bit. `override` from MCP test tools
/// skips the xkb state read (synthetic keyboards don't mirror it).
fn readSuperHeld(server: *Server, override: ?bool) bool {
    if (override) |v| return v;
    const keyboard = wlr.miozu_seat_get_keyboard(server.seat) orelse return false;
    const xkb_st = wlr.miozu_keyboard_xkb_state(keyboard) orelse return false;
    return wlr.xkb_state_mod_name_is_active(xkb_st, wlr.XKB_MOD_NAME_LOGO, wlr.XKB_STATE_MODS_EFFECTIVE) > 0;
}

/// Read whether Shift is currently held, from live xkb state.
///
/// Shift is the escape hatch from app mouse capture: while an app has tracking
/// on it owns every click, so without this there is no way to drag-select its
/// output. xterm, kitty and gnome-terminal all use Shift for exactly this.
fn readShiftHeld(server: *Server) bool {
    const keyboard = wlr.miozu_seat_get_keyboard(server.seat) orelse return false;
    const xkb_st = wlr.miozu_keyboard_xkb_state(keyboard) orelse return false;
    return wlr.xkb_state_mod_name_is_active(xkb_st, wlr.XKB_MOD_NAME_SHIFT, wlr.XKB_STATE_MODS_EFFECTIVE) > 0;
}

/// Does this press belong to the pane's program rather than to drag-select?
///
/// Pure so the policy is testable without a seat or a live keyboard — the
/// headless backend has no input devices at all, so `readShiftHeld` can only
/// ever answer false there.
///
/// Shift always wins: while an app holds mouse tracking it owns every click,
/// and without an override there would be no way to select its output at all.
pub fn shouldForwardMouse(tracking: teru.VtParser.MouseMode, shift_held: bool, button: u32) bool {
    if (tracking == .none) return false; // no app asked for the mouse
    if (shift_held) return false; // user is overriding to select
    return reportButtonFor(button) != null; // only buttons xterm can encode
}

/// Map a linux input-event button code to an xterm report button.
fn reportButtonFor(button: u32) ?u8 {
    return switch (button) {
        272 => mouse_report.BTN_LEFT,
        273 => mouse_report.BTN_RIGHT,
        274 => mouse_report.BTN_MIDDLE,
        else => null,
    };
}

/// Hand a button press to the pane's program as a mouse report, the way the
/// wheel already is. Returns true when the app took it — the caller must then
/// NOT start a drag-select.
///
/// Native panes have no wl_surface, so the seat button notify reaches nothing:
/// this PTY write is the only route a click has into a program running in a
/// teruwm pane. Until this existed, no click ever arrived — not in vim, htop,
/// `less +mouse`, claude, nor a nested `teru -n` over SSH, whose click-to-focus
/// was fully implemented and simply never fed.
fn forwardMouseButtonToApp(server: *Server, tp: anytype, button: u32, cx: f64, cy: f64) bool {
    if (!shouldForwardMouse(tp.pane.vt.mouse_tracking, readShiftHeld(server), button)) return false;
    const btn = reportButtonFor(button) orelse return false;

    const rc = paneLocalCell(tp, cx, cy);
    var buf: [32]u8 = undefined;
    if (mouse_report.encodePress(tp.pane.vt.mouse_sgr, btn, rc.col, rc.row, &buf)) |seq| {
        _ = tp.pane.ptyWrite(seq) catch {};
    }

    // Claim the drag so the release comes back here rather than leaking to a
    // client underneath, exactly as the drag-select path does.
    tp.mouse.mouse_down = true;
    server.drag_terminal = tp;
    server.drag_reports_to_app = true;
    return true;
}

/// The matching release. Silent when the press was not forwarded.
fn forwardMouseReleaseToApp(server: *Server, tp: anytype, button: u32, cx: f64, cy: f64) void {
    const btn = reportButtonFor(button) orelse mouse_report.BTN_LEFT;
    const rc = paneLocalCell(tp, cx, cy);
    var buf: [32]u8 = undefined;
    if (mouse_report.encodeRelease(tp.pane.vt.mouse_sgr, btn, rc.col, rc.row, &buf)) |seq| {
        _ = tp.pane.ptyWrite(seq) catch {};
    }
    tp.mouse.mouse_down = false;
    server.drag_terminal = null;
    server.drag_reports_to_app = false;
}

/// Motion while the app holds the button. Only modes 1002/1003 asked for it;
/// plain 1000 reports presses and releases alone, so staying quiet there keeps
/// a vim visual-drag from becoming a flood of reports it never requested.
fn forwardMouseMotionToApp(tp: anytype, cx: f64, cy: f64) void {
    switch (tp.pane.vt.mouse_tracking) {
        .button_event, .any_event => {},
        .none, .normal => return,
    }
    const rc = paneLocalCell(tp, cx, cy);
    var buf: [32]u8 = undefined;
    if (mouse_report.encodeMotion(tp.pane.vt.mouse_sgr, tp.mouse.mouse_down, rc.col, rc.row, &buf)) |seq| {
        _ = tp.pane.ptyWrite(seq) catch {};
    }
}

/// Read whether Alt (Mod1) is currently held, from live xkb state.
/// Used by the Alt+scroll-wheel font-zoom path in `handleCursorAxis`.
fn readAltHeld(server: *Server) bool {
    const keyboard = wlr.miozu_seat_get_keyboard(server.seat) orelse return false;
    const xkb_st = wlr.miozu_keyboard_xkb_state(keyboard) orelse return false;
    return wlr.xkb_state_mod_name_is_active(xkb_st, wlr.XKB_MOD_NAME_ALT, wlr.XKB_STATE_MODS_EFFECTIVE) > 0;
}

pub const FloatRect = struct { x: i32, y: i32, w: u32, h: u32 };

/// Where a tiled node goes when a Super+click floats it. A node with a tile
/// rect floats in place, at the same position and size. A Super+click with
/// no drag then changes nothing on screen, a resize grows or shrinks from the
/// tile's own top-left corner, and a move carries the node from wherever the
/// pointer grabbed it (the grab offsets are taken from this rect), so nothing
/// jumps. Centring the tile on the pointer instead pushed most of a large
/// tile off the output on the press. A node that has no size yet gets the
/// default size, centred on the pointer and kept inside the output: a
/// negative origin would push its border rects into the visible area and
/// hang the float where no layout pass repairs it.
pub fn autoFloatRect(
    tile_x: i32,
    tile_y: i32,
    tile_w: u32,
    tile_h: u32,
    cx: f64,
    cy: f64,
    default_w: u32,
    default_h: u32,
    out_w: u32,
    out_h: u32,
) FloatRect {
    if (tile_w > 0 and tile_h > 0) return .{ .x = tile_x, .y = tile_y, .w = tile_w, .h = tile_h };
    const w: u32 = if (tile_w > 0) tile_w else default_w;
    const h: u32 = if (tile_h > 0) tile_h else default_h;
    return .{ .x = centredInside(cx, w, out_w), .y = centredInside(cy, h, out_h), .w = w, .h = h };
}

/// Start of a span of `len` centred on `c` and kept inside [0, extent]. A
/// span longer than the extent starts at 0.
fn centredInside(c: f64, len: u32, extent: u32) i32 {
    const max_start: i64 = @max(0, @as(i64, extent) - @as(i64, len));
    const start: i64 = @intFromFloat(c - @as(f64, @floatFromInt(len)) / 2.0);
    return @intCast(std.math.clamp(start, 0, max_start));
}

/// Phase B — Super+click initiates move (LEFT) or resize (RIGHT) on
/// the pane under the cursor. A still-tiled pane is floated in place
/// first (autoFloatRect), so the drag starts from where the pane is.
fn tryBeginFloatDrag(server: *Server, button: u32, cx: f64, cy: f64) bool {
    const nid: u64 = server.nodeAtPoint(cx, cy) orelse
        (if (server.focused_terminal) |tp|
            tp.node_id
        else if (server.focused_view) |view|
            view.node_id
        else
            return false);

    const slot = server.nodes.findById(nid) orelse return false;

    if (!server.nodes.floating[slot]) {
        const dims = server.activeOutputDims();
        const r = autoFloatRect(
            server.nodes.pos_x[slot],
            server.nodes.pos_y[slot],
            server.nodes.width[slot],
            server.nodes.height[slot],
            cx,
            cy,
            server.wm_config.float_default_w,
            server.wm_config.float_default_h,
            dims.w,
            dims.h,
        );

        // Out of the tiling list of whichever workspace holds it (not
        // only the active one), border frame destroyed, the rest re-tiled.
        _ = Layout.leaveTiling(server, slot);
        // Moves what draws the node, a terminal's scene buffer included. For
        // a terminal it used to move only the registry, so the pane stayed
        // drawn at its tile while every mouse report was computed from the
        // float position.
        server.nodes.applyRect(slot, r.x, r.y, r.w, r.h);
        if (server.nodes.kind[slot] == .terminal) {
            if (server.terminalPaneById(nid)) |tp| tp.resize(r.w, r.h);
        }
    }

    if (button == 272) { // BTN_LEFT: move
        server.cursor_mode = .move;
        server.grab_node_id = nid;
        server.grab_x = cx - @as(f64, @floatFromInt(server.nodes.pos_x[slot]));
        server.grab_y = cy - @as(f64, @floatFromInt(server.nodes.pos_y[slot]));
        return true;
    } else if (button == 273) { // BTN_RIGHT: resize
        server.cursor_mode = .resize;
        server.grab_node_id = nid;
        server.grab_x = cx;
        server.grab_y = cy;
        server.grab_w = server.nodes.width[slot];
        server.grab_h = server.nodes.height[slot];
        return true;
    }
    return false;
}

/// Phase C — click on the gap between tiled panes starts a master-
/// ratio drag. Returns true on hit.
fn tryBeginBorderDrag(server: *Server, cx: f64) bool {
    const ws = server.layout_engine.getActiveWorkspace();
    if (ws.node_ids.items.len < 2) return false;

    const cursor_x: i32 = @intFromFloat(cx);
    const ins = server.wm_config.border_drag_insensitive_px;
    const zone = server.wm_config.border_drag_zone_px;

    const cur_ws = server.layout_engine.active_workspace;
    for (server.terminal_panes) |maybe_tp| {
        const tp = maybe_tp orelse continue;
        const slot = server.nodes.findById(tp.node_id) orelse continue;
        // Only VISIBLE panes' edges are draggable. Without this, a parked
        // scratchpad (workspace == HIDDEN_WS 255) or a pane on another
        // workspace whose right edge happened to line up under the cursor
        // created an invisible "dead-click strip" that hijacked the click
        // into a master-ratio drag (#45).
        if (server.nodes.workspace[slot] != cur_ws) continue;
        // Floating panes / scratchpads aren't part of the tiled master-stack, so
        // their right edge is not a master-ratio handle. Skip them — otherwise a
        // visible floating window's right border is a dead-click strip that
        // hijacks a click (or the start of a text selection) into a border drag.
        if (server.nodes.floating[slot]) continue;
        const px = server.nodes.pos_x[slot];
        const pw: i32 = @intCast(server.nodes.width[slot]);
        const right_edge = px + pw;
        if (cursor_x >= right_edge - ins and cursor_x <= right_edge + zone) {
            server.cursor_mode = .border_drag;
            server.grab_x = cx;
            return true;
        }
    }
    return false;
}

/// Phase D — forward the button + frame, then update keyboard focus
/// to the clicked node.
///
/// CRITICAL ORDERING: focus update FIRST, then button. Chromium's
/// Ozone state machine expects xdg_toplevel.configure(activated=true)
/// + keyboard.enter to arrive BEFORE the button that triggered the
/// focus change. With the previous button-first order, chromium
/// received configure+enter in the SAME batch as the press, ack'd
/// the configure first, and by the time it could handle the press
/// the release was already in a subsequent batch — click dispatcher
/// dropped the click as spurious.
fn forwardAndFocus(server: *Server, button: u32, state: u32, time: u32, super_held: bool, cx: f64, cy: f64) void {
    _ = super_held;

    // Set when the press lands on a native terminal pane. Such a pane is a
    // bare wlr_scene_buffer with no wl_surface, so the seat's pointer focus
    // is still latched onto whatever client the last motion hit-test
    // entered — the window UNDER the pane. Forwarding the button there gave
    // it a press it should never have seen; for a browser that started a
    // text selection which then tracked our drag motion-for-motion.
    var claimed_by_pane = false;

    if (state == 1) {
        if (server.nodeAtPoint(cx, cy)) |nid| {
            if (server.nodes.findById(nid)) |slot| {
                switch (server.nodes.kind[slot]) {
                    .terminal => {
                        claimed_by_pane = true;
                        focusTerminalByNode(server, nid);
                        // A click over a native terminal goes to the pane's
                        // program when it has mouse tracking on, otherwise it
                        // starts drag-select bookkeeping. Either way it must be
                        // handled here: the pane has no wl_surface, so the seat
                        // button notify below reaches nothing.
                        if (server.terminalPaneById(nid)) |tp| {
                            if (!forwardMouseButtonToApp(server, tp, button, cx, cy)) {
                                if (button == 272) terminalMousePress(server, tp, cx, cy); // BTN_LEFT
                            } else if (tp.selection.active) {
                                // The app consumed the press, but this is the only
                                // press path a mouse-tracking pane ever takes — a
                                // compositor selection left from before the app
                                // grabbed the mouse would otherwise be permanent.
                                // foot/alacritty drop the old highlight on any new
                                // press too.
                                tp.selection.clear();
                                tp.pane.grid.markAllDirty();
                                server.scheduleRender();
                            }
                        }
                    },
                    .wayland_surface => {
                        if (server.nodes.xdg_view[slot]) |opaque_view| {
                            const view: *XdgView = @ptrCast(@alignCast(opaque_view));
                            // Only (re)focus when the click lands on a DIFFERENT
                            // toplevel. Clicking a context menu / popup over the
                            // already-focused window otherwise re-activates the
                            // parent and cancels the popup's grab — the menu
                            // dismisses instead of selecting (keyboard worked
                            // because that path is separate). The seat already
                            // routes this button to the popup surface (latched by
                            // the motion hit-test), so skipping the re-focus lets
                            // the click reach the menu item.
                            if (server.focused_view != view) {
                                server.focusView(view);
                                syncWsActiveIndex(&server.layout_engine.workspaces[server.layout_engine.active_workspace], nid);
                            }
                        } else if (server.nodes.xwayland_surface[slot]) |xw| {
                            // X11 clients (Emacs, Steam, Vivaldi-via-Xwayland …)
                            // don't have an xdg_view. Same guard: re-activating
                            // the parent would steal X focus from an
                            // override-redirect context menu and dismiss it.
                            if (server.focused_xwayland != xw) {
                                server.focusXwaylandSurface(xw);
                                syncWsActiveIndex(&server.layout_engine.workspaces[server.layout_engine.active_workspace], nid);
                            }
                        }
                    },
                    else => {},
                }
            }
        }
    }

    // Deliver the button event AFTER focus has been updated. Seat
    // routes to the (now-activated) surface; chromium sees
    // configure → enter → button as three ordered protocol events
    // rather than one batched frame.
    if (claimed_by_pane) {
        // Compositor chrome owns this click. Drop any stale client pointer
        // focus so the window underneath sees a clean leave rather than a
        // press whose matching release it will never receive.
        wlr.wlr_seat_pointer_clear_focus(server.seat);
        return;
    }

    _ = wlr.wlr_seat_pointer_notify_button(server.seat, time, button, state);
    wlr.wlr_seat_pointer_notify_frame(server.seat);
}

/// Focus a terminal pane by node id: deactivate any prior XDG focus,
/// set focused_terminal, repaint borders, sync active_index.
fn focusTerminalByNode(server: *Server, nid: u64) void {
    const tp = server.terminalPaneById(nid) orelse return;
    if (server.focused_view) |prev_view| {
        _ = wlr.wlr_xdg_toplevel_set_activated(prev_view.toplevel, false);
    }
    if (server.focused_xwayland) |prev_xw| {
        wlr.wlr_xwayland_surface_activate(prev_xw, false);
    }
    const prev_focused = server.focused_terminal;
    server.focused_terminal = tp;
    server.focused_view = null;
    server.focused_xwayland = null;
    Chrome.applyAll(server);
    syncWsActiveIndex(server.layout_engine.getActiveWorkspace(), nid);
    // Only the two panes whose focus flipped need a border repaint —
    // full tp.render() on N panes was ~N×300 µs of pointless SIMD.
    if (prev_focused) |prev| {
        if (prev != tp) prev.repaintFocusOnly();
    }
    tp.repaintFocusOnly();
    if (server.bar) |b| _ = b.render(server);
}

// Route click-focus through the Workspace focus normalize point (A1).
// Was: set active_index only (and only for tiled nodes), leaving active_node
// stale — so clicking in a split-tree layout left getActiveNodeId() pointing
// at the previously-active node, and clicking a floating window synced nothing.
// setFocus sets active_node = nid and syncs active_index when tiled.
fn syncWsActiveIndex(ws: anytype, nid: u64) void {
    ws.setFocus(nid);
}

// ── Motion dispatch ──────────────────────────────────────────

// ── Terminal-pane mouse selection ───────────────────────────────
//
// teruwm-native terminal panes are wlr_scene_buffer nodes with no
// wl_surface, so wlr_seat_pointer_notify_* can't deliver events to
// them. libteru's Selection + MouseState live on each TerminalPane;
// these helpers feed pane-local coords from the cursor position into
// that state, same shape as src/input/mouse.zig does for windowed
// mode — just without the Multiplexer scaffolding.

pub const Cell = struct { row: u16, col: u16 };

/// The grid cell under output-space point (px, py) for a pane DRAWN with its
/// top-left at (origin_x, origin_y). `pad` is the content inset inside the
/// buffer. Points outside the grid clamp to its edge cells. Pure, so the
/// arithmetic is testable without a scene.
pub fn cellAt(px: i32, py: i32, origin_x: i32, origin_y: i32, pad: i32, cw: u32, ch: u32, cols: u16, rows: u16) Cell {
    const lx = px - origin_x - pad;
    const ly = py - origin_y - pad;
    const max_col: i32 = @as(i32, cols) - 1;
    const max_row: i32 = @as(i32, rows) - 1;
    const cwi: i32 = @intCast(@max(1, cw));
    const chi: i32 = @intCast(@max(1, ch));
    const col: u16 = @intCast(@max(0, @min(@divTrunc(@max(0, lx), cwi), max_col)));
    const row: u16 = @intCast(@max(0, @min(@divTrunc(@max(0, ly), chi), max_row)));
    return .{ .row = row, .col = col };
}

/// Output-space cursor coords to the pane's grid (row, col), measured from
/// where the pane is drawn (TerminalPane.drawnOrigin, the scene buffer's own
/// position), not from a copy of it. Every forwarded mouse report, the
/// compositor's drag-select and the MCP wheel go through here.
pub fn paneLocalCell(tp: anytype, cx: f64, cy: f64) Cell {
    const origin = tp.drawnOrigin();
    return cellAt(
        @intFromFloat(cx),
        @intFromFloat(cy),
        origin.x,
        origin.y,
        @intCast(tp.renderer.padding),
        tp.renderer.cell_width,
        tp.renderer.cell_height,
        tp.pane.grid.cols,
        tp.pane.grid.rows,
    );
}

/// Hand the wheel to the focused native pane's program when it owns the wheel
/// rather than teruwm's scrollback:
///   * mouse tracking on (1000/1002/1003) → button-64/65 reports (SGR or X10);
///   * alt screen + alternate-scroll (1007), no tracking → cursor-key presses;
///   * alt screen, neither → swallow (its lines never enter scrollback, so
///     scrolling the main-screen ring would shift invisible history).
/// Returns true when consumed — the caller must then NOT scroll scrollback.
/// `delta` is the axis delta (wlroots convention: < 0 = scroll up); `event`
/// supplies the high-res discrete notch count for a notched wheel.
fn forwardWheelToApp(server: *Server, tp: anytype, event: *wlr.wlr_pointer_axis_event, delta: f64) bool {
    const d = mouse_report.classifyWheel(
        tp.pane.vt.mouse_tracking != .none,
        tp.pane.vt.alt_screen,
        tp.pane.vt.alt_scroll,
        delta,
        wlr.miozu_pointer_axis_delta_discrete(event),
        &tp.pane.wheel_report_accum,
    );
    switch (d.action) {
        .scrollback => return false, // not consumed: caller scrolls scrollback
        .swallow => return true,
        .report => {
            if (d.count > 0) {
                // Report at the cell under the cursor (apps care about position).
                const rc = paneLocalCell(tp, wlr.miozu_cursor_x(server.cursor), wlr.miozu_cursor_y(server.cursor));
                var i: u32 = 0;
                while (i < d.count) : (i += 1) _ = mouse_report.forwardWheel(&tp.pane, d.up, rc.col, rc.row);
            }
            return true;
        },
        .arrows => {
            if (d.count > 0) {
                // Alternate-scroll: SS3 cursor keys in application-cursor mode, else CSI.
                const seq = if (tp.pane.vt.app_cursor_keys)
                    (if (d.up) "\x1bOA" else "\x1bOB")
                else
                    (if (d.up) "\x1b[A" else "\x1b[B");
                const lines = @max(@as(u32, 1), server.wm_config.wheel_scroll_lines);
                var i: u32 = 0;
                while (i < d.count * lines) : (i += 1) _ = tp.pane.ptyWrite(seq) catch {};
            }
            return true;
        },
    }
}

/// Left-click press over a native terminal pane starts a drag-select.
/// Records the anchor cell; the actual Selection.begin happens on the
/// first motion event (matches the behaviour of a click-without-drag
/// which should NOT start a selection).
fn terminalMousePress(server: *Server, tp: anytype, cx: f64, cy: f64) void {
    const rc = paneLocalCell(tp, cx, cy);
    tp.mouse.mouse_start_row = rc.row;
    tp.mouse.mouse_start_col = rc.col;
    tp.mouse.mouse_down = true;
    server.drag_terminal = tp;
    if (tp.selection.active) {
        tp.selection.clear();
        tp.pane.grid.markAllDirty();
        server.scheduleRender();
    }
}

/// Motion during a drag — grow / shrink the selection. Only mark the
/// rows that actually changed dirty; the prior `markAllDirty` made
/// every drag tick cost a full-grid SIMD repaint (measured at 4.46 %
/// teruwm CPU during a sustained drag). The union of prev-end,
/// new-end, and start-row screen rows captures every cell whose
/// selection-bg state flipped between the two motion ticks.
fn terminalMouseMotion(server: *Server, tp: anytype, cx: f64, cy: f64) void {
    if (!tp.mouse.mouse_down) return;
    const rc = paneLocalCell(tp, cx, cy);
    const so: u32 = tp.pane.scroll_offset;
    const sbl: u32 = if (tp.pane.grid.scrollback) |sb| @intCast(sb.lineCount()) else 0;
    if (!tp.selection.active) {
        tp.selection.begin(tp.mouse.mouse_start_row, tp.mouse.mouse_start_col, so, sbl);
        // First motion of this drag: anchor row must repaint too.
        tp.pane.grid.markRowDirty(tp.mouse.mouse_start_row);
    }

    const prev_end_abs = tp.selection.end_row;
    tp.selection.update(rc.row, rc.col, so, sbl);
    const new_end_abs = tp.selection.end_row;
    const start_abs = tp.selection.start_row;
    const grid_rows = tp.pane.grid.rows;

    // Convert abs rows → screen rows; nulls (off-viewport) we skip.
    const prev_screen = Selection.absoluteToScreen(prev_end_abs, so, sbl, grid_rows);
    const new_screen = Selection.absoluteToScreen(new_end_abs, so, sbl, grid_rows);
    const start_screen = Selection.absoluteToScreen(start_abs, so, sbl, grid_rows);

    var rmin: u16 = std.math.maxInt(u16);
    var rmax: u16 = 0;
    if (prev_screen) |r| {
        if (r < rmin) rmin = r;
        if (r > rmax) rmax = r;
    }
    if (new_screen) |r| {
        if (r < rmin) rmin = r;
        if (r > rmax) rmax = r;
    }
    if (start_screen) |r| {
        if (r < rmin) rmin = r;
        if (r > rmax) rmax = r;
    }
    if (rmin <= rmax) {
        var row = rmin;
        while (row <= rmax) : (row += 1) {
            tp.pane.grid.markRowDirty(row);
            if (row == std.math.maxInt(u16)) break;
        }
    }
    server.scheduleRender();
}

/// Release — stop the drag. Selection stays visible; copy-on-release
/// is a follow-up (needs the shared Clipboard + feedback notify path).
fn terminalMouseRelease(server: *Server, tp: anytype) void {
    tp.mouse.mouse_down = false;
    server.drag_terminal = null;
    server.drag_reports_to_app = false; // already false on this path; keep the two in lockstep
    // Copy-on-select: finishing a real drag (not a bare click) auto-copies the
    // selection to the clipboard, no Ctrl+Shift+C needed — matches standalone
    // teru's copy_on_select. copySelection publishes to the seat + mirrors
    // internally + toasts. Guard on a non-empty RANGE so a plain click (which
    // leaves start==end) doesn't clobber the clipboard or pop a toast.
    if (server.wm_config.copy_on_select and tp.selection.active) {
        const sel = &tp.selection;
        const is_range = sel.start_row != sel.end_row or sel.start_col != sel.end_col;
        if (is_range) ServerClipboard.copySelection(server, tp);
    }
}

/// Frame-callback hook: ease every pane with an active scroll animation one
/// step toward its pixel target (set by handleCursorAxis when smooth_scroll is
/// on). Re-schedules a frame until it arrives, so a chunky/low-fps axis-event
/// stream still reads as continuous motion. Stops when it reaches the target or
/// scrollBy clamps at an end (no infinite spin). No-op when nothing is
/// animating — cheap to call every frame.
pub fn tickScrollAnim(server: *Server) void {
    const cell_h: u32 = if (server.font_atlas) |fa| fa.cell_height else 16;
    const ch: i64 = @intCast(@max(@as(u32, 1), cell_h));
    for (server.terminal_panes) |maybe_tp| {
        const tp = maybe_tp orelse continue;
        if (!tp.scroll_anim_active) continue;

        const max_offset: u32 = @intCast(tp.pane.scrollback.total_lines);
        const max_px: i64 = @as(i64, max_offset) * ch;
        tp.scroll_anim_target_px = std.math.clamp(tp.scroll_anim_target_px, 0, max_px);

        const cur: i64 = @as(i64, tp.pane.scroll_offset) * ch + tp.pane.scroll_pixel;
        const diff: i64 = tp.scroll_anim_target_px - cur;
        if (diff >= -1 and diff <= 1) {
            // Snap the last pixel exactly, then stop.
            if (diff != 0) _ = tp.pane.scrollBy(@intCast(diff), cell_h, max_offset);
            tp.scroll_anim_active = false;
            tp.pane.grid.markAllDirty();
            server.scheduleRender();
            continue;
        }
        // Ease ~35% of the remaining gap per frame (min 1px) → ~0.15s glide.
        var step: i64 = @divTrunc(diff * 35, 100);
        if (step == 0) step = if (diff > 0) 1 else -1;
        if (!tp.pane.scrollBy(@intCast(step), cell_h, max_offset)) {
            // Clamped at an end — target unreachable; stop to avoid spinning.
            tp.scroll_anim_active = false;
            continue;
        }
        tp.pane.grid.markAllDirty();
        server.scheduleRender();
    }
}

/// Continue a held drag-select that has run past the pane's top/bottom
/// content edge by auto-scrolling the scrollback. Driven from the frame
/// callback (not just on motion) so it keeps scrolling while the cursor is
/// PARKED past the edge — the missing "drag to the bottom and it won't
/// scroll" behaviour. No-op unless a native-terminal drag is in progress and
/// the cursor is actually outside the viewport. Each scroll re-schedules a
/// frame, so the loop self-sustains until the cursor returns in-bounds, the
/// button releases, or the scrollback hits an end.
pub fn tickDragAutoScroll(server: *Server) void {
    const tp = server.drag_terminal orelse return;
    if (!tp.mouse.mouse_down) return;
    // An app-owned drag (press forwarded as mouse reports) must not scroll the
    // pane or grow a compositor selection — the program runs its own selection
    // off the reports. The motion dispatch already splits on this flag; without
    // this guard a drag that strays past the content top silently begins a
    // compositor selection that no unshifted click can ever clear.
    if (server.drag_reports_to_app) return;

    // Same origin as paneLocalCell: where the pane is drawn.
    const pane_y: i32 = tp.drawnOrigin().y;
    const pad: i32 = @intCast(tp.renderer.padding);
    const cell_h: u32 = tp.renderer.cell_height;
    const rows: i32 = @intCast(tp.pane.grid.rows);
    const content_h: i32 = rows * @as(i32, @intCast(cell_h));

    const cy = wlr.miozu_cursor_y(server.cursor);
    const ly: i32 = @as(i32, @intFromFloat(cy)) - pane_y - pad;

    const dec = teru.Pane.dragEdgeScroll(ly, content_h, cell_h);
    if (dec.dir == 0) return; // inside the viewport — terminalMouseMotion owns it

    const max_offset: u32 = @intCast(tp.pane.scrollback.total_lines);
    if (max_offset == 0) return;

    const pixel_delta: i32 = dec.dir * dec.steps * @as(i32, @intCast(cell_h));
    if (!tp.pane.scrollBy(pixel_delta, cell_h, max_offset)) return; // hit an end; stop

    // The scrollback overlay shifts the whole frame — repaint it all.
    tp.pane.grid.markAllDirty();

    // Extend the selection to the edge row the cursor is pinned against, at the
    // cursor's clamped column, in the freshly-scrolled coordinate space.
    const cx = wlr.miozu_cursor_x(server.cursor);
    const rc = paneLocalCell(tp, cx, cy);
    const edge_row: u16 = if (dec.dir > 0) 0 else @intCast(rows - 1);
    const so: u32 = tp.pane.scroll_offset;
    const sbl: u32 = if (tp.pane.grid.scrollback) |sb| @intCast(sb.lineCount()) else 0;
    if (!tp.selection.active) {
        tp.selection.begin(tp.mouse.mouse_start_row, tp.mouse.mouse_start_col, so, sbl);
    }
    tp.selection.update(edge_row, rc.col, so, sbl);

    // Re-schedule so the auto-scroll keeps going next vsync even if the mouse
    // doesn't move. Stops naturally when dir→0 / scrollBy→false above.
    server.scheduleRender();
}

/// Set the xcursor image only when the shape actually changes. Skips
/// the underlying wlr_cursor_set_xcursor call otherwise — that's what
/// re-damages the output and causes the cursor-neighbourhood flicker
/// on real hardware when hovering over a surface-less scene_buffer
/// (teruwm-native terminal pane).
fn setXcursorIfChanged(server: *Server, name: [*:0]const u8) void {
    const zig_name = std.mem.sliceTo(name, 0);
    if (std.mem.eql(u8, server.last_xcursor_name, zig_name)) return;
    wlr.wlr_cursor_set_xcursor(server.cursor, server.cursor_mgr, name);
    server.last_xcursor_name = zig_name;
}

// ── Native area-select (drag-to-capture) ─────────────────────────
// mod+ctrl+w arms it; the next click-drag draws a translucent box over the
// composited output, and release crops it to a PNG (ServerScreenshot). Esc or
// a zero-size drag cancels. No grim/slurp/layer-shell — teruwm owns its output.
// Figma-style area-select overlay. wlroots scene_rect colours are
// PRE-MULTIPLIED alpha (see Node.argbToFloats), so rgb is already scaled by a —
// the old straight {0.40,0.58,0.96,0.26} rendered washed-out for that reason.
// Fill: indigo #6366F1 @ 22% over the live screen content.
// Border: deeper indigo #4F46E5, opaque, for a crisp frame.
const area_fill_color = [4]f32{ 0.085, 0.088, 0.208, 0.22 }; // #6366F1 * 0.22
const area_border_color = [4]f32{ 0.310, 0.275, 0.898, 1.0 }; // #4F46E5 opaque
const area_border_px: c_int = 2;

/// Arm area-select: crosshair cursor + hint toast. The overlay rect is created
/// lazily on the first button-press so a cancel-before-drag leaves no node.
pub fn beginAreaSelect(server: *Server) void {
    cancelAreaSelect(server); // clear any stale state first
    server.cursor_mode = .area_select;
    server.area_dragging = false;
    setXcursorIfChanged(server, "crosshair");
    server.setNotification("", "Area select: drag to capture, Esc to cancel", "", .normal, 4000);
}

/// Tear down area-select: destroy the overlay, restore cursor + mode. Safe to
/// call when not selecting (no-op-ish). Used by Esc and on release.
pub fn cancelAreaSelect(server: *Server) void {
    if (server.area_rect) |rect| {
        wlr.wlr_scene_node_destroy(wlr.miozu_scene_rect_node(rect));
        server.area_rect = null;
    }
    for (&server.area_border) |*slot| {
        if (slot.*) |edge| {
            wlr.wlr_scene_node_destroy(wlr.miozu_scene_rect_node(edge));
            slot.* = null;
        }
    }
    server.area_dragging = false;
    if (server.cursor_mode == .area_select) {
        server.cursor_mode = .normal;
        setXcursorIfChanged(server, "default");
        server.scheduleRender();
    }
}

fn areaSelectPress(server: *Server) void {
    server.area_anchor_x = wlr.miozu_cursor_x(server.cursor);
    server.area_anchor_y = wlr.miozu_cursor_y(server.cursor);
    server.area_dragging = true;
    ensureAreaRect(server);
    updateAreaRect(server, server.area_anchor_x, server.area_anchor_y);
}

fn areaSelectRelease(server: *Server) void {
    const cx = wlr.miozu_cursor_x(server.cursor);
    const cy = wlr.miozu_cursor_y(server.cursor);
    const ax = server.area_anchor_x;
    const ay = server.area_anchor_y;
    const rx_f = @min(ax, cx);
    const ry_f = @min(ay, cy);
    const rw_f = @abs(ax - cx);
    const rh_f = @abs(ay - cy);
    cancelAreaSelect(server); // tear down overlay + mode + cursor BEFORE capture
    if (rw_f >= 4 and rh_f >= 4) {
        const rx: i32 = @intFromFloat(@max(0, rx_f));
        const ry: i32 = @intFromFloat(@max(0, ry_f));
        const rw: u32 = @intFromFloat(rw_f);
        const rh: u32 = @intFromFloat(rh_f);
        _ = server.takeAreaScreenshot(rx, ry, rw, rh);
    }
}

fn setRect(rect: *wlr.wlr_scene_rect, x: c_int, y: c_int, w: c_int, h: c_int) void {
    wlr.wlr_scene_node_set_position(wlr.miozu_scene_rect_node(rect), x, y);
    wlr.wlr_scene_rect_set_size(rect, w, h);
}

fn ensureAreaRect(server: *Server) void {
    if (server.area_rect != null) return;
    const root = wlr.miozu_scene_tree(server.scene) orelse return;
    var fill = area_fill_color;
    const rect = wlr.wlr_scene_rect_create(root, 1, 1, &fill) orelse return;
    server.area_rect = rect;
    wlr.wlr_scene_node_raise_to_top(wlr.miozu_scene_rect_node(rect));
    // Border edges, raised above the fill so the frame stays crisp on its edge.
    var border = area_border_color;
    for (&server.area_border) |*slot| {
        if (wlr.wlr_scene_rect_create(root, 1, 1, &border)) |edge| {
            slot.* = edge;
            wlr.wlr_scene_node_raise_to_top(wlr.miozu_scene_rect_node(edge));
        }
    }
}

fn updateAreaRect(server: *Server, cx: f64, cy: f64) void {
    const rect = server.area_rect orelse return;
    const ax = server.area_anchor_x;
    const ay = server.area_anchor_y;
    const x: c_int = @intFromFloat(@min(ax, cx));
    const y: c_int = @intFromFloat(@min(ay, cy));
    const w: c_int = @intFromFloat(@max(1, @abs(ax - cx)));
    const h: c_int = @intFromFloat(@max(1, @abs(ay - cy)));
    setRect(rect, x, y, w, h);
    // Border frame (thickness clamped so a tiny box stays valid; sizes >= 1).
    const bt: c_int = @max(1, @min(area_border_px, @min(w, h)));
    if (server.area_border[0]) |e| setRect(e, x, y, w, bt); // top
    if (server.area_border[1]) |e| setRect(e, x, y + h - bt, w, bt); // bottom
    if (server.area_border[2]) |e| setRect(e, x, y, bt, h); // left
    if (server.area_border[3]) |e| setRect(e, x + w - bt, y, bt, h); // right
    server.scheduleRender();
}

pub fn processCursorMotion(server: *Server, time: u32) void {
    const cx = wlr.miozu_cursor_x(server.cursor);
    const cy = wlr.miozu_cursor_y(server.cursor);

    // A client drag-and-drop icon (if any) tracks the cursor. No-op otherwise.
    wlr.miozu_drag_icon_move(cx, cy);

    // Area-select drag: just resize the overlay box; the cursor has already
    // been warped by handleCursorMotion, so skip the normal motion dispatch.
    if (server.cursor_mode == .area_select) {
        if (server.area_dragging) updateAreaRect(server, cx, cy);
        return;
    }

    // Active drag-select on a native terminal: forward coords to the
    // pane's Selection. Runs before every other motion dispatch so a
    // drag that leaves the pane bounds still pins the far end at the
    // cursor (matches what windowed-mode does via auto-scroll edges;
    // teruwm's simpler variant just clamps to grid bounds inside
    // paneLocalCell).
    if (server.drag_terminal) |tp| {
        if (server.drag_reports_to_app) {
            forwardMouseMotionToApp(tp, cx, cy);
        } else {
            terminalMouseMotion(server, tp, cx, cy);
        }
        // A drag-select is an EXCLUSIVE pointer grab — same contract as
        // wl_pointer's implicit grab. Falling through to the client
        // dispatch path below leaked EVERY motion tick to whatever client
        // sat under the pane: the native terminal has no wl_surface, so
        // the scene hit-test misses, and fallbackPointerToTiledView then
        // handed the pointer to the window underneath. With the press
        // already leaked too (see forwardAndFocus), a maximized browser
        // behind a floating terminal ran its own text selection in
        // lockstep — dragging in the terminal highlighted the page behind
        // it. Own the pointer until release.
        return;
    }

    // Tiled border drag — update ratio, defer layout to frame callback.
    if (server.cursor_mode == .border_drag) {
        // Belt-and-suspenders against div-by-zero — activeOutputDims
        // already clamps to 1920 on zero-outputs, but a racing hotplug
        // during drag could theoretically slip through.
        const out_w: f64 = @floatFromInt(@max(@as(u32, 1), server.activeOutputDims().w));
        const delta = cx - server.grab_x;
        const ratio_delta: f32 = @floatCast(delta / out_w);
        const ws = server.layout_engine.getActiveWorkspace();
        ws.master_ratio = teru.Workspace.clampRatio(ws.master_ratio + ratio_delta, ws.master_ratio);
        server.grab_x = cx;
        // Defer layout to frame callback — one arrange per vsync, not per motion.
        server.layout_dirty = true;
        server.scheduleRender();
        return;
    }

    // Floating move.
    if (server.cursor_mode == .move) {
        if (server.grab_node_id) |id| {
            // Defensive: if the grabbed node vanished (pane exit, client
            // crash), drop the grab rather than chase a stale id.
            if (server.nodes.findById(id) == null) {
                server.grab_node_id = null;
                server.cursor_mode = .normal;
                return;
            }
            if (server.nodes.findById(id)) |slot| {
                const new_x: i32 = @intFromFloat(cx - server.grab_x);
                const new_y: i32 = @intFromFloat(cy - server.grab_y);
                // applyPosition moves what draws the node (window tree or
                // terminal buffer) and configures xwayland surfaces — the
                // X server must track the drag or X11 clients resolve
                // pointer coords against a stale origin (offset clicks).
                server.nodes.applyPosition(slot, new_x, new_y);
            }
        }
        return;
    }

    // Floating resize.
    if (server.cursor_mode == .resize) {
        if (server.grab_node_id) |id| {
            if (server.nodes.findById(id) == null) {
                server.grab_node_id = null;
                server.cursor_mode = .normal;
                return;
            }
            if (server.nodes.findById(id)) |slot| {
                const dx = cx - server.grab_x;
                const dy = cy - server.grab_y;
                const min: i64 = @intCast(server.wm_config.resize_min_px);
                const new_w: u32 = @intCast(@max(min, @as(i64, server.grab_w) + @as(i64, @intFromFloat(dx))));
                const new_h: u32 = @intCast(@max(min, @as(i64, server.grab_h) + @as(i64, @intFromFloat(dy))));
                server.nodes.width[slot] = new_w;
                server.nodes.height[slot] = new_h;

                if (server.nodes.kind[slot] == .wayland_surface) {
                    if (server.nodes.xdg_toplevel[slot]) |toplevel| {
                        _ = wlr.wlr_xdg_toplevel_set_size(toplevel, new_w, new_h);
                    } else if (server.nodes.xwayland_surface[slot]) |xw| {
                        // X11 floats never learned about mouse resizes —
                        // configure carries both geometry halves for X11.
                        const ww: u16 = if (new_w > 0xFFFF) 0xFFFF else @intCast(new_w);
                        const hh: u16 = if (new_h > 0xFFFF) 0xFFFF else @intCast(new_h);
                        const xx: i16 = @truncate(server.nodes.pos_x[slot]);
                        const yy: i16 = @truncate(server.nodes.pos_y[slot]);
                        wlr.wlr_xwayland_surface_configure(xw, xx, yy, ww, hh);
                    }
                }
                // Defer terminal pane resize to frame callback (avoids
                // buffer realloc per motion).
                if (server.nodes.kind[slot] == .terminal) {
                    server.resize_pending_id = id;
                    server.resize_pending_w = new_w;
                    server.resize_pending_h = new_h;
                    server.scheduleRender();
                }
            }
        }
        return;
    }

    // Normal path — scene-graph hit test, then forward to surface.
    const scene_tree_root = wlr.miozu_scene_tree(server.scene) orelse return;
    const root_node = wlr.miozu_scene_tree_node(scene_tree_root) orelse return;

    var sx: f64 = 0;
    var sy: f64 = 0;
    const node_under = wlr.wlr_scene_node_at(root_node, cx, cy, &sx, &sy);

    if (node_under) |scene_node| {
        // scene_node_at returns ANY visible node — buffer, rect, tree.
        // wlr_scene_buffer_from_node asserts on non-buffer nodes (the
        // node->type check at wlr_scene.c:38), so pre-filter via
        // miozu_scene_node_is_buffer. RECT nodes show up when the
        // cursor is over our bg_rect; TREE nodes appear during
        // float-toggle transitions.
        if (wlr.miozu_scene_node_is_buffer(scene_node) != 0) {
            // The motion→enter→notify chain asserts inside wlroots if
            // the surface resource has been freed (unmap race). Scene
            // buffers can out-live their surface briefly — guard with
            // miozu_surface_is_live (resource + mapped check).
            if (wlr.wlr_scene_buffer_from_node(scene_node)) |buffer| {
                if (wlr.wlr_scene_surface_try_from_buffer(buffer)) |scene_surface| {
                    if (wlr.miozu_scene_surface_get_surface(scene_surface)) |surface| {
                        // Chromium (Ozone) + some GTK4 apps paint
                        // content tiles as wl_subsurfaces with an
                        // EMPTY wl_surface.input_region. Wayland spec
                        // says an empty input region rejects pointer
                        // events and they must route via the parent.
                        // A bare scene hit-test cheerfully returned
                        // the subsurface, so enter/motion landed on a
                        // surface that never fires button handlers —
                        // and every click was silently dropped. This
                        // was the user-visible "can't click chromium"
                        // bug (2026-04-16 research, stash triaged
                        // 2026-04-17). Fix: require the surface to
                        // accept pointer input at (sx, sy); otherwise
                        // fall through to fallbackPointerToTiledView,
                        // which targets the toplevel root (whose
                        // input-region default is infinite).
                        if (wlr.miozu_surface_is_live(surface) != 0 and
                            wlr.wlr_surface_point_accepts_input(surface, sx, sy))
                        {
                            // ALWAYS latch last_pointer_surface (not
                            // just on change). focusView reads this to
                            // target the leaf surface for keyboard_enter.
                            server.last_pointer_surface = surface;
                            wlr.wlr_seat_pointer_notify_enter(server.seat, surface, sx, sy);
                            wlr.wlr_seat_pointer_notify_motion(server.seat, time, sx, sy);
                            // Chromium + GTK batch events until frame;
                            // libinput auto-flushes via cursor_frame,
                            // but synthetic MCP test_move bypasses
                            // that. Always flushing here is cheap.
                            wlr.wlr_seat_pointer_notify_frame(server.seat);
                            // pointer-constraints-v1: activate any lock/confine
                            // the now-focused surface registered (games/gamescope).
                            updateConstraintForSurface(server, surface);
                            return;
                        }
                    }
                }
            }
        }
        // Scene node isn't a live client surface (bg_rect, tree
        // container, freed surface). Before giving up, check whether
        // the cursor is inside an XDG view's nominal tile rect — that
        // happens routinely while a client is mid-resize, its actual
        // wl_buffer covers only the top-left of the tile, and our
        // hit-test returns bg_rect instead of the client. Forward the
        // pointer to the view's root surface at clamped coords so
        // clicks register where the user expects.
        if (fallbackPointerToTiledView(server, cx, cy, time)) return;
        setXcursorIfChanged(server, "default");
        // Pointer left every client surface — release any active constraint.
        deactivateConstraint(server);
        wlr.wlr_seat_pointer_clear_focus(server.seat);
    } else {
        if (fallbackPointerToTiledView(server, cx, cy, time)) return;
        setXcursorIfChanged(server, "default");
        // Pointer left every client surface — release any active constraint.
        deactivateConstraint(server);
        wlr.wlr_seat_pointer_clear_focus(server.seat);
    }
}

/// On a motion hit-test miss, check whether (cx, cy) is inside any
/// mapped XDG view's tile rect. If so, deliver pointer enter/motion
/// to that view's root surface at clamped coords. Fix for "can't
/// click client area while it's still resizing to fill the tile".
fn fallbackPointerToTiledView(server: *Server, cx: f64, cy: f64, time: u32) bool {
    // Resolve the TOPMOST node at this point. The previous implementation
    // scanned the registry in slot order and took the first node whose rect
    // contained the point — completely z-blind. With a floating terminal
    // over a maximized browser that scan returned the BROWSER, so pointer
    // enter/motion was delivered to a window the user could not see at that
    // pixel: on a plain hover it silently moved pointer focus to the wrong
    // window, and during a terminal drag-select it made the page behind
    // highlight in lockstep with the pane. nodeAtPoint walks true scene
    // z-order (and prefers floats in its rect fallback) and is the same
    // helper click-to-focus uses — so hover and click now agree.
    const nid = server.nodeAtPoint(cx, cy) orelse return false;
    const slot = server.nodes.findById(nid) orelse return false;

    // A native terminal pane — or any non-client node — on top means the
    // pointer belongs to compositor chrome. Returning false lets the caller
    // clear seat pointer focus rather than leak to a client underneath.
    if (server.nodes.kind[slot] != .wayland_surface) return false;
    if (server.nodes.workspace[slot] != server.layout_engine.active_workspace) return false;

    const px = server.nodes.pos_x[slot];
    const py = server.nodes.pos_y[slot];

    // Resolve the root surface. XDG: xdg_toplevel.base.surface.
    // XWayland: wlr_xwayland_surface->surface. Electron apps like
    // figma-linux route everything through a child subsurface that
    // rejects input via empty region; the toplevel root's region
    // defaults to infinite so enter-events there are accepted.
    const surface: *wlr.wlr_surface = blk: {
        if (server.nodes.xdg_view[slot]) |opaque_view| {
            const view: *XdgView = @ptrCast(@alignCast(opaque_view));
            const s = wlr.miozu_xdg_surface_surface(
                wlr.miozu_xdg_toplevel_base(view.toplevel) orelse return false,
            ) orelse return false;
            break :blk s;
        }
        if (server.nodes.xwayland_surface[slot]) |xw| {
            const s = wlr.miozu_xwayland_surface_surface(xw) orelse return false;
            break :blk s;
        }
        return false;
    };
    if (wlr.miozu_surface_is_live(surface) == 0) return false;

    // Surface-local coords. When the client's buffer covers the
    // full tile we can pass (cx-px, cy-py); mid-resize the buffer
    // is smaller than the tile and delivered coords are just a
    // "best effort" — chromium/electron accept the position and
    // fire their own hit-testing internally.
    const sx_local: f64 = @max(0, cx - @as(f64, @floatFromInt(px)));
    const sy_local: f64 = @max(0, cy - @as(f64, @floatFromInt(py)));
    server.last_pointer_surface = surface;
    wlr.wlr_seat_pointer_notify_enter(server.seat, surface, sx_local, sy_local);
    wlr.wlr_seat_pointer_notify_motion(server.seat, time, sx_local, sy_local);
    wlr.wlr_seat_pointer_notify_frame(server.seat);
    updateConstraintForSurface(server, surface);
    return true;
}

// ── pointer-constraints-v1 ─────────────────────────────────────
//
// A client (nested gamescope, a native-Wayland game) locks or confines the
// pointer to one of its surfaces for mouselook. We activate the constraint
// while that surface holds pointer focus and free the per-constraint tracker
// when the constraint is destroyed. The actual cursor freeze lives in
// handleCursorMotion via Server.pointerLocked (which also gates on keyboard
// focus so the freeze can never outlive the focused window).

/// Per-constraint tracker. Heap-allocated on new_constraint, freed on the
/// constraint's destroy. Embeds its destroy listener for @fieldParentPtr
/// recovery — same pattern as XdgView's Popup tracker.
const PointerConstraint = struct {
    server: *Server,
    constraint: *wlr.wlr_pointer_constraint_v1,
    destroy: wlr.wl_listener,
};

/// wlr_pointer_constraints_v1.new_constraint — a client just created a
/// lock/confine. Track it and activate immediately if its surface already
/// has pointer focus (the common case: a game grabs the pointer once focused).
pub fn handleNewPointerConstraint(listener: *wlr.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server = wlr.listenerParent(Server, "new_pointer_constraint", listener);
    const constraint: *wlr.wlr_pointer_constraint_v1 = @ptrCast(@alignCast(data orelse return));

    const pc = server.zig_allocator.create(PointerConstraint) catch return;
    pc.* = .{
        .server = server,
        .constraint = constraint,
        .destroy = makeListener(handlePointerConstraintDestroy),
    };
    wlr.wl_signal_add(wlr.miozu_pointer_constraint_destroy_signal(constraint), &pc.destroy);

    const focused = wlr.miozu_seat_pointer_focused_surface(server.seat);
    const cs = wlr.miozu_pointer_constraint_surface(constraint);
    if (focused != null and cs != null and focused == cs and server.constraintHasKeyboardFocus(constraint)) {
        activateConstraint(server, constraint);
    }
}

/// The constraint was destroyed (client released the lock, surface unmapped,
/// or shutdown). Drop our reference + free the tracker.
fn handlePointerConstraintDestroy(listener: *wlr.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const pc: *PointerConstraint = @fieldParentPtr("destroy", listener);
    const server = pc.server;
    if (server.active_constraint == pc.constraint) server.active_constraint = null;
    wlr.wl_list_remove(&pc.destroy.link);
    server.zig_allocator.destroy(pc);
}

/// Activate `constraint`, deactivating any previously-active one first.
fn activateConstraint(server: *Server, constraint: *wlr.wlr_pointer_constraint_v1) void {
    if (server.active_constraint == constraint) return;
    deactivateConstraint(server);
    server.active_constraint = constraint;
    wlr.wlr_pointer_constraint_v1_send_activated(constraint);
}

/// Deactivate the active constraint, if any.
fn deactivateConstraint(server: *Server) void {
    if (server.active_constraint) |c| {
        wlr.wlr_pointer_constraint_v1_send_deactivated(c);
        server.active_constraint = null;
    }
}

/// Re-evaluate which constraint (if any) applies to the surface the pointer
/// just entered. Called from the motion dispatch right after a notify_enter.
fn updateConstraintForSurface(server: *Server, surface: *wlr.wlr_surface) void {
    const mgr = server.pointer_constraints_mgr orelse return;
    if (wlr.wlr_pointer_constraints_v1_constraint_for_surface(mgr, surface, server.seat)) |c| {
        // Only activate what pointerLocked() will enforce (see Server.zig).
        if (server.constraintHasKeyboardFocus(c)) activateConstraint(server, c) else deactivateConstraint(server);
    } else {
        deactivateConstraint(server);
    }
}

fn makeListener(comptime func: *const fn (*wlr.wl_listener, ?*anyopaque) callconv(.c) void) wlr.wl_listener {
    return .{ .link = .{ .prev = null, .next = null }, .notify = func };
}

// ── Tests: wheel zoom step calculation (pure, no pointer event) ──
test "zoomStepsForDiscrete: v120 units → one step per notch" {
    const t = std.testing;
    try t.expectEqual(@as(u32, 0), zoomStepsForDiscrete(0)); // no motion
    try t.expectEqual(@as(u32, 1), zoomStepsForDiscrete(120)); // one notch up
    try t.expectEqual(@as(u32, 1), zoomStepsForDiscrete(-120)); // one notch down
    try t.expectEqual(@as(u32, 2), zoomStepsForDiscrete(240)); // two notches
    try t.expectEqual(@as(u32, 3), zoomStepsForDiscrete(-360));
    try t.expectEqual(@as(u32, 1), zoomStepsForDiscrete(60)); // hi-res sub-notch → at least 1
    // Regression: the old @abs(discrete) returned 120 here (runaway zoom).
    try t.expect(zoomStepsForDiscrete(120) != 120);
}

test "reportButtonFor maps the linux button codes teruwm receives" {
    // libinput/evdev codes → xterm report buttons. Anything else (side/extra
    // buttons) has no xterm encoding, so it must not be forwarded at all.
    try std.testing.expectEqual(@as(?u8, mouse_report.BTN_LEFT), reportButtonFor(272));
    try std.testing.expectEqual(@as(?u8, mouse_report.BTN_RIGHT), reportButtonFor(273));
    try std.testing.expectEqual(@as(?u8, mouse_report.BTN_MIDDLE), reportButtonFor(274));
    try std.testing.expectEqual(@as(?u8, null), reportButtonFor(275)); // BTN_SIDE
    try std.testing.expectEqual(@as(?u8, null), reportButtonFor(0));
}

test "shouldForwardMouse: only when an app asked and Shift is not overriding" {
    const M = teru.VtParser.MouseMode;
    const LEFT: u32 = 272;

    // No tracking: the click is teruwm's, for drag-select.
    try std.testing.expect(!shouldForwardMouse(M.none, false, LEFT));
    try std.testing.expect(!shouldForwardMouse(M.none, true, LEFT));

    // Tracking on: the app owns it, in every reporting mode.
    try std.testing.expect(shouldForwardMouse(M.normal, false, LEFT));
    try std.testing.expect(shouldForwardMouse(M.button_event, false, LEFT));
    try std.testing.expect(shouldForwardMouse(M.any_event, false, LEFT));

    // Shift always wins — otherwise an app with tracking on could never have
    // its output selected, since it would swallow every press.
    try std.testing.expect(!shouldForwardMouse(M.normal, true, LEFT));
    try std.testing.expect(!shouldForwardMouse(M.button_event, true, LEFT));
    try std.testing.expect(!shouldForwardMouse(M.any_event, true, LEFT));
}

test "shouldForwardMouse: buttons xterm cannot encode are never forwarded" {
    const M = teru.VtParser.MouseMode;
    // Right and middle are encodable; side/extra are not, and must fall through
    // to teruwm rather than emit a bogus report.
    try std.testing.expect(shouldForwardMouse(M.normal, false, 273)); // BTN_RIGHT
    try std.testing.expect(shouldForwardMouse(M.normal, false, 274)); // BTN_MIDDLE
    try std.testing.expect(!shouldForwardMouse(M.normal, false, 275)); // BTN_SIDE
    try std.testing.expect(!shouldForwardMouse(M.normal, false, 276)); // BTN_EXTRA
}

test "cellAt: the cell under the pointer is measured from the drawn origin" {
    // 8x16 cells, 8 px inset, 157x41 grid.
    const at = struct {
        fn f(px: i32, py: i32, ox: i32, oy: i32) Cell {
            return cellAt(px, py, ox, oy, 8, 8, 16, 157, 41);
        }
    }.f;
    // First cell starts at origin + inset.
    try std.testing.expectEqual(Cell{ .row = 0, .col = 0 }, at(4 + 8, 24 + 8, 4, 24));
    try std.testing.expectEqual(Cell{ .row = 0, .col = 1 }, at(4 + 8 + 8, 24 + 8, 4, 24));
    try std.testing.expectEqual(Cell{ .row = 1, .col = 0 }, at(4 + 8, 24 + 8 + 16, 4, 24));
    // The inset and anything left of / above the pane clamp to the first cell.
    try std.testing.expectEqual(Cell{ .row = 0, .col = 0 }, at(4, 24, 4, 24));
    try std.testing.expectEqual(Cell{ .row = 0, .col = 0 }, at(0, 0, 400, 300));
    // Past the grid clamps to the last cell.
    try std.testing.expectEqual(Cell{ .row = 40, .col = 156 }, at(5000, 5000, 0, 0));
}

test "cellAt: the same pointer gives a different cell for a different origin" {
    // The live bug in numbers: a pane drawn at its tile (4,24) while the
    // registry said (0,670). Measured from the registry, the report lands 41
    // rows above the cell the pointer is over.
    const drawn = cellAt(800, 900, 4, 24, 8, 8, 16, 317, 96);
    const stale = cellAt(800, 900, 0, 670, 8, 8, 16, 317, 96);
    try std.testing.expectEqual(Cell{ .row = 54, .col = 98 }, drawn);
    try std.testing.expectEqual(Cell{ .row = 13, .col = 99 }, stale);
    try std.testing.expectEqual(@as(u16, 41), drawn.row - stale.row);
}

test "autoFloatRect: a Super+click floats a tiled pane in place" {
    // The owner's desktop: one full tile on a 2560x1600 output. A press near
    // the bottom-right corner (the resize case) and one low in the pane (the
    // live y=670 case) both leave the pane where it is. Centred on the
    // pointer, the first put its top-left at (1224,764).
    const tile = FloatRect{ .x = 4, .y = 24, .w = 2552, .h = 1552 };
    for ([_][2]f64{ .{ 2500, 1540 }, .{ 1280, 1446 }, .{ 10, 30 } }) |p| {
        try std.testing.expectEqual(tile, autoFloatRect(4, 24, 2552, 1552, p[0], p[1], 800, 600, 2560, 1600));
    }
}

test "autoFloatRect: a node without a size is centred on the pointer inside the output" {
    // 800x600 default on a 1280x720 output.
    const at = struct {
        fn f(cx: f64, cy: f64) FloatRect {
            return autoFloatRect(0, 0, 0, 0, cx, cy, 800, 600, 1280, 720);
        }
    }.f;
    try std.testing.expectEqual(FloatRect{ .x = 240, .y = 60, .w = 800, .h = 600 }, at(640, 360));
    // Near the top-left: clamped at 0.
    try std.testing.expectEqual(FloatRect{ .x = 0, .y = 0, .w = 800, .h = 600 }, at(100, 100));
    // Near the bottom-right: clamped so the right and bottom edges stay on.
    try std.testing.expectEqual(FloatRect{ .x = 480, .y = 120, .w = 800, .h = 600 }, at(1270, 710));
    // Larger than the output: starts at 0.
    try std.testing.expectEqual(
        FloatRect{ .x = 0, .y = 0, .w = 2000, .h = 1000 },
        autoFloatRect(9, 9, 0, 0, 1270, 710, 2000, 1000, 1280, 720),
    );
    // Only one dimension missing: that one takes the default, and the node
    // is placed by the pointer rule.
    try std.testing.expectEqual(
        FloatRect{ .x = 0, .y = 120, .w = 400, .h = 600 },
        autoFloatRect(50, 50, 400, 0, 100, 710, 800, 600, 1280, 720),
    );
}
