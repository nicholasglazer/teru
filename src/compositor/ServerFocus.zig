//! Focus state transitions for teruwm.
//!
//! Every focus change — click-to-focus, keybind traversal, MCP
//! focus_window, workspace switch — funnels through one of these.
//! They preserve two load-bearing invariants:
//!
//!   1. focused_terminal XOR focused_view — never both non-null.
//!      Pre-v0.4.27 a click path forwarded keyboard focus but left
//!      the XOR violated; Win+X / Win+S then acted on the wrong
//!      window.
//!
//!   2. keyboard_notify_enter target = deepest subsurface under the
//!      cursor that shares the focused client. Without that, GTK /
//!      Chromium dispatch JS-level click events but leave
//!      document.activeElement on <body> — typing has nowhere to go.
//!      This was the "can't interact with chrome" bug from v0.4.26.
//!
//! Functions take *Server directly (Zig 0.16 split pattern).

const std = @import("std");
const wlr = @import("wlr.zig");
const Server = @import("Server.zig");
const XdgView = @import("XdgView.zig");
const NodeRegistry = @import("Node.zig");

/// Focus an xdg view — activate its toplevel, route keyboard focus.
///
/// Picks the keyboard-enter target carefully: prefer the leaf
/// subsurface the pointer last entered if it belongs to this view's
/// client, else fall back to the toplevel root. Passes live pressed-
/// keycodes + modifiers so mid-chord focus changes don't drop the
/// held modifier (IMEs + browsers both care).
///
/// No explicit wl_display_flush_clients — the event loop flushes on
/// its next iteration. Racing the activation configure here
/// interleaved button + configure + enter in the same client batch;
/// clients ack'd configure first and by the time they handled the
/// press the release was already in the next batch, so the click
/// dispatcher dropped it.
/// Deactivate a surface parked by the scratchpad path, unless focus is landing
/// right back on it. Parking exists so a transient overlay doesn't tell a
/// fullscreen game it lost the active window; once focus genuinely moves
/// elsewhere the client does need to hear it, so flush here.
pub fn flushParkedXwayland(server: *Server, keep: ?*wlr.wlr_xwayland_surface) void {
    const parked = server.parked_xwayland orelse return;
    server.parked_xwayland = null;
    if (keep) |k| if (k == parked) return;
    wlr.wlr_xwayland_surface_activate(parked, false);
}

pub fn focusView(server: *Server, view: *XdgView) void {
    // Deactivate the previous focused view if different.
    if (server.focused_view) |prev| {
        if (prev != view) {
            _ = wlr.wlr_xdg_toplevel_set_activated(prev.toplevel, false);
            if (prev.ftl_handle) |h| {
                wlr.wlr_foreign_toplevel_handle_v1_set_activated(h, false);
            }
        }
    }

    flushParkedXwayland(server, null);
    _ = wlr.wlr_xdg_toplevel_set_activated(view.toplevel, true);
    if (view.ftl_handle) |h| wlr.wlr_foreign_toplevel_handle_v1_set_activated(h, true);
    const was_focused = (server.focused_view == view and server.focused_terminal == null);
    // Deactivate any xwayland view that previously held focus.
    if (server.focused_xwayland) |prev_xw| wlr.wlr_xwayland_surface_activate(prev_xw, false);
    server.focused_xwayland = null;
    server.focused_view = view;
    server.focused_terminal = null;
    refreshAllBorders(server);
    raiseIfFloating(server, view.node_id);
    // Repaint terminal cursors too: focusView nulls focused_terminal, so any
    // terminal that held focus (solid cursor) must drop to hollow. Without this,
    // focusing an XDG client (e.g. Vivaldi) left the prior terminal showing a
    // stale solid cursor — and cycling back made two panes look focused at once.
    // (focusXwaylandSurface already does this for the X11 path.)
    for (server.terminal_panes) |maybe_tp| {
        if (maybe_tp) |tp| tp.repaintBorderOnly();
    }
    if (!was_focused) {
        std.log.scoped(.compositor).debug("focusView ran node={d} focused_terminal->null", .{view.node_id});
    }

    // Clear urgency on focus gain + emit focus_changed.
    if (server.nodes.findByToplevel(view.toplevel)) |slot| {
        _ = server.nodes.clearUrgent(slot);
        server.emitMcpEventKind("focus_changed", ",\"node_id\":{d}", .{server.nodes.node_id[slot]});
    }

    const root_surface = wlr.miozu_xdg_surface_surface(
        wlr.miozu_xdg_toplevel_base(view.toplevel) orelse return,
    ) orelse return;

    // Leaf-if-same-client else root. Read the leaf from the seat's pointer
    // focus (wlroots keeps it valid and auto-nulls it on surface destroy)
    // rather than our own latched `last_pointer_surface` raw pointer, which
    // dangles when the surface under the cursor was a popup/subsurface that got
    // destroyed — e.g. Thunar's right-click menu before its Properties dialog
    // maps. Dereferencing that stale pointer in miozu_surfaces_same_client →
    // wl_resource_get_client(<freed>) crashed teruwm (SIGSEGV; coredump 177443).
    const leaf_opt = wlr.miozu_seat_pointer_focused_surface(server.seat);
    const target: *wlr.wlr_surface = blk: {
        if (leaf_opt) |leaf| {
            if (wlr.miozu_surfaces_same_client(leaf, root_surface) != 0) {
                break :blk leaf;
            }
        }
        break :blk root_surface;
    };

    const kb_opt = wlr.miozu_seat_get_keyboard(server.seat);
    const modifiers: ?*anyopaque = if (kb_opt) |kb| wlr.miozu_keyboard_modifiers_ptr(kb) else null;
    const keycodes: ?[*]const u32 = if (kb_opt) |kb| wlr.miozu_keyboard_keycodes(kb) else null;
    const num_keycodes: usize = if (kb_opt) |kb| wlr.miozu_keyboard_num_keycodes(kb) else 0;
    wlr.wlr_seat_keyboard_notify_enter(server.seat, target, keycodes, num_keycodes, modifiers);
    std.log.scoped(.compositor).debug(
        "keyboard_notify_enter target={x} (root={x} leaf={?x})",
        .{ @intFromPtr(target), @intFromPtr(root_surface), if (leaf_opt) |l| @intFromPtr(l) else null },
    );

    if (server.bar) |b| _ = b.render(server);
}

