//! Node registry for the miozu compositor.
//!
//! Manages the mapping between tiling engine node IDs and their backing
//! surfaces (terminal panes or Wayland clients). Uses a struct-of-arrays
//! layout for cache-friendly tiling calculation — position/size arrays
//! are contiguous in memory so the layout engine touches minimal cache
//! lines when computing rects for all nodes.
//!
//! Fixed capacity (256 nodes). Zero allocation after init. Node IDs are
//! u64 to match libteru's Multiplexer.next_pane_id.

const std = @import("std");
const wlr = @import("wlr.zig");

const Node = @This();

pub const max_nodes = 256;

/// Sentinel workspace index marking a node as "hidden / scratchpad
/// bucket." Nodes with this workspace never appear in any tiling
/// layout and never render — they're parked until a
/// teruwm_scratchpad toggle moves them onto a real workspace.
/// xmonad calls this the `NSP` workspace.
pub const HIDDEN_WS: u8 = 0xFF;

/// Maximum scratchpad-name length (null-terminated; 15 printable chars).
pub const max_scratchpad_name = 16;

pub const Kind = enum(u8) {
    empty, // slot is unused
    terminal, // backed by a libteru Pane (software-rendered)
    wayland_surface, // backed by a wlr_xdg_toplevel (GPU-composited)
};

/// Diff key for the Chrome border pass (Chrome.zig): the geometry + border
/// actually written to the scene for this slot last time. `applySlot` only
/// touches `border_rects` again when the freshly derived Chrome or the
/// node's size differs from this. Zeroed on slot allocation and removal.
pub const AppliedChrome = struct {
    w: u32 = 0,
    h: u32 = 0,
    bw: u16 = 0,
    color: u32 = 0,
};

// ── Struct-of-Arrays storage ───────────────────────────────────
// Layout calculation only touches pos/size arrays (64 bytes per 8 nodes).
// Kind and surface pointers are cold data — only accessed on focus change
// or render, never during tiling math.

// Hot path: touched every layout recalculation
pos_x: [max_nodes]i32 = @splat(0),
pos_y: [max_nodes]i32 = @splat(0),
width: [max_nodes]u32 = @splat(0),
height: [max_nodes]u32 = @splat(0),

// Warm path: touched on workspace switch and focus change
kind: [max_nodes]Kind = @splat(.empty),
node_id: [max_nodes]u64 = @splat(0),
workspace: [max_nodes]u8 = @splat(0),
floating: [max_nodes]bool = @splat(false),

// Cold path: touched only on render or surface interaction
// What draws the node: a window's tree, or a terminal pane's (content buffer
// plus border rects). applyRect / applyPosition move it together with pos_x /
// pos_y; a path that wrote only one of them drew a pane in one place while
// every mouse report was computed against the other.
scene_tree: [max_nodes]?*wlr.wlr_scene_tree = @splat(null),
xdg_toplevel: [max_nodes]?*wlr.wlr_xdg_toplevel = @splat(null),
// Populated for XWayland-backed nodes. When non-null, applyRect drives
// wlr_xwayland_surface_configure instead of xdg_toplevel_set_size —
// without this, Emacs / Steam / GIMP stay at their default pre-map size
// (usually a single pixel in the top-left corner) no matter how the
// tiling engine lays them out.
xwayland_surface: [max_nodes]?*wlr.wlr_xwayland_surface = @splat(null),

// Four scene_rect nodes that draw a border frame around wayland /
// xwayland surfaces. Terminal panes draw their border inside their
// own pixel buffer (for crisp SIMD paint); these rects give xdg +
// xwayland clients the same visual. Index 0..3 = top, right, bottom,
// left. Null entries mean no border (border_width = 0 or
// allocation failed at create time).
border_rects: [max_nodes][4]?*wlr.wlr_scene_rect = @splat(@splat(null)),
// What the Chrome pass (Chrome.zig) last applied to border_rects[slot].
// See AppliedChrome; reset on add and remove.
applied_chrome: [max_nodes]AppliedChrome = @splat(.{}),
// Back-pointer to the XdgView owning this slot. Stored as *anyopaque
// to avoid a Node↔XdgView import cycle (XdgView imports Server imports
// Node). Click-to-focus + Win+X need this to resolve the node_id under
// the cursor to the XdgView* that focusView/closeFocused operate on.
xdg_view: [max_nodes]?*anyopaque = @splat(null),

// Identity: touched on MCP queries, name lookups, config rule matching
name: [max_nodes][32]u8 = @splat(@splat(0)),
name_len: [max_nodes]u8 = @splat(0),
group_id: [max_nodes]u8 = @splat(0), // 0=none, 1-255=group index
app_id: [max_nodes][64]u8 = @splat(@splat(0)),
app_id_len: [max_nodes]u8 = @splat(0),

