//! Tiling-layout math for teruwm.
//!
//! Pure-ish geometric transforms on top of the layout engine +
//! node registry. Reads Server.focused_*, Server.nodes,
//! Server.layout_engine, Server.activeOutputDims(), Server.bar
//! (for tiling-area height), Server.wm_config.gap, and
//! Server.arrange_scratch_buf (FBA scratch for per-call Rect
//! allocation).
//!
//! Both arrange paths must use identical gap inset math — drift
//! between them manifests as a visual jump at the end of a drag
//! when the smooth path hands control back to the final arrange.
//! `computeTilingScreen` is the single source of truth.

const std = @import("std");
const teru = @import("teru");
const LayoutEngine = teru.LayoutEngine;
const wlr = @import("wlr.zig");
const Server = @import("Server.zig");
const NodeRegistry = @import("Node.zig");

/// Gap-inset screen rect + per-pane inset accounts.
/// Pre-inset the screen by half-gap so edge gaps match inter-pane gaps:
/// layout divides the inset area, each pane is post-inset another hg
/// per side; result is edge = hg+hg = gap, between panes = hg+hg = gap.
pub fn computeTilingScreen(server: *Server) struct { rect: LayoutEngine.Rect, hg: i32, g: i32 } {
    const dims = server.activeOutputDims();
    const w: u16 = @intCast(dims.w);
    const full_h: u32 = dims.h;
    // Single bar-null check covers both the tiling-area height deduction
    // and the top-bar Y offset. Cheap, but this runs on every resize and
    // border drag — no reason to unwrap the optional twice.
    var bar_h: u32 = 0;
    var bar_y_offset: i32 = 0;
    if (server.bar) |b| {
        bar_h = b.totalHeight();
        bar_y_offset = @intCast(b.tilingOffsetY());
    }
    const h: u16 = @intCast(@max(1, full_h - bar_h));

    const g: i32 = @intCast(server.wm_config.gap);
    const hg: i32 = @divTrunc(g, 2);
    return .{
        .rect = .{
            .x = @intCast(@as(i32, 0) + hg),
            .y = @intCast(bar_y_offset + hg),
            .width = if (w > @as(u16, @intCast(g))) w - @as(u16, @intCast(g)) else w,
            .height = if (h > @as(u16, @intCast(g))) h - @as(u16, @intCast(g)) else h,
        },
        .hg = hg,
        .g = g,
    };
}