/// Null every Server pointer that references `node_id`. Call BEFORE
/// freeing the pane / view — a reentrant render or any code that
/// dereferences focused_terminal / focused_view touches freed memory
/// otherwise. `last_pointer_surface` is handled by View unmap /
/// destroy handlers since it's keyed on wlr_surface, not node_id.
pub fn clearFocusRefs(server: *Server, node_id: u64) void {
    // If the node being removed is the fullscreen one, drop fullscreen first.
    // Otherwise fullscreen_node dangles on a freed id: recomputeVisibility's
    // override (`visible = node_id == fullscreen_node`) then matches NOTHING, so
    // every surviving window is hidden and the bars stay disabled — a black
    // screen after closing a fullscreen window (until something else happens to
    // call exitFullscreen). exitFullscreen restores the bars + normal visibility;
    // the close path's own re-arrange (after this node is removed) settles the
    // survivors. Safe here: clearFocusRefs runs before the node/scene is torn
    // down, so the one extra arrange/visibility pass touches a still-valid node.
    if (server.fullscreen_node) |fs| {
        if (fs == node_id) server.exitFullscreen();
    }
    if (server.focused_terminal) |tp| {
        if (tp.node_id == node_id) server.focused_terminal = null;
    }
    if (server.focused_view) |view| {
        if (view.node_id == node_id) server.focused_view = null;
    }
    if (server.grab_node_id) |id| if (id == node_id) {
        server.grab_node_id = null;
        server.cursor_mode = .normal;
    };
    // The drag-select pointer is the fourth pane reference, and the only one
    // button-up clears — so a pane that exits (shell quit, or an MCP agent
    // closing it) WHILE a drag is held leaves drag_terminal dangling, and
    // tickDragAutoScroll / terminalMouseMotion deref it at vsync / motion
    // rate → freed-pointer crash. Clear it on every close path (both route
    // through clearFocusRefs).
    if (server.drag_terminal) |d| if (d.node_id == node_id) {
        server.drag_terminal = null;
        // Clear the routing flag with it. A pane closed mid-drag would
        // otherwise leave it set, and the NEXT press on any pane would be
        // treated as app-owned — reporting to a program that never saw a
        // press, and silently disabling drag-select.
        server.drag_reports_to_app = false;
    };
}