// Urgency bit — set by xdg_activation_v1 when a hidden client
// requests focus. Cleared on focus gain. Bar renders an indicator
// on workspaces containing any urgent node.
urgent: [max_nodes]bool = @splat(false),

// Per-workspace urgent count. Maintained incrementally by
// markUrgent / clearUrgent / moveSlotToWorkspace / remove so
// `anyUrgentOnWorkspace` is O(1) instead of scanning 256 slots
// once per pill × 10 pills × 60 Hz on the bar render path. Index
// in [0..10); HIDDEN_WS (0xFF) doesn't participate — hidden
// scratchpads are not shown in bar pills.
urgent_count_per_ws: [10]u16 = @splat(0),

/// node_id → slot index. Maintained by addSurface / addTerminal /
/// remove; findById answers in O(1) rather than scanning 256 slots
/// on every cursor-motion + focus + screenshot + MCP call (32+
/// callers across the compositor). Allocator comes in through the
/// add/remove functions that already take one.
by_id: std.AutoHashMapUnmanaged(u64, u16) = .empty,

// Scratchpad name — non-empty iff this node is a scratchpad managed
// by the xmonad NamedScratchpad pattern. Toggling a scratchpad flips
// its `workspace` between HIDDEN_WS and the currently-focused real
// workspace. Same name used on repeat toggles to find the same node.
scratchpad_name: [max_nodes][max_scratchpad_name]u8 = @splat(@splat(0)),
scratchpad_name_len: [max_nodes]u8 = @splat(0),

/// A scratchpad the user has MOVED or RESIZED by hand, stored as fractions
/// of the output it was placed on -- [x, y, w, h] -- not pixels. Fractions,
/// because the per-name rule is a fraction too: that is what lets a
/// scratchpad keep its place across a resolution change or a move to a
/// different-sized monitor. Pixels would pin it off-screen.
/// Only consulted when scratch_frac_set is true; until the user moves it,
/// the [scratchpad.NAME] rule stays authoritative.
scratch_frac: [max_nodes][4]f32 = @splat(@splat(0)),
scratch_frac_set: [max_nodes]bool = @splat(false),

// Bookkeeping
count: u16 = 0,

// ── Public API ─────────────────────────────────────────────────

/// Register a new Wayland surface node. Returns the slot index.
/// `view` is the opaque XdgView back-pointer (see `xdg_view` field).
pub fn addSurface(self: *Node, allocator: std.mem.Allocator, id: u64, ws: u8, toplevel: ?*wlr.wlr_xdg_toplevel, tree: *wlr.wlr_scene_tree, view: ?*anyopaque) ?u16 {
    const slot = self.findEmptySlot() orelse return null;
    self.kind[slot] = .wayland_surface;
    self.node_id[slot] = id;
    self.workspace[slot] = ws;
    self.xdg_toplevel[slot] = toplevel;
    self.xwayland_surface[slot] = null;
    self.scene_tree[slot] = tree;
    self.xdg_view[slot] = view;
    self.applied_chrome[slot] = .{};
    self.pos_x[slot] = 0;
    self.pos_y[slot] = 0;
    self.width[slot] = 0;
    self.height[slot] = 0;
    self.floating[slot] = false;
    self.name_len[slot] = 0;
    self.group_id[slot] = 0;
    self.app_id_len[slot] = 0;
    self.urgent[slot] = false;
    self.scratchpad_name_len[slot] = 0;
    self.scratch_frac_set[slot] = false;
    self.scratch_frac[slot] = @splat(0);
    self.by_id.put(allocator, id, slot) catch {};
    self.count += 1;
    return slot;
}

/// Register a terminal pane node. Returns the slot index. `tree` is
/// the pane's scene tree (null only in tests without a scene); every later
/// position write moves it along with the registry.
pub fn addTerminal(self: *Node, allocator: std.mem.Allocator, id: u64, ws: u8, tree: ?*wlr.wlr_scene_tree) ?u16 {
    const slot = self.findEmptySlot() orelse return null;
    self.kind[slot] = .terminal;
    self.node_id[slot] = id;
    self.workspace[slot] = ws;
    self.xdg_toplevel[slot] = null;
    self.scene_tree[slot] = tree;
    self.applied_chrome[slot] = .{};
    self.pos_x[slot] = 0;
    self.pos_y[slot] = 0;
    self.width[slot] = 0;
    self.height[slot] = 0;
    self.floating[slot] = false;
    self.name_len[slot] = 0;
    self.group_id[slot] = 0;
    self.app_id_len[slot] = 0;
    self.urgent[slot] = false;
    self.scratchpad_name_len[slot] = 0;
    self.scratch_frac_set[slot] = false;
    self.scratch_frac[slot] = @splat(0);
    self.by_id.put(allocator, id, slot) catch {};
    self.count += 1;
    return slot;
}

