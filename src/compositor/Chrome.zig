//! Chrome — the single source of truth for window border frames.
//!
//! Border frames are *derived* state: one pure rule (`decide`) over layout
//! membership, focus, fullscreen and config; one reader (`derive`) that pulls
//! those inputs from the compositor; and one idempotent pass (`applyAll`) that
//! diffs the derived Chrome against `Node.applied_chrome[slot]` and only then
//! writes the scene-rect frame via `Node.setBorder`. Covers both Wayland /
//! XWayland surfaces and terminal panes (each node has a scene_tree root for
//! its content; the frame rects are children of it).
//!
//! Shape:  state -> derive() -> Chrome table -> diff vs applied_chrome -> scene
//!
//! Rules (`decide`):
//!   * fullscreen node                       -> no frame
//!   * wm_config.border_width == 0           -> no frame
//!   * tiled node (in the layout's node_ids) -> frame iff the workspace has
//!     > 1 tiled window (smart borders; a float sharing the workspace does
//!     not count)
//!   * float / scratchpad (not in node_ids)  -> frame iff another registered
//!     node shares the workspace
//!   * otherwise                             -> focused/unfocused colour
//!
//! Every state-changing event calls `applyAll` (arrange, focus change,
//! enter/exit fullscreen, float toggle, scratchpad toggle, border_width
//! change). The diff key is (node w, h, border width, colour) — a slot is
//! touched again only when that key or the derived Chrome changed, so an
//! unconditional call is cheap and cannot leave a stale frame behind.

const std = @import("std");
const Server = @import("Server.zig");
const NodeRegistry = @import("Node.zig");

pub const Chrome = struct {
    show: bool = false,
    width: u16 = 0,
    color: u32 = 0,
};

/// The inputs the border policy depends on, split out so the rule itself can
/// be unit-tested without a compositor (see the tests at the bottom).
pub const RuleState = struct {
    focused: bool = false,
    fullscreen: bool = false,
    in_tiled_list: bool = false,
    tiled_count: usize = 0,
    /// Registered nodes on the workspace, this one included (floats and
    /// scratchpads too). Only consulted for nodes not in the tiled list.
    ws_node_count: usize = 0,
    border_width: u16 = 0,
    color_focused: u32 = 0,
    color_unfocused: u32 = 0,
};

/// Pure border rule — the whole smart-border policy in one place.
///   * fullscreen            -> no frame
///   * tiled (in tiled list) -> frame iff the workspace has > 1 tiled window
///                              (smart borders: a lone tile carries none; a
///                              float sharing the workspace doesn't count)
///   * float / scratchpad    -> frame iff something else shares the workspace
///                              (ws_node_count > 1) — keeps focus visible
///                              between a shown scratchpad and a lone tile
pub fn decide(s: RuleState) Chrome {
    if (s.fullscreen) return .{};
    if (s.border_width == 0) return .{};
    const show = if (s.in_tiled_list) s.tiled_count > 1 else s.ws_node_count > 1;
    if (!show) return .{};
    return .{
        .show = true,
        .width = s.border_width,
        .color = if (s.focused) s.color_focused else s.color_unfocused,
    };
}

/// The one place focused/unfocused colour is picked.
pub fn color(server: *const Server, focused: bool) u32 {
    return if (focused) server.wm_config.border_color_focused else server.wm_config.border_color_unfocused;
}

/// True if `slot` is the currently-focused window (xdg view or xwayland
/// surface). Moved here from ServerLayout so the border rule owns the one
/// definition of "focused" it uses.
pub fn isSlotFocused(server: *const Server, slot: u16) bool {
    if (server.focused_view) |view| {
        if (server.nodes.xdg_view[slot]) |opaque_view| {
            if (@intFromPtr(view) == @intFromPtr(opaque_view)) return true;
        }
    }
    if (server.focused_xwayland) |xw| {
        if (server.nodes.xwayland_surface[slot]) |slot_xw| {
            if (@intFromPtr(xw) == @intFromPtr(slot_xw)) return true;
        }
    }
    return false;
}

/// Read the live compositor state for `slot` and derive its border.
/// Covers both kinds: terminals use the same rule (they consume `show` and
/// and `color`; the same fields drive the scene-rect frame applied below.)
pub fn derive(server: *const Server, slot: u16) Chrome {
    const kind = server.nodes.kind[slot];
    if (kind == .empty) return .{};
    const nid = server.nodes.node_id[slot];
    var st = RuleState{
        .focused = if (kind == .terminal)
            (if (server.focused_terminal) |ft| ft.node_id == nid else false)
        else
            isSlotFocused(server, slot),
        .fullscreen = if (server.fullscreen_node) |fs| fs == nid else false,
        .border_width = server.wm_config.border_width,
        .color_focused = server.wm_config.border_color_focused,
        .color_unfocused = server.wm_config.border_color_unfocused,
    };
    const ws = server.nodes.workspace[slot];
    st.ws_node_count = server.nodes.countInWorkspace(ws);
    if (ws < server.layout_engine.workspaces.len) {
        const tiled = server.layout_engine.workspaces[ws].node_ids.items;
        st.tiled_count = tiled.len;
        for (tiled) |id| {
            if (id == nid) {
                st.in_tiled_list = true;
                break;
            }
        }
    }
    return decide(st);
}