/// Reconcile focused_terminal/focused_view with the layout engine's
/// active node. Called after workspace switches, close, move, restore.
/// Cycle focus across every node on the current workspace — both
/// tiled and floating. Workspace.focusNext/Prev alone iterates only
/// Workspace.node_ids (tiled), so floating windows were invisible to
/// Win+J/K. This walker builds a ring out of the tiled list followed by
/// every floating node whose workspace matches, finds the currently
/// focused id in that ring, and advances to the neighbour. When the
/// target is tiled, we sync Workspace.active_index so subsequent layout
/// operations (swap, promote, resize) operate on the right slot.
pub fn cycleFocusAll(server: *Server, forward: bool) void {
    const ws_index = server.layout_engine.active_workspace;
    const ws = &server.layout_engine.workspaces[ws_index];

    // Ring: tiled first (preserves layout order), then floating.
    var ring: [NodeRegistry.max_nodes]u64 = undefined;
    var count: usize = 0;
    for (ws.node_ids.items) |nid| {
        if (count >= ring.len) break;
        ring[count] = nid;
        count += 1;
    }
    // Append floating nodes on this workspace. Node storage is SoA so
    // a single pass over max_nodes is cheap.
    for (0..NodeRegistry.max_nodes) |i| {
        if (count >= ring.len) break;
        if (server.nodes.kind[i] == .empty) continue;
        if (server.nodes.workspace[i] != ws_index) continue;
        if (!server.nodes.floating[i]) continue;
        ring[count] = server.nodes.node_id[i];
        count += 1;
    }
    if (count == 0) return;

    // Current focus id — prefer xdg view (may be floating), then
    // terminal. Falls back to the tiled active_index so the first
    // press still has a sensible anchor even if nothing was focused.
    const current_id: u64 = blk: {
        if (server.focused_view) |v| break :blk v.node_id;
        if (server.focused_terminal) |tp| break :blk tp.node_id;
        if (ws.getActiveNodeId()) |nid| break :blk nid;
        break :blk 0;
    };

    var idx: usize = 0;
    for (ring[0..count], 0..) |nid, i| {
        if (nid == current_id) {
            idx = i;
            break;
        }
    }
    const next_idx = if (forward)
        (idx + 1) % count
    else if (idx == 0) count - 1 else idx - 1;
    const target_nid = ring[next_idx];

    // Normalize Workspace focus to the target (A1). setFocus sets active_node
    // = target and syncs active_index when tiled; for a FLOATING target it
    // records active_node = target (the old code left active_node stale here,
    // so a later updateFocusedTerminal after a workspace switch could bounce
    // focus back to the previous tiled pane).
    ws.setFocus(target_nid);

    // Dispatch by actual target id, NOT by workspace.active_index.
    // A floating terminal isn't in ws.node_ids so
    // updateFocusedTerminal (which reads active_index) would bounce
    // focus back to the last-tiled pane and Win+J/K would appear to
    // skip the float entirely. Resolve the TerminalPane*/XdgView*/
    // xwayland_surface* directly from the Node slot instead.
    if (server.nodes.findById(target_nid)) |slot| {
        switch (server.nodes.kind[slot]) {
            .terminal => {
                for (server.terminal_panes) |maybe_tp| {
                    if (maybe_tp) |tp| {
                        if (tp.node_id == target_nid) {
                            if (server.focused_view) |prev| {
                                _ = wlr.wlr_xdg_toplevel_set_activated(prev.toplevel, false);
                            }
                            if (server.focused_xwayland) |prev_xw| {
                                wlr.wlr_xwayland_surface_activate(prev_xw, false);
                            }
                            server.focused_terminal = tp;
                            server.focused_view = null;
                            server.focused_xwayland = null;
                            // Repaint ALL terminal cursors, not just the
                            // immediately-previous one: if focus passed through
                            // a Wayland client, focused_terminal was nulled, so a
                            // terminal focused before that would keep a stale
                            // solid cursor (two panes looking focused at once).
                            for (server.terminal_panes) |maybe_other| {
                                if (maybe_other) |other| other.repaintBorderOnly();
                            }
                            refreshAllBorders(server);
                            if (server.bar) |b| {
                                b.dirty = true;
                                _ = b.render(server);
                            }
                            break;
                        }
                    }
                }
            },
            .wayland_surface => {
                if (server.nodes.xdg_view[slot]) |opaque_view| {
                    const view: *XdgView = @ptrCast(@alignCast(opaque_view));
                    focusView(server, view);
                } else if (server.nodes.xwayland_surface[slot]) |xw| {
                    focusXwaylandSurface(server, xw);
                }
            },
            .empty => {},
        }
    }
}

/// Recolour every wayland/xwayland border rect based on current focus.
/// Terminals handle their own borders via tp.repaintBorderOnly — this
/// only touches xdg / xwayland slots. Cheap enough to call on every
/// focus flip (N surfaces, no allocations).
pub fn refreshAllBorders(server: *Server) void {
    var i: u16 = 0;
    while (i < NodeRegistry.max_nodes) : (i += 1) {
        if (server.nodes.kind[i] != .wayland_surface) continue;
        var focused = false;
        if (server.focused_view) |view| {
            if (server.nodes.xdg_view[i]) |opaque_view| {
                if (@intFromPtr(view) == @intFromPtr(opaque_view)) focused = true;
            }
        }
        if (server.focused_xwayland) |xw| {
            if (server.nodes.xwayland_surface[i]) |slot_xw| {
                if (@intFromPtr(xw) == @intFromPtr(slot_xw)) focused = true;
            }
        }
        const color = if (focused)
            server.wm_config.border_color_focused
        else
            server.wm_config.border_color_unfocused;
        server.nodes.setBorderColor(i, color);
    }
}

/// Node id of the focused window across ALL THREE focus authorities:
/// terminal pane, xdg view, or xwayland surface. Action handlers must
/// resolve their target through this instead of reading
/// focused_terminal/focused_view directly — the xwayland arm is the one
/// every hand-rolled resolver forgot, which made Super+S / Super+F
/// silent no-ops on X11 clients (Steam games). An unmanaged
/// override-redirect surface has no registry slot and resolves to null,
/// so actions correctly stay no-ops for it.
pub fn focusedNodeId(server: *Server) ?u64 {
    if (server.focused_terminal) |tp| return tp.node_id;
    if (server.focused_view) |view| return view.node_id;
    if (server.focused_xwayland) |xw| {
        var i: u16 = 0;
        while (i < NodeRegistry.max_nodes) : (i += 1) {
            if (server.nodes.xwayland_surface[i]) |slot_xw| {
                if (@intFromPtr(xw) == @intFromPtr(slot_xw)) return server.nodes.node_id[i];
            }
        }
    }
    return null;
}