/// Remove a node by its ID. Returns true if found and removed.
pub fn remove(self: *Node, id: u64) bool {
    const slot = self.by_id.get(id) orelse return false;
    const i: usize = slot;
    if (self.kind[i] == .empty or self.node_id[i] != id) return false;

    // Keep urgent-count coherent: a removed urgent node means the
    // workspace no longer has this particular reason to show the
    // pill indicator.
    if (self.urgent[i]) {
        const ws = self.workspace[i];
        if (ws < self.urgent_count_per_ws.len) self.urgent_count_per_ws[ws] -|= 1;
    }
    // Border rects are CHILDREN of the slot's scene tree, and
    // wlr_scene_node_destroy frees children recursively — if the tree is
    // already gone, so are the rects. This call is only safe because
    // every path that destroys the tree first (XwaylandView's
    // scene_destroy_listener) nulls border_rects[slot] before we get
    // here; destroyBorderRects skips null entries.
    self.destroyBorderRects(@intCast(i));
    self.applied_chrome[i] = .{};
    self.kind[i] = .empty;
    self.node_id[i] = 0;
    self.scene_tree[i] = null;
    self.xdg_toplevel[i] = null;
    self.xwayland_surface[i] = null;
    self.xdg_view[i] = null;
    self.floating[i] = false;
    self.name_len[i] = 0;
    self.group_id[i] = 0;
    self.app_id_len[i] = 0;
    self.urgent[i] = false;
    self.scratchpad_name_len[i] = 0;
    self.scratch_frac_set[i] = false;
    self.scratch_frac[i] = @splat(0);
    _ = self.by_id.remove(id);
    self.count -= 1;
    return true;
}

// ── Urgency ────────────────────────────────────────────────────

/// Set the urgent bit on a node. Returns true iff the bit transitioned
/// from false → true (so callers only fire notifications on the edge).
pub fn markUrgent(self: *Node, slot: u16) bool {
    if (slot >= max_nodes or self.kind[slot] == .empty) return false;
    if (self.urgent[slot]) return false;
    self.urgent[slot] = true;
    const ws = self.workspace[slot];
    if (ws < self.urgent_count_per_ws.len) self.urgent_count_per_ws[ws] += 1;
    return true;
}

/// Clear the urgent bit. Returns true iff it was set.
pub fn clearUrgent(self: *Node, slot: u16) bool {
    if (slot >= max_nodes) return false;
    if (!self.urgent[slot]) return false;
    self.urgent[slot] = false;
    const ws = self.workspace[slot];
    if (ws < self.urgent_count_per_ws.len) self.urgent_count_per_ws[ws] -|= 1;
    return true;
}

/// Move a slot to a new workspace, keeping urgent-count in sync.
/// All external mutations of `workspace[slot]` should go through
/// this so the bitfield stays coherent.
pub fn moveSlotToWorkspace(self: *Node, slot: u16, new_ws: u8) void {
    if (slot >= max_nodes or self.kind[slot] == .empty) return;
    const old_ws = self.workspace[slot];
    if (old_ws == new_ws) return;
    if (self.urgent[slot]) {
        if (old_ws < self.urgent_count_per_ws.len) self.urgent_count_per_ws[old_ws] -|= 1;
        if (new_ws < self.urgent_count_per_ws.len) self.urgent_count_per_ws[new_ws] += 1;
    }
    self.workspace[slot] = new_ws;
}

/// Any urgent node on workspace `ws`? O(1) via the per-ws counter.
pub fn anyUrgentOnWorkspace(self: *const Node, ws: u8) bool {
    if (ws >= self.urgent_count_per_ws.len) return false;
    return self.urgent_count_per_ws[ws] > 0;
}

// ── Scratchpad identity (xmonad NamedScratchpad model) ─────────

/// Tag a slot as a named scratchpad. Empty name clears. Max 15 chars
/// (truncated silently). If another slot already holds this name
/// (shouldn't happen under normal flow, but could via MCP misuse or
/// a race during scratchpad spawn), that prior tag is cleared to keep
/// `findByScratchpad` single-valued — the toggle semantics break
/// otherwise (two slots oscillating). The pane itself is untouched.
pub fn setScratchpad(self: *Node, slot: u16, name: []const u8) void {
    if (slot >= max_nodes) return;
    const len = @min(name.len, max_scratchpad_name - 1);
    if (len > 0) {
        if (self.findByScratchpad(name[0..len])) |existing| {
            if (existing != slot) self.scratchpad_name_len[existing] = 0;
        }
    }
    @memcpy(self.scratchpad_name[slot][0..len], name[0..len]);
    self.scratchpad_name[slot][len] = 0;
    self.scratchpad_name_len[slot] = @intCast(len);
}