/// Apply the derived border to one node (wayland surface or terminal pane). Touches the scene only when
/// the diff key (geometry + derived Chrome) changed.
fn applySlot(server: *Server, slot: u16) void {
    const kind = server.nodes.kind[slot];
    if (kind != .wayland_surface and kind != .terminal) return;
    const c = derive(server, slot);
    const w: u32 = if (c.show) server.nodes.width[slot] else 0;
    const h: u32 = if (c.show) server.nodes.height[slot] else 0;
    const prev = server.nodes.applied_chrome[slot];
    if (prev.w == w and prev.h == h and prev.bw == c.width and prev.color == c.color) return;
    if (c.show) {
        server.nodes.setBorder(slot, c.width, c.color);
    } else {
        server.nodes.setBorder(slot, 0, 0);
    }
    server.nodes.applied_chrome[slot] = .{
        .w = w,
        .h = h,
        .bw = if (c.show) c.width else 0,
        .color = if (c.show) c.color else 0,
    };
}

/// The one chrome pass. Idempotent and allocation-free; call it after any
/// event that can change what `derive` reads: arrange, focus change,
/// enter/exit fullscreen, float/scratchpad toggles, config changes.
pub fn applyAll(server: *Server) void {
    var i: u16 = 0;
    while (i < NodeRegistry.max_nodes) : (i += 1) {
        applySlot(server, i);
    }
    // Every focus change funnels through here, so this is where the
    // keyboard layout follows focus ([layouts] rules).
    @import("ServerInput.zig").syncLayoutRule(server);
}

// ── Tests ──────────────────────────────────────────────────────

const testing = std.testing;

test "decide: solo tiled window carries no border (smart borders)" {
    try testing.expect(!decide(.{
        .in_tiled_list = true,
        .tiled_count = 1,
        .focused = true,
        .border_width = 2,
        .color_focused = 0xFFFF7733,
        .color_unfocused = 0xFF3a3d44,
    }).show);
}

test "decide: shared workspace -> border with focused/unfocused colour" {
    const base = RuleState{
        .in_tiled_list = true,
        .tiled_count = 2,
        .border_width = 2,
        .color_focused = 0xFFFF7733,
        .color_unfocused = 0xFF3a3d44,
    };
    const unfocused = decide(base);
    try testing.expect(unfocused.show);
    try testing.expectEqual(@as(u16, 2), unfocused.width);
    try testing.expectEqual(@as(u32, 0xFF3a3d44), unfocused.color);

    var focused_state = base;
    focused_state.focused = true;
    const focused = decide(focused_state);
    try testing.expect(focused.show);
    try testing.expectEqual(@as(u32, 0xFFFF7733), focused.color);
}

test "decide: fullscreen suppresses the frame even in a shared workspace" {
    try testing.expect(!decide(.{
        .in_tiled_list = true,
        .tiled_count = 3,
        .focused = true,
        .fullscreen = true,
        .border_width = 2,
    }).show);
}

test "decide: tiled smart-borders count tiled windows only (a float does not count)" {
    try testing.expect(!decide(.{
        .in_tiled_list = true,
        .tiled_count = 1,
        .ws_node_count = 2, // lone tile + a float on the same workspace
        .focused = true,
        .border_width = 2,
    }).show);
}

test "decide: float/scratchpad gets a frame only while something else shares the workspace" {
    const base = RuleState{
        .in_tiled_list = false,
        .tiled_count = 3,
        .focused = true,
        .border_width = 2,
        .color_focused = 0xFFFF7733,
        .color_unfocused = 0xFF3a3d44,
    };
    var alone = base;
    alone.ws_node_count = 1;
    try testing.expect(!decide(alone).show);

    var shared = base;
    shared.ws_node_count = 2;
    const c = decide(shared);
    try testing.expect(c.show);
    try testing.expectEqual(@as(u32, 0xFFFF7733), c.color);
}

test "decide: border_width 0 disables the frame" {
    try testing.expect(!decide(.{
        .in_tiled_list = true,
        .tiled_count = 2,
        .focused = true,
        .border_width = 0,
    }).show);
}