/// Raise a floating window (or scratchpad) to the top of the flat scene
/// root when it gains focus. Tiled windows are deliberately NOT raised:
/// floats must stay above tiled surfaces because click routing
/// (nodeAtPoint) prefers floats — raising a tiled window over a float
/// would make pixels and hitboxes disagree. The scene graph has no
/// layer sub-trees; sibling order under the root is the only z-order
/// there is, so without this a scratchpad shown once stayed above a
/// floating game forever, no matter what the user focused.
pub fn raiseIfFloating(server: *Server, node_id: u64) void {
    const slot = server.nodes.findById(node_id) orelse return;
    const is_scratch = server.nodes.getScratchpad(slot).len != 0;
    if (!server.nodes.floating[slot] and !is_scratch) return;
    raiseNode(server, slot);
}

/// Unconditionally raise a node's scene node to the top of the root.
/// Used by raiseIfFloating and by enterFullscreen (a fullscreen window
/// must beat even floats/scratchpads).
pub fn raiseNode(server: *Server, slot: u16) void {
    if (server.nodes.scene_tree[slot]) |tree| {
        if (wlr.miozu_scene_tree_node(tree)) |node| {
            wlr.wlr_scene_node_raise_to_top(node);
            // Mirror the raise into the X SERVER's stacking. Xwayland
            // delivers pointer input by re-picking against X stacking
            // (DIX XYToWindow), not by which wl_surface we entered — and
            // wlroots' xwm glues every managed window to the X-stack
            // bottom at MapNotify. Without this mirror a window can
            // render on top while Xwayland hands its clicks to the X
            // window underneath. Gated on `enabled`: exitFullscreen
            // re-asserts ALL floats including hidden ones, and a hidden
            // window restacked X-top would be an invisible click-steal.
            if (server.nodes.xwayland_surface[slot]) |xw| {
                if (wlr.miozu_scene_node_enabled(node)) {
                    wlr.wlr_xwayland_surface_restack(xw, null, wlr.XCB_STACK_MODE_ABOVE);
                }
            }
            return;
        }
    }
    if (server.nodes.kind[slot] == .terminal) {
        if (server.terminalPaneById(server.nodes.node_id[slot])) |tp| tp.raiseToTop();
    }
}

/// Re-assert the float/scratchpad stratum above tiled surfaces — in the
/// scene AND (via the raiseNode mirror) in X stacking. Needed after any
/// operation that puts a tiled surface on top of the stack: map appends
/// the new tree at the scene top and its X restack raises it X-top, both
/// of which would otherwise leave an overlapping float visually or
/// click-wise buried.
pub fn reassertFloatStratum(server: *Server) void {
    var i: u16 = 0;
    while (i < NodeRegistry.max_nodes) : (i += 1) {
        if (server.nodes.kind[i] == .empty) continue;
        if (server.nodes.floating[i] or server.nodes.getScratchpad(i).len != 0) {
            raiseNode(server, i);
        }
    }
}