pub fn getScratchpad(self: *const Node, slot: u16) []const u8 {
    if (slot >= max_nodes) return &[_]u8{};
    return self.scratchpad_name[slot][0..self.scratchpad_name_len[slot]];
}

/// Find the slot tagged with this scratchpad name, if any.
pub fn findByScratchpad(self: *const Node, name: []const u8) ?u16 {
    var it = self.by_id.valueIterator();
    while (it.next()) |slot_ptr| {
        const i: usize = slot_ptr.*;
        const n = self.scratchpad_name_len[i];
        if (n == 0 or n != name.len) continue;
        if (std.mem.eql(u8, self.scratchpad_name[i][0..n], name)) return slot_ptr.*;
    }
    return null;
}

/// A node is "hidden" when parked in the scratchpad bucket.
pub fn isHidden(self: *const Node, slot: u16) bool {
    if (slot >= max_nodes) return false;
    return self.workspace[slot] == HIDDEN_WS;
}

/// Find a node's slot index by its ID.
pub fn findById(self: *const Node, id: u64) ?u16 {
    return self.by_id.get(id);
}

/// Free the node_id → slot index. Server.deinit calls this.
pub fn deinitIndex(self: *Node, allocator: std.mem.Allocator) void {
    self.by_id.deinit(allocator);
}

/// Find a node's slot index by its xdg_toplevel pointer. Called on
/// xdg-activation events — infrequent enough that a linear scan over
/// active slots (via by_id iterator) beats maintaining a second index.
pub fn findByToplevel(self: *const Node, toplevel: *wlr.wlr_xdg_toplevel) ?u16 {
    var it = self.by_id.valueIterator();
    while (it.next()) |slot_ptr| {
        const i: usize = slot_ptr.*;
        if (self.kind[i] == .wayland_surface and self.xdg_toplevel[i] == toplevel) {
            return slot_ptr.*;
        }
    }
    return null;
}

/// Apply a rect from the LayoutEngine to a node slot.
/// This is the hot-path bridge: layout engine produces rects, we store them
/// and position the scene graph node.
pub fn applyRect(self: *Node, slot: u16, x: i32, y: i32, w: u32, h: u32) void {
    self.pos_x[slot] = x;
    self.pos_y[slot] = y;
    self.width[slot] = w;
    self.height[slot] = h;

    self.positionDrawnNode(slot, x, y);

    // Resize the wayland client. XDG and XWayland take different calls;
    // we dispatch on whichever pointer was populated by addSurface.
    if (self.kind[slot] == .wayland_surface) {
        if (self.xdg_toplevel[slot]) |toplevel| {
            _ = wlr.wlr_xdg_toplevel_set_size(toplevel, w, h);
        } else if (self.xwayland_surface[slot]) |xw| {
            // XWayland takes absolute screen coordinates, not
            // workspace-relative — wlr_scene_node_set_position handles
            // compositing position; xwayland_surface_configure only
            // informs the X11 client of its geometry.
            const ww: u16 = if (w > 0xFFFF) 0xFFFF else @intCast(w);
            const hh: u16 = if (h > 0xFFFF) 0xFFFF else @intCast(h);
            const xx: i16 = @truncate(x);
            const yy: i16 = @truncate(y);
            wlr.wlr_xwayland_surface_configure(xw, xx, yy, ww, hh);
        }
    }
}

/// Position-only variant of applyRect for interactive move drags:
/// stores the new origin, moves the scene node, and keeps the X11
/// client's idea of its own position in sync. The move drag used to
/// skip the xwayland configure, so after a Super+drag the scene and
/// the X server disagreed about where the window was — X11 clients
/// (games) then computed pointer coordinates against the stale origin
/// and clicks landed offset from the pixels.
pub fn applyPosition(self: *Node, slot: u16, x: i32, y: i32) void {
    self.pos_x[slot] = x;
    self.pos_y[slot] = y;

    self.positionDrawnNode(slot, x, y);

    if (self.kind[slot] == .wayland_surface) {
        if (self.xwayland_surface[slot]) |xw| {
            const w = self.width[slot];
            const h = self.height[slot];
            const ww: u16 = if (w > 0xFFFF) 0xFFFF else @intCast(w);
            const hh: u16 = if (h > 0xFFFF) 0xFFFF else @intCast(h);
            const xx: i16 = @truncate(x);
            const yy: i16 = @truncate(y);
            wlr.wlr_xwayland_surface_configure(xw, xx, yy, ww, hh);
        }
    }
}