/// Recalculate layout for a workspace and apply rects to scene nodes.
/// Terminal panes are resized (grid + PTY); xdg clients get an applyRect
/// that ultimately sends xdg_toplevel_set_size on next commit.
pub fn arrangeWorkspace(server: *Server, ws_index: u8) void {
    const geom = computeTilingScreen(server);
    const hg = geom.hg;
    const g = geom.g;

    var fba = std.heap.FixedBufferAllocator.init(&server.arrange_scratch_buf);
    const rects = server.layout_engine.calculateWith(ws_index, geom.rect, fba.allocator()) catch return;

    const ws = &server.layout_engine.workspaces[ws_index];
    const node_ids = ws.node_ids.items;

    for (node_ids, 0..) |nid, i| {
        if (i >= rects.len) break;
        if (server.nodes.findById(nid)) |slot| {
            // The fullscreen node is pinned to the whole output — never squeeze
            // it into a tile. Squeezing clobbers its geometry and, for players
            // that re-assert fullscreen on resize (VLC), starts a configure ->
            // fullscreen -> configure flicker loop. recomputeVisibility hides
            // every OTHER node while a fullscreen node is up, so the tiled rects
            // computed for them just aren't seen.
            const is_fullscreen_node = if (server.fullscreen_node) |fs| fs == nid else false;
            if (is_fullscreen_node) {
                const d = server.activeOutputDims();
                const fw: u16 = @intCast(d.w);
                const fh: u16 = @intCast(d.h);
                // Idempotent: only (re)configure if it isn't already full-output.
                // applyRect calls wlr_xdg_toplevel_set_size, so re-applying an
                // unchanged size on every re-arrange spams the client with
                // redundant configures — which can disrupt a video player
                // mid-render. enterFullscreen already sized it; this just keeps
                // it from being squeezed into a tile.
                const already = server.nodes.pos_x[slot] == 0 and server.nodes.pos_y[slot] == 0 and
                    server.nodes.width[slot] == fw and server.nodes.height[slot] == fh;
                if (!already) {
                    // applyRect also moves a terminal's scene buffer.
                    server.nodes.applyRect(slot, 0, 0, fw, fh);
                    if (server.nodes.kind[slot] == .terminal) {
                        if (server.terminalPaneById(nid)) |tp| tp.resize(fw, fh);
                    }
                }
                // A fullscreen surface must not keep its tile-geometry
                // border rects — they'd paint lines across the surface
                // (rects are children of the node's own tree, above its
                // pixels). setBorder(_, 0, _) destroys them.
                server.nodes.setBorder(slot, 0, 0);
                continue;
            }
            const rx = rects[i].x + hg;
            const ry = rects[i].y + hg;
            const gu16: u16 = @intCast(g);
            const rw: u16 = if (rects[i].width > gu16) rects[i].width - gu16 else rects[i].width;
            const rh: u16 = if (rects[i].height > gu16) rects[i].height - gu16 else rects[i].height;
            // Stores the rect and moves what draws the node (a window's scene
            // tree or a terminal's scene buffer) in one call.
            server.nodes.applyRect(slot, rx, ry, rw, rh);

            if (server.nodes.kind[slot] == .terminal) {
                if (server.terminalPaneById(nid)) |tp| {
                    tp.resize(rw, rh);
                    // Force repaint so smart-border state (count change,
                    // solo ↔ shared) gets reflected even when the rect
                    // didn't change. Full-grid dirty is intentional —
                    // the border colour applies to every row's edge.
                    tp.pane.grid.markAllDirty();
                }
            } else if (server.nodes.kind[slot] == .wayland_surface) {
                // Redraw the scene-rect border frame around wayland +
                // xwayland surfaces. Size tracks the window's current
                // geometry; colour tracks focus.
                //
                // Smart borders: when the workspace has exactly one
                // tiled window, suppress the border entirely — there's
                // no other window to distinguish it from. Counts TILED
                // nodes only (this loop's own list): a shown scratchpad
                // or float sharing the workspace must not frame the lone
                // tiled window (the frame paints above other surfaces).
                const solo = node_ids.len <= 1;
                const bw: u16 = if (solo) 0 else server.wm_config.border_width;
                const focused = isSlotFocused(server, slot);
                const color = if (focused)
                    server.wm_config.border_color_focused
                else
                    server.wm_config.border_color_unfocused;
                server.nodes.setBorder(slot, bw, color);
            }
        }
    }
}