/// Mirror the scene's z-order of the VISIBLE managed Xwayland windows into
/// X stacking, and put them above every hidden X window.
///
/// raiseNode mirrors raises, but a raise is not the only thing that changes
/// what is on top: a workspace switch does too, without raising anything.
/// Tiled windows are never raised on focus, so a tiled X window kept
/// whatever X position it had when its workspace was last shown — and a
/// window mapped or fullscreened on another workspace since then sits above
/// it in X, hidden in the scene but covering the same root coordinates.
/// Xwayland then delivers every click on the visible window to the hidden
/// one (seen live: a tiled window dead to the mouse under a hidden
/// fullscreen game).
///
/// Walks the root's children bottom to top to collect the enabled, managed
/// X windows in scene order, then restacks them from the top down: the
/// topmost ABOVE everything managed, each lower one directly BELOW the one
/// above it. The visible windows come out in exactly their scene order,
/// above every hidden one; hidden windows are left alone. Called after
/// every pass that recomputes which nodes are visible.
///
/// Top-down and anchored on a sibling, not "raise each one in turn": when
/// the order is already right (most calls — any fullscreen toggle or node
/// move re-runs this) every request is a no-op in the X server. Raising
/// each window in turn put the LOWER window on top for a moment on every
/// call, which the clients saw as a ConfigureNotify each plus a
/// Leave/Enter pair on whichever of them was under the pointer.
pub fn syncXStacking(server: *Server) void {
    // Scene node → X surface for every registered X window. No X windows
    // (the common case) costs one pass over the live slots and no walk.
    var nodes: [NodeRegistry.max_nodes]*wlr.wlr_scene_node = undefined;
    var surfaces: [NodeRegistry.max_nodes]*wlr.wlr_xwayland_surface = undefined;
    var count: usize = 0;
    var it = server.nodes.by_id.valueIterator();
    while (it.next()) |slot_ptr| {
        const slot = slot_ptr.*;
        const xw = server.nodes.xwayland_surface[slot] orelse continue;
        const tree = server.nodes.scene_tree[slot] orelse continue;
        const node = wlr.miozu_scene_tree_node(tree) orelse continue;
        if (count >= nodes.len) break;
        nodes[count] = node;
        surfaces[count] = xw;
        count += 1;
    }
    if (count == 0) return;

    // The visible ones, bottom to top. Nothing in this loop touches the
    // scene, so the sibling walk cannot step onto a freed node.
    var ordered: [NodeRegistry.max_nodes]*wlr.wlr_xwayland_surface = undefined;
    var visible: usize = 0;
    const root = wlr.miozu_scene_tree(server.scene) orelse return;
    var child = wlr.miozu_scene_tree_first_child(root);
    while (child) |node| : (child = wlr.miozu_scene_node_next_sibling(node)) {
        if (!wlr.miozu_scene_node_enabled(node)) continue;
        const xw = for (nodes[0..count], surfaces[0..count]) |n, s| {
            if (n == node) break s;
        } else continue;
        // Registered X windows are managed, but the override-redirect flag
        // can flip on a live window and wlroots asserts on restacking one.
        if (wlr.miozu_xwayland_surface_override_redirect(xw)) continue;
        // No miozu_surface_is_live gate here, on purpose. That predicate
        // needs wlr_surface.mapped, which is not what keeps a slot alive: a
        // slot lives from associate to dissociate, while wlroots maps the
        // surface on its first commit AFTER the association, which an idle
        // client may not send for a long time. It has been seen false, with
        // a live resource, on a window coming back from a hidden workspace,
        // and gating on it intermittently skipped exactly the window that
        // had just become visible. Stacking is a property of the X window,
        // which exists for as long as the slot.
        if (visible >= ordered.len) break;
        ordered[visible] = xw;
        visible += 1;
    }
    if (visible == 0) return;

    // Topmost first: with a null sibling wlroots restacks ABOVE its own
    // topmost managed window (so an open override-redirect menu stays on
    // top) and does nothing at all when the window already is that one.
    var i: usize = visible - 1;
    wlr.wlr_xwayland_surface_restack(ordered[i], null, wlr.XCB_STACK_MODE_ABOVE);
    // Then each lower window directly below its upper neighbour. The X
    // server drops a restack that would not move the window.
    while (i > 0) : (i -= 1) {
        wlr.wlr_xwayland_surface_restack(ordered[i - 1], ordered[i], wlr.XCB_STACK_MODE_BELOW);
    }
}

/// Focus an XWayland surface: activate it, and route the seat keyboard
/// focus to its wlr_surface so typed keys actually reach the X11 client.
/// Without this, Emacs / Steam / GIMP under XWayland could be clicked
/// but never received key events — Spacemacs "SPC SPC" just sat there
/// because the seat had no keyboard-focused surface.
pub fn focusXwaylandSurface(server: *Server, xw: *wlr.wlr_xwayland_surface) void {
    const target = wlr.miozu_xwayland_surface_surface(xw) orelse return;

    // Focus is moving for real now: settle any deferred deactivation, unless we
    // are returning to the very surface that was parked (the common case — the
    // scratchpad closing and handing focus back to the game).
    flushParkedXwayland(server, xw);

    // Deactivate prior XDG toplevel, if any — same XOR invariant the
    // XdgView path preserves.
    if (server.focused_view) |prev| {
        _ = wlr.wlr_xdg_toplevel_set_activated(prev.toplevel, false);
    }
    wlr.wlr_xwayland_surface_activate(xw, true);
    // XOR invariant: only one of the three focus pointers is set.
    if (server.focused_xwayland) |prev_xw| {
        if (prev_xw != xw) wlr.wlr_xwayland_surface_activate(prev_xw, false);
    }
    server.focused_xwayland = xw;
    server.focused_view = null;
    server.focused_terminal = null;
    refreshAllBorders(server);
    if (focusedNodeId(server)) |nid| raiseIfFloating(server, nid);

    const kb_opt = wlr.miozu_seat_get_keyboard(server.seat);
    const modifiers: ?*anyopaque = if (kb_opt) |kb| wlr.miozu_keyboard_modifiers_ptr(kb) else null;
    const keycodes: ?[*]const u32 = if (kb_opt) |kb| wlr.miozu_keyboard_keycodes(kb) else null;
    const num_keycodes: usize = if (kb_opt) |kb| wlr.miozu_keyboard_num_keycodes(kb) else 0;
    wlr.wlr_seat_keyboard_notify_enter(server.seat, target, keycodes, num_keycodes, modifiers);

    for (server.terminal_panes) |maybe_tp| {
        if (maybe_tp) |tp| tp.repaintBorderOnly();
    }
    if (server.bar) |b| _ = b.render(server);
}