/// Move the scene tree that draws `slot` to (x, y). applyRect and
/// applyPosition are the only callers, so a node's drawn position changes only
/// together with pos_x / pos_y. There is deliberately no other setter for a
/// terminal pane's position (TerminalPane has none).
fn positionDrawnNode(self: *Node, slot: u16, x: i32, y: i32) void {
    const tree = self.scene_tree[slot] orelse return;
    if (wlr.miozu_scene_tree_node(tree)) |n| wlr.wlr_scene_node_set_position(n, x, y);
}

/// Ensure the 4 border scene_rects exist for `slot` with the given
/// width + colour (ARGB u32). Rects are children of the slot's own
/// scene_tree so they inherit position translations. Size 0 means no
/// border — existing rects are destroyed to keep the scene sparse.
pub fn setBorder(self: *Node, slot: u16, bw: u16, argb: u32) void {
    // wayland/xwayland surfaces AND terminal panes (each has a scene_tree root
    // for its content; the frame rects are children of it).
    if (self.kind[slot] != .wayland_surface and self.kind[slot] != .terminal) return;
    const tree = self.scene_tree[slot] orelse return;

    if (bw == 0) {
        for (&self.border_rects[slot]) |*slot_ptr| {
            if (slot_ptr.*) |rect| {
                wlr.wlr_scene_node_destroy(wlr.miozu_scene_rect_node(rect));
                slot_ptr.* = null;
            }
        }
        return;
    }

    const color = argbToFloats(argb);
    const w: c_int = @intCast(self.width[slot]);
    const h: c_int = @intCast(self.height[slot]);
    const bw_i: c_int = @intCast(bw);

    // One rect per side. Sizes/positions are tree-local.
    const specs: [4]struct { x: c_int, y: c_int, w: c_int, h: c_int } = .{
        .{ .x = -bw_i, .y = -bw_i, .w = w + 2 * bw_i, .h = bw_i }, // top
        .{ .x = w, .y = -bw_i, .w = bw_i, .h = h + 2 * bw_i }, // right
        .{ .x = -bw_i, .y = h, .w = w + 2 * bw_i, .h = bw_i }, // bottom
        .{ .x = -bw_i, .y = 0, .w = bw_i, .h = h }, // left
    };

    for (specs, 0..) |spec, i| {
        if (self.border_rects[slot][i]) |rect| {
            wlr.wlr_scene_rect_set_size(rect, spec.w, spec.h);
            wlr.wlr_scene_rect_set_color(rect, &color);
            wlr.wlr_scene_node_set_position(wlr.miozu_scene_rect_node(rect), spec.x, spec.y);
        } else {
            if (wlr.wlr_scene_rect_create(tree, spec.w, spec.h, &color)) |rect| {
                self.border_rects[slot][i] = rect;
                wlr.wlr_scene_node_set_position(wlr.miozu_scene_rect_node(rect), spec.x, spec.y);
            }
        }
    }
}

/// Destroy border rects for `slot` — called from remove() so the scene
/// graph doesn't keep dangling rects after a window closes.
fn destroyBorderRects(self: *Node, slot: u16) void {
    for (&self.border_rects[slot]) |*slot_ptr| {
        if (slot_ptr.*) |rect| {
            wlr.wlr_scene_node_destroy(wlr.miozu_scene_rect_node(rect));
            slot_ptr.* = null;
        }
    }
}

/// ARGB u32 → [4]f32 (R, G, B, A) in wlroots' scene_rect colour
/// format. Pre-multiplies alpha so translucent borders composite
/// correctly over whatever is below them.
fn argbToFloats(argb: u32) [4]f32 {
    const a: f32 = @as(f32, @floatFromInt((argb >> 24) & 0xFF)) / 255.0;
    const r: f32 = @as(f32, @floatFromInt((argb >> 16) & 0xFF)) / 255.0;
    const g: f32 = @as(f32, @floatFromInt((argb >> 8) & 0xFF)) / 255.0;
    const b: f32 = @as(f32, @floatFromInt(argb & 0xFF)) / 255.0;
    return .{ r * a, g * a, b * a, a };
}

/// Count nodes in a specific workspace.
pub fn countInWorkspace(self: *const Node, ws: u8) u16 {
    var n: u16 = 0;
    var it = self.by_id.valueIterator();
    while (it.next()) |slot_ptr| {
        if (self.workspace[slot_ptr.*] == ws) n += 1;
    }
    return n;
}