/// True if `slot` corresponds to the currently-focused window (xdg or
/// xwayland). Used by the border-paint path to pick focused vs
/// unfocused colour.
fn isSlotFocused(server: *Server, slot: u16) bool {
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

/// Drag-feedback arrange: reposition + scale scene buffers WITHOUT
/// resizing terminal grids. Used during interactive resize drag for
/// instant visual feedback. The actual grid resize happens on release
/// via arrangeWorkspace.
pub fn arrangeWorkspaceSmooth(server: *Server, ws_index: u8) void {
    const geom = computeTilingScreen(server);
    const hg = geom.hg;
    const g = geom.g;

    var fba = std.heap.FixedBufferAllocator.init(&server.arrange_scratch_buf);
    const rects = server.layout_engine.calculateWith(ws_index, geom.rect, fba.allocator()) catch return;

    const ws = &server.layout_engine.workspaces[ws_index];
    const node_ids = ws.node_ids.items;

    for (node_ids, 0..) |nid, i| {
        if (i >= rects.len) break;
        const slot = server.nodes.findById(nid) orelse continue;

        // Keep the fullscreen node pinned to the whole output here too (a border
        // drag runs this path); mirrors arrangeWorkspace so the two never
        // disagree about the fullscreen window's geometry.
        const is_fullscreen_node = if (server.fullscreen_node) |fs| fs == nid else false;
        var rx: i32 = 0;
        var ry: i32 = 0;
        var rw: u16 = undefined;
        var rh: u16 = undefined;
        if (is_fullscreen_node) {
            const d = server.activeOutputDims();
            rw = @intCast(d.w);
            rh = @intCast(d.h);
        } else {
            rx = rects[i].x + hg;
            ry = rects[i].y + hg;
            const gu16: u16 = @intCast(g);
            rw = if (rects[i].width > gu16) rects[i].width - gu16 else rects[i].width;
            rh = if (rects[i].height > gu16) rects[i].height - gu16 else rects[i].height;
        }

        if (server.nodes.kind[slot] == .terminal) {
            // applyRect stores the rect and moves the pane's scene buffer
            // with it (a terminal has no client to configure). The grid keeps
            // its size until arrangeWorkspace runs on release; until then the
            // buffer is only scaled.
            server.nodes.applyRect(slot, rx, ry, rw, rh);
            if (server.terminalPaneById(nid)) |tp| {
                wlr.wlr_scene_buffer_set_dest_size(tp.scene_buffer, rw, rh);
            }
        } else {
            // Wayland windows: registry only during the drag. Their scene tree
            // and client size follow on release, when arrangeWorkspace runs
            // applyRect.
            server.nodes.pos_x[slot] = rx;
            server.nodes.pos_y[slot] = ry;
            server.nodes.width[slot] = rw;
            server.nodes.height[slot] = rh;
        }
    }
}

/// Un-float the focused node if currently floating. Reverses a
/// previous float toggle.
///
/// Resolves the target via the focused window (any focus authority,
/// including xwayland) rather than
/// layout_engine.getActiveNodeId (which iterates tiled nodes only) —
/// the focused node may be floating, and sinking it is exactly what
/// the caller wants. Before this fix the action silently no-op'd on
/// the very case it exists to handle.
pub fn sinkFocused(server: *Server) void {
    const nid: u64 = server.focusedNodeId() orelse return;
    const slot = server.nodes.findById(nid) orelse return;
    if (!server.nodes.floating[slot]) return;
    server.nodes.floating[slot] = false;
    server.layout_engine.workspaces[server.layout_engine.active_workspace].addNode(server.zig_allocator, nid) catch {};
    arrangeWorkspace(server, server.layout_engine.active_workspace);
}

/// Take a tiled node out of the tiling and mark it floating. Returns false
/// when it was floating already.
///
/// The node is dropped from every workspace's tiling list, not only the
/// active one's. A scratchpad that was sunk into the tiling (Mod+S) is hidden
/// and summoned by moving its registry workspace alone, so the list that
/// still named it kept an empty tile for a pane that was parked or shown as a
/// float somewhere else. Each workspace that held it is arranged again, and
/// the tile border frame is destroyed: outside the list no arrange pass would
/// ever touch it again.
pub fn leaveTiling(server: *Server, slot: u16) bool {
    if (server.nodes.kind[slot] == .empty) return false;
    if (server.nodes.floating[slot]) return false;
    const nid = server.nodes.node_id[slot];
    server.nodes.floating[slot] = true;
    server.nodes.setBorder(slot, 0, 0);
    for (&server.layout_engine.workspaces, 0..) |*ws, i| {
        if (std.mem.indexOfScalar(u64, ws.node_ids.items, nid) == null) continue;
        ws.removeNode(nid);
        arrangeWorkspace(server, @intCast(i));
    }
    return true;
}

/// Sink every floating node on the active workspace back into tiling.
/// Skips scratchpads (they live outside the tiled node list).
pub fn sinkAllOnActiveWorkspace(server: *Server) void {
    const ws_index = server.layout_engine.active_workspace;
    var changed = false;
    for (0..NodeRegistry.max_nodes) |i| {
        if (server.nodes.kind[i] == .empty) continue;
        if (server.nodes.workspace[i] != ws_index) continue;
        if (!server.nodes.floating[i]) continue;
        const nid = server.nodes.node_id[i];
        server.nodes.floating[i] = false;
        server.layout_engine.workspaces[ws_index].addNode(server.zig_allocator, nid) catch continue;
        changed = true;
    }
    if (changed) arrangeWorkspace(server, ws_index);
}