/// True when the node in `slot` is composited on some output right now.
/// HIDDEN_WS (parked scratchpad) is never visible. The zero-output
/// fallback mirrors focusWorkspace's legacy path: visibility follows
/// active_workspace directly.
fn nodeVisibleAnywhere(server: *Server, slot: u16) bool {
    const ws = server.nodes.workspace[slot];
    if (ws == NodeRegistry.HIDDEN_WS) return false;
    if (server.outputs.items.len == 0) return ws == server.layout_engine.active_workspace;
    return server.outputShowing(ws) != null;
}

/// Clear the seat's keyboard focus iff it currently rests on `root`'s
/// client. The enter target may have been a leaf subsurface of the same
/// client (focusView picks leaf-if-same-client), so compare by client,
/// not by surface identity. Without this, scene-disabling a window
/// changes nothing about input: ServerInput's fall-through delivers
/// every non-keybind key via wlr_seat_keyboard_notify_key to whatever
/// surface the seat last entered — i.e. the hidden window.
fn clearSeatKeyboardIfClient(server: *Server, root: ?*wlr.wlr_surface) void {
    const focused = wlr.miozu_seat_keyboard_focused_surface(server.seat) orelse return;
    const r = root orelse return;
    if (wlr.miozu_surfaces_same_client(focused, r) != 0) {
        wlr.wlr_seat_keyboard_notify_clear_focus(server.seat);
    }
}

/// Drop external-client focus (xdg or xwayland) when the focused window is
/// no longer visible on ANY output — its workspace was switched away, or it
/// was moved to a workspace nothing shows. Returns true if a ref was dropped.
///
/// The gate is visibility, not workspace equality: a window showing on
/// another output keeps focus (matches moveNodeToWorkspace's outputShowing
/// guard for terminals), and a float on the newly-active workspace keeps
/// focus (floats aren't in ws.node_ids, so a floating-only workspace reaches
/// the empty branch below while its float is plainly visible).
///
/// Dropping is the full unfocus, not a bare pointer null: deactivate the
/// client (xdg activated-state configure / xwm X-input-focus) AND clear the
/// seat keyboard focus. The seat part matters most — with no terminal
/// focused there is no PTY short-circuit, so a stale seat focus silently
/// feeds every keystroke typed on the "empty" workspace to the hidden
/// client (the Overwatch-title-on-ws3 bug was the visible half of that).
///
/// Keep-on-miss: a focus holder with no registry slot (modal focused
/// outside the addSurface guard, registry-full map) has unknown
/// visibility — keep it. Those are transient; their unmap/destroy
/// handlers null the refs.
pub fn dropInvisibleExternalFocus(server: *Server) bool {
    var dropped = false;

    if (server.focused_view) |view| {
        if (server.nodes.findById(view.node_id)) |slot| {
            if (!nodeVisibleAnywhere(server, slot)) {
                _ = wlr.wlr_xdg_toplevel_set_activated(view.toplevel, false);
                if (view.ftl_handle) |h| {
                    wlr.wlr_foreign_toplevel_handle_v1_set_activated(h, false);
                }
                server.focused_view = null;
                const root: ?*wlr.wlr_surface = if (wlr.miozu_xdg_toplevel_base(view.toplevel)) |base|
                    wlr.miozu_xdg_surface_surface(base)
                else
                    null;
                clearSeatKeyboardIfClient(server, root);
                dropped = true;
            }
        }
    }

    if (server.focused_xwayland) |xw| {
        // wlr_xwayland_surface carries no node_id — reverse registry scan
        // (same as focusedNodeId).
        const slot: ?u16 = blk: {
            var i: u16 = 0;
            while (i < NodeRegistry.max_nodes) : (i += 1) {
                if (server.nodes.xwayland_surface[i]) |slot_xw| {
                    if (@intFromPtr(xw) == @intFromPtr(slot_xw)) break :blk i;
                }
            }
            break :blk null;
        };
        if (slot) |s| {
            if (!nodeVisibleAnywhere(server, s)) {
                wlr.wlr_xwayland_surface_activate(xw, false);
                server.focused_xwayland = null;
                clearSeatKeyboardIfClient(server, wlr.miozu_xwayland_surface_surface(xw));
                dropped = true;
            }
        }
    }

    if (dropped) {
        refreshAllBorders(server);
        for (server.terminal_panes) |maybe_tp| {
            if (maybe_tp) |tp| tp.repaintBorderOnly();
        }
        if (server.bar) |b| _ = b.render(server);
    }
    return dropped;
}