// ── Name & Identity ───────────────────────────────────────────

/// Assign a human-readable name to a node (max 31 chars).
pub fn setName(self: *Node, slot: u16, n: []const u8) void {
    const len = @min(n.len, 31);
    @memcpy(self.name[slot][0..len], n[0..len]);
    self.name[slot][len] = 0;
    self.name_len[slot] = @intCast(len);
}

/// Get a node's name (empty slice if unnamed).
pub fn getName(self: *const Node, slot: u16) []const u8 {
    return self.name[slot][0..self.name_len[slot]];
}

/// Store a Wayland app_id for a node.
pub fn setAppId(self: *Node, slot: u16, aid: []const u8) void {
    const len = @min(aid.len, 63);
    @memcpy(self.app_id[slot][0..len], aid[0..len]);
    self.app_id[slot][len] = 0;
    self.app_id_len[slot] = @intCast(len);
}

/// Get a node's app_id (empty slice if none).
pub fn getAppId(self: *const Node, slot: u16) []const u8 {
    return self.app_id[slot][0..self.app_id_len[slot]];
}

/// Find a node by name. If workspace is non-null, only search that workspace.
pub fn findByName(self: *const Node, n: []const u8, ws: ?u8) ?u16 {
    if (n.len == 0) return null;
    var it = self.by_id.valueIterator();
    while (it.next()) |slot_ptr| {
        const i: usize = slot_ptr.*;
        if (ws) |w| { if (self.workspace[i] != w) continue; }
        if (self.name_len[i] == n.len and std.mem.eql(u8, self.name[i][0..self.name_len[i]], n)) {
            return slot_ptr.*;
        }
    }
    return null;
}

// ── Internal ───────────────────────────────────────────────────

fn findEmptySlot(self: *const Node) ?u16 {
    for (0..max_nodes) |i| {
        if (self.kind[i] == .empty) return @intCast(i);
    }
    return null; // full
}

// ── Tests ──────────────────────────────────────────────────────

test "add and remove nodes" {
    var reg = Node{};
    defer reg.deinitIndex(std.testing.allocator);
    try std.testing.expectEqual(@as(u16, 0), reg.count);

    const s1 = reg.addTerminal(std.testing.allocator, 100, 0, null).?;
    try std.testing.expectEqual(@as(u16, 1), reg.count);
    try std.testing.expectEqual(Kind.terminal, reg.kind[s1]);
    try std.testing.expectEqual(@as(u64, 100), reg.node_id[s1]);

    const s2 = reg.addTerminal(std.testing.allocator, 200, 1, null).?;
    try std.testing.expectEqual(@as(u16, 2), reg.count);

    try std.testing.expect(reg.remove(100));
    try std.testing.expectEqual(@as(u16, 1), reg.count);
    try std.testing.expectEqual(Kind.empty, reg.kind[s1]);

    // Slot reuse
    const s3 = reg.addTerminal(std.testing.allocator, 300, 0, null).?;
    try std.testing.expectEqual(s1, s3); // reuses freed slot
    _ = s2;
}

test "findById and findByToplevel" {
    var reg = Node{};
    defer reg.deinitIndex(std.testing.allocator);
    _ = reg.addTerminal(std.testing.allocator, 42, 0, null);
    _ = reg.addTerminal(std.testing.allocator, 99, 1, null);

    try std.testing.expectEqual(@as(?u16, 0), reg.findById(42));
    try std.testing.expectEqual(@as(?u16, 1), reg.findById(99));
    try std.testing.expectEqual(@as(?u16, null), reg.findById(777));
}

test "applyRect stores position and size" {
    var reg = Node{};
    defer reg.deinitIndex(std.testing.allocator);
    const slot = reg.addTerminal(std.testing.allocator, 1, 0, null).?;
    reg.applyRect(slot, 100, 200, 960, 540);

    try std.testing.expectEqual(@as(i32, 100), reg.pos_x[slot]);
    try std.testing.expectEqual(@as(i32, 200), reg.pos_y[slot]);
    try std.testing.expectEqual(@as(u32, 960), reg.width[slot]);
    try std.testing.expectEqual(@as(u32, 540), reg.height[slot]);
}