/// Focus the first float on `ws_index` — the empty-branch fallback when
/// nothing holds focus. Floats aren't in ws.node_ids, so a floating-only
/// workspace has no active node to reconcile to; entering it should still
/// focus something (dwm semantics). Previously a map-time-focused float
/// kept focus only via the preserved stale pointer, and a floating
/// TERMINAL lost focus entirely (focused_terminal was cleared with no
/// re-pick). Records the choice via ws.setFocus so the next reconcile
/// takes the non-empty path directly.
fn focusFallbackFloat(server: *Server, ws_index: u8) void {
    var i: u16 = 0;
    while (i < NodeRegistry.max_nodes) : (i += 1) {
        if (server.nodes.kind[i] == .empty) continue;
        if (server.nodes.workspace[i] != ws_index) continue;
        if (!server.nodes.floating[i]) continue;
        const nid = server.nodes.node_id[i];
        server.layout_engine.workspaces[ws_index].setFocus(nid);
        switch (server.nodes.kind[i]) {
            .terminal => {
                if (server.terminalPaneById(nid)) |tp| {
                    server.focused_terminal = tp;
                    refreshAllBorders(server);
                    raiseIfFloating(server, nid);
                    for (server.terminal_panes) |maybe_tp| {
                        if (maybe_tp) |t| t.repaintBorderOnly();
                    }
                    if (server.bar) |b| _ = b.render(server);
                }
            },
            .wayland_surface => {
                if (server.nodes.xdg_view[i]) |opaque_view| {
                    const view: *XdgView = @ptrCast(@alignCast(opaque_view));
                    focusView(server, view);
                } else if (server.nodes.xwayland_surface[i]) |xw| {
                    focusXwaylandSurface(server, xw);
                }
            },
            .empty => {},
        }
        return;
    }
}

pub fn updateFocusedTerminal(server: *Server) void {
    const ws = server.layout_engine.getActiveWorkspace();
    const active_id = ws.active_node orelse ws.getActiveNodeId() orelse {
        // No tiled/active node on this workspace. Three duties:
        //
        //  1. Clear focused_terminal so the bar stops showing the PREVIOUS
        //     workspace's terminal title (the "old title lingers on an empty
        //     workspace" bug, first fixed for terminals only).
        //  2. Drop external focus (xdg/xwayland) IF its window is invisible —
        //     the same bug for external clients ("Overwatch" lingering on an
        //     empty ws3), plus the input half: the seat kept delivering
        //     keystrokes to the hidden client. Visibility-gated so a float on
        //     THIS workspace (floating-only ws — floats aren't in node_ids,
        //     which is why we're in this branch at all) keeps its focus.
        //  3. If nothing holds focus now, adopt a float living here — a
        //     floating-only workspace should focus its float on entry, not
        //     depend on stale pointers surviving the trip.
        if (server.focused_terminal != null) {
            server.focused_terminal = null;
            refreshAllBorders(server);
        }
        _ = dropInvisibleExternalFocus(server);
        if (server.focused_terminal == null and server.focused_view == null and server.focused_xwayland == null) {
            focusFallbackFloat(server, server.layout_engine.active_workspace);
        }
        return;
    };

    var found = false;
    for (server.terminal_panes) |maybe_tp| {
        if (maybe_tp) |tp| {
            if (tp.node_id == active_id) {
                if (server.focused_view) |prev_view| {
                    _ = wlr.wlr_xdg_toplevel_set_activated(prev_view.toplevel, false);
                }
                if (server.focused_xwayland) |prev_xw| {
                    wlr.wlr_xwayland_surface_activate(prev_xw, false);
                }
                server.focused_terminal = tp;
                server.focused_view = null;
                server.focused_xwayland = null;
                refreshAllBorders(server);
                raiseIfFloating(server, tp.node_id);
                found = true;
                break;
            }
        }
    }
    if (!found) {
        // Active node is an XDG view — route through focusView so the
        // Wayland client gets keyboard focus + activated state, and
        // focused_view is kept consistent for Win+X / Win+S.
        server.focused_terminal = null;
        if (server.nodes.findById(active_id)) |slot| {
            if (server.nodes.xdg_view[slot]) |opaque_view| {
                const view: *XdgView = @ptrCast(@alignCast(opaque_view));
                focusView(server, view);
                // Border-only repaint — cells unchanged, only the
                // focus-state colour flipped.
                for (server.terminal_panes) |maybe_tp| {
                    if (maybe_tp) |tp| tp.repaintBorderOnly();
                }
                return;
            } else if (server.nodes.xwayland_surface[slot]) |xw| {
                // X11 clients (Emacs, Steam, ...) have no xdg_view —
                // route through the xwayland path so key events reach
                // the client. Without this the branch fell through with
                // focused_terminal=null and no keyboard enter (e.g.
                // hiding a scratchpad over Emacs left focus nowhere).
                focusXwaylandSurface(server, xw);
                for (server.terminal_panes) |maybe_tp| {
                    if (maybe_tp) |tp| tp.repaintBorderOnly();
                }
                return;
            }
        }
    }

    // Clear urgency for the newly-focused node, if any.
    if (server.nodes.findById(active_id)) |slot| {
        _ = server.nodes.clearUrgent(slot);
    }
    server.emitMcpEventKind("focus_changed", ",\"node_id\":{d}", .{active_id});

    applyFocusOpacity(server);

    // Border repaint — cells haven't changed, only focus-state colour.
    for (server.terminal_panes) |maybe_tp| {
        if (maybe_tp) |tp| tp.repaintBorderOnly();
    }
    if (server.bar) |b| _ = b.render(server);
}