test "a terminal's drawn position moves with every registry position write" {
    // A real scene graph: the rect stands in for the pane's scene
    // buffer inside its tree. wlr_scene_node_coords is what wlroots draws from.
    const scene = wlr.wlr_scene_create() orelse return error.SkipZigTest;
    const root = wlr.miozu_scene_tree(scene).?;
    defer wlr.wlr_scene_node_destroy(wlr.miozu_scene_tree_node(root).?);
    const color: [4]f32 = .{ 0, 0, 0, 1 };
    const tree = wlr.wlr_scene_tree_create(root).?;
    const buffer_node = wlr.miozu_scene_rect_node(wlr.wlr_scene_rect_create(tree, 100, 50, &color).?);

    var reg = Node{};
    defer reg.deinitIndex(std.testing.allocator);
    const slot = reg.addTerminal(std.testing.allocator, 7, 0, tree).?;

    const drawn = struct {
        fn at(node: *wlr.wlr_scene_node) [2]c_int {
            var x: c_int = -1;
            var y: c_int = -1;
            _ = wlr.wlr_scene_node_coords(node, &x, &y);
            return .{ x, y };
        }
    }.at;

    // Tiled arrange, then the Super+click float: the case where the registry
    // used to move and the pane did not.
    reg.applyRect(slot, 4, 24, 2552, 1552);
    try std.testing.expectEqual([2]c_int{ 4, 24 }, drawn(buffer_node));
    reg.applyRect(slot, 0, 670, 2552, 1552);
    try std.testing.expectEqual([2]c_int{ 0, 670 }, drawn(buffer_node));
    try std.testing.expectEqual([2]c_int{ reg.pos_x[slot], reg.pos_y[slot] }, drawn(buffer_node));

    // Move drag.
    reg.applyPosition(slot, 30, 40);
    try std.testing.expectEqual([2]c_int{ 30, 40 }, drawn(buffer_node));

    // A removed slot forgets the node, so a reused slot cannot move a
    // buffer that belongs to a pane that is gone.
    try std.testing.expect(reg.remove(7));
    try std.testing.expectEqual(@as(?*wlr.wlr_scene_tree, null), reg.scene_tree[slot]);
    const reused = reg.addTerminal(std.testing.allocator, 8, 0, null).?;
    try std.testing.expectEqual(slot, reused);
    reg.applyRect(reused, 500, 500, 10, 10);
    try std.testing.expectEqual([2]c_int{ 30, 40 }, drawn(buffer_node));
}

test "countInWorkspace" {
    var reg = Node{};
    defer reg.deinitIndex(std.testing.allocator);
    _ = reg.addTerminal(std.testing.allocator, 1, 0, null);
    _ = reg.addTerminal(std.testing.allocator, 2, 0, null);
    _ = reg.addTerminal(std.testing.allocator, 3, 1, null);

    try std.testing.expectEqual(@as(u16, 2), reg.countInWorkspace(0));
    try std.testing.expectEqual(@as(u16, 1), reg.countInWorkspace(1));
    try std.testing.expectEqual(@as(u16, 0), reg.countInWorkspace(5));
}

test "setName and findByName" {
    var reg = Node{};
    defer reg.deinitIndex(std.testing.allocator);
    const s1 = reg.addTerminal(std.testing.allocator, 1, 0, null).?;
    const s2 = reg.addTerminal(std.testing.allocator, 2, 0, null).?;
    const s3 = reg.addTerminal(std.testing.allocator, 3, 1, null).?;

    reg.setName(s1, "editor");
    reg.setName(s2, "terminal");
    reg.setName(s3, "browser");

    try std.testing.expect(std.mem.eql(u8, "editor", reg.getName(s1)));
    try std.testing.expect(std.mem.eql(u8, "terminal", reg.getName(s2)));
    try std.testing.expect(std.mem.eql(u8, "browser", reg.getName(s3)));

    // Find by name (any workspace)
    try std.testing.expectEqual(@as(?u16, s1), reg.findByName("editor", null));
    try std.testing.expectEqual(@as(?u16, s3), reg.findByName("browser", null));
    try std.testing.expectEqual(@as(?u16, null), reg.findByName("nonexistent", null));

    // Find by name (specific workspace)
    try std.testing.expectEqual(@as(?u16, s1), reg.findByName("editor", 0));
    try std.testing.expectEqual(@as(?u16, null), reg.findByName("browser", 0)); // browser is on ws 1
    try std.testing.expectEqual(@as(?u16, s3), reg.findByName("browser", 1));

    // Empty name
    try std.testing.expectEqual(@as(?u16, null), reg.findByName("", null));
}

test "max capacity" {
    var reg = Node{};
    defer reg.deinitIndex(std.testing.allocator);
    for (0..max_nodes) |i| {
        try std.testing.expect(reg.addTerminal(std.testing.allocator, @intCast(i), 0, null) != null);
    }
    try std.testing.expectEqual(@as(u16, max_nodes), reg.count);
    try std.testing.expectEqual(@as(?u16, null), reg.addTerminal(std.testing.allocator, 999, 0, null));
}