/// Switch the focused output to workspace `target`. Handles the
/// multi-output pull-swap: if another output is showing `target`,
/// it takes the focused output's previous workspace. Fires
/// workspace_switched on the MCP event channel.
pub fn focusWorkspace(server: *Server, target: u8) void {
    if (target >= 10) return;

    // A workspace switch ends fullscreen. enterFullscreen disables BOTH bars
    // (scene nodes off) and recomputeVisibility's fullscreen override hides
    // every non-fullscreen node REGARDLESS of which workspace shows it — so
    // without this, switching away from a fullscreen window (e.g. a browser
    // that requested fullscreen to play a video) stranded the user: the bars
    // stayed gone and the switch had no visible effect (the fullscreen window
    // kept compositing over an otherwise-empty target workspace). The only
    // escape was the fullscreen-toggle keybind. Dropping fullscreen first
    // restores the bars + normal per-workspace visibility, then the switch
    // proceeds. Matches dwm/xmonad: navigating workspaces leaves fullscreen.
    // Placed before the target==current early-returns so re-pressing the
    // current workspace also un-fullscreens (a second escape gesture).
    if (server.fullscreen_node != null) server.exitFullscreen();

    const focused = server.focused_output orelse {
        // No outputs yet — fall back to pre-multi-output path.
        const old = server.layout_engine.active_workspace;
        if (target == old) return;
        server.prev_workspace = old;
        server.layout_engine.switchWorkspace(target);
        server.setWorkspaceVisibility(old, false);
        server.setWorkspaceVisibility(target, true);
        server.arrangeworkspace(target);
        updateFocusedTerminal(server);
        server.maybeFireWorkspaceStartup(target);
        server.emitMcpEventKind("workspace_switched", ",\"from\":{d},\"to\":{d}", .{ old, target });
        if (server.bar) |b| _ = b.render(server);
        server.scheduleRender();
        return;
    };

    const prev = focused.workspace;
    if (target == prev) return;

    // Pull-swap: another output showing `target` takes our prev.
    if (server.outputShowing(target)) |other| {
        if (other != focused) {
            other.prev_workspace = other.workspace;
            other.workspace = prev;
            server.arrangeworkspace(prev);
        }
    }

    focused.prev_workspace = prev;
    focused.workspace = target;
    // Keep legacy active_workspace in sync for unmigrated code
    // (screenshot, bar, etc.).
    server.layout_engine.active_workspace = target;

    server.arrangeworkspace(target);
    server.recomputeVisibility();
    updateFocusedTerminal(server);
    server.maybeFireWorkspaceStartup(target);
    server.prev_workspace = prev;
    server.emitMcpEventKind("workspace_switched", ",\"from\":{d},\"to\":{d}", .{ prev, target });
    if (server.bar) |b| _ = b.render(server);
    server.scheduleRender();
}

/// Cycle focus to the next connected output (keybind action).
pub fn focusNextOutput(server: *Server) void {
    if (server.outputs.items.len < 2) return;
    const cur = server.focused_output orelse return;
    var next_idx: usize = 0;
    for (server.outputs.items, 0..) |o, i| {
        if (o == cur) {
            next_idx = (i + 1) % server.outputs.items.len;
            break;
        }
    }
    const next = server.outputs.items[next_idx];
    const from_ws = cur.workspace;
    const to_ws = next.workspace;
    server.focused_output = next;
    // Active workspace follows focus — legacy helpers read this.
    server.layout_engine.active_workspace = to_ws;
    updateFocusedTerminal(server);
    server.emitMcpEventKind("output_focused", ",\"from_ws\":{d},\"to_ws\":{d}", .{ from_ws, to_ws });
    if (server.bar) |b| _ = b.render(server);
}

/// Move the focused node to the next output's current workspace.
pub fn moveFocusedToNextOutput(server: *Server) void {
    if (server.outputs.items.len < 2) return;
    const cur = server.focused_output orelse return;
    var next_idx: usize = 0;
    for (server.outputs.items, 0..) |o, i| {
        if (o == cur) {
            next_idx = (i + 1) % server.outputs.items.len;
            break;
        }
    }
    const target_ws = server.outputs.items[next_idx].workspace;
    const ws = server.layout_engine.getActiveWorkspace();
    if (ws.getActiveNodeId()) |nid| server.moveNodeToWorkspace(nid, target_ws);
}

/// Apply wm_config.unfocused_opacity to every terminal pane's
/// scene_buffer. 1.0 for the focused pane, unfocused_opacity for the
/// rest. wlroots blends on composite — zero CPU renderer cost.
/// When opacity ≥ 0.999 this is treated as disabled and we force
/// every buffer back to 1.0 in case a prior config change left one
/// faded.
pub fn applyFocusOpacity(server: *Server) void {
    const op = server.wm_config.unfocused_opacity;
    if (op >= 0.999) {
        for (server.terminal_panes) |maybe_tp| {
            if (maybe_tp) |tp| wlr.wlr_scene_buffer_set_opacity(tp.scene_buffer, 1.0);
        }
        return;
    }
    for (server.terminal_panes) |maybe_tp| {
        if (maybe_tp) |tp| {
            const o: f32 = if (tp == server.focused_terminal) 1.0 else op;
            wlr.wlr_scene_buffer_set_opacity(tp.scene_buffer, o);
        }
    }
}