test "scratchpad — setScratchpad / findByScratchpad / isHidden" {
    var reg = Node{};
    defer reg.deinitIndex(std.testing.allocator);
    const s1 = reg.addTerminal(std.testing.allocator, 1, 0, null).?;
    const s2 = reg.addTerminal(std.testing.allocator, 2, 0, null).?;
    _ = s2;

    // Untagged slot — not findable as a scratchpad.
    try std.testing.expect(reg.findByScratchpad("term") == null);

    reg.setScratchpad(s1, "term");
    try std.testing.expectEqualStrings("term", reg.getScratchpad(s1));
    try std.testing.expectEqual(@as(?u16, s1), reg.findByScratchpad("term"));

    // Hidden sentinel parks without confusing lookup.
    try std.testing.expect(!reg.isHidden(s1));
    reg.workspace[s1] = HIDDEN_WS;
    try std.testing.expect(reg.isHidden(s1));
    try std.testing.expectEqual(@as(?u16, s1), reg.findByScratchpad("term"));

    // Remove clears the scratchpad tag.
    _ = reg.remove(1);
    try std.testing.expect(reg.findByScratchpad("term") == null);
}

test "scratchpad — truncates long names" {
    var reg = Node{};
    defer reg.deinitIndex(std.testing.allocator);
    const s = reg.addTerminal(std.testing.allocator, 1, 0, null).?;
    const too_long = "abcdefghijklmnopqrstuvwxyz";
    reg.setScratchpad(s, too_long);
    // 15-char truncation (16 bytes w/ null).
    try std.testing.expectEqual(@as(u8, max_scratchpad_name - 1), reg.scratchpad_name_len[s]);
    try std.testing.expect(reg.findByScratchpad(too_long[0 .. max_scratchpad_name - 1]) != null);
}

test "urgent — per-ws count stays coherent under mark/clear/move/remove" {
    var reg = Node{};
    defer reg.deinitIndex(std.testing.allocator);
    const a = reg.addTerminal(std.testing.allocator, 1, 3, null).?;
    const b = reg.addTerminal(std.testing.allocator, 2, 3, null).?;
    const c = reg.addTerminal(std.testing.allocator, 3, 5, null).?;
    try std.testing.expect(!reg.anyUrgentOnWorkspace(3));
    try std.testing.expect(!reg.anyUrgentOnWorkspace(5));

    // markUrgent: per-ws counter tracks transitions only.
    try std.testing.expect(reg.markUrgent(a));
    try std.testing.expect(reg.anyUrgentOnWorkspace(3));
    try std.testing.expect(!reg.anyUrgentOnWorkspace(5));
    // Repeat marks return false and don't double-count.
    try std.testing.expect(!reg.markUrgent(a));

    // Second urgent on same workspace — still O(1) answer.
    try std.testing.expect(reg.markUrgent(b));

    // Clear one of two, workspace still urgent because of the other.
    try std.testing.expect(reg.clearUrgent(a));
    try std.testing.expect(reg.anyUrgentOnWorkspace(3));

    // Move the remaining urgent node to a new workspace — both ws
    // counters update in lockstep.
    reg.moveSlotToWorkspace(b, 5);
    try std.testing.expect(!reg.anyUrgentOnWorkspace(3));
    try std.testing.expect(reg.anyUrgentOnWorkspace(5));

    // Removing an urgent node decrements the counter for its ws.
    _ = reg.remove(2);
    try std.testing.expect(!reg.anyUrgentOnWorkspace(5));

    // Non-urgent node on ws=5 — counter was at 0, markUrgent brings
    // it to 1 and flips the predicate.
    try std.testing.expect(reg.markUrgent(c));
    try std.testing.expect(reg.anyUrgentOnWorkspace(5));
}

test "a reused slot does not inherit a dead scratchpad's placement" {
    var reg = Node{};
    defer reg.deinitIndex(std.testing.allocator);
    const s1 = reg.addTerminal(std.testing.allocator, 100, 0, null).?;
    reg.scratch_frac[s1] = .{ 0.1, 0.2, 0.3, 0.4 };
    reg.scratch_frac_set[s1] = true;
    try std.testing.expect(reg.remove(100));
    try std.testing.expect(!reg.scratch_frac_set[s1]);

    // Set again and reuse the slot without a remove in between going through.
    reg.scratch_frac_set[s1] = true;
    const s2 = reg.addTerminal(std.testing.allocator, 200, 0, null).?;
    try std.testing.expectEqual(s1, s2);
    try std.testing.expect(!reg.scratch_frac_set[s2]);
    try std.testing.expectEqual(@as(f32, 0), reg.scratch_frac[s2][0]);
}
