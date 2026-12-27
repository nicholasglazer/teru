//! Hand-declared wlroots 0.18 + libwayland-server C externs.
//!
//! No @cImport — all types and functions declared manually following
//! Zig 0.16 conventions: callconv(.c), opaque {}, extern struct.
//! Only declares what miozu actually uses.

const std = @import("std");

// ── Opaque types (forward-declared C structs) ──────────────────

pub const wl_display = opaque {};
pub const wl_event_loop = opaque {};
pub const wl_client = opaque {};
pub const wl_resource = opaque {};

pub const wlr_backend = opaque {};
pub const wlr_renderer = opaque {};
pub const wlr_allocator = opaque {};
pub const wlr_session = opaque {};

pub const wlr_scene = opaque {};
pub const wlr_scene_tree = opaque {};
pub const wlr_scene_output = opaque {};
pub const wlr_scene_output_layout = opaque {};
pub const wlr_scene_surface = opaque {};
pub const wlr_scene_buffer = opaque {};
pub const wlr_scene_rect = opaque {};

pub const wlr_output = opaque {};
pub const wlr_output_layout = opaque {};
pub const wlr_output_state = opaque {};

pub const wlr_xdg_shell = opaque {};
pub const wlr_xdg_surface = opaque {};
pub const wlr_xdg_toplevel = opaque {};
pub const wlr_xdg_popup = opaque {};

pub const wlr_box = extern struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
};

pub const wlr_seat = opaque {};
pub const wlr_keyboard = opaque {};
pub const wlr_pointer = opaque {};
pub const wlr_cursor = opaque {};
pub const wlr_xcursor_manager = opaque {};
pub const wlr_input_device = opaque {};

pub const wlr_surface = opaque {};
pub const wlr_compositor = opaque {};
pub const wlr_subcompositor = opaque {};
pub const wlr_data_device_manager = opaque {};

pub const wlr_layer_shell_v1 = opaque {};

pub const xkb_context = opaque {};
pub const xkb_keymap = opaque {};

// ── Wayland linked list (wl_list) ──────────────────────────────

pub const wl_list = extern struct {
    prev: ?*wl_list,
    next: ?*wl_list,
};

// ── Wayland signal/listener ────────────────────────────────────

pub const wl_signal = extern struct {
    listener_list: wl_list,
};

pub const wl_listener = extern struct {
    link: wl_list,
    notify: ?*const fn (*wl_listener, ?*anyopaque) callconv(.c) void,
};

// ── libwayland-server functions ────────────────────────────────

pub extern "wayland-server" fn wl_display_create() callconv(.c) ?*wl_display;
pub extern "wayland-server" fn wl_display_destroy(display: *wl_display) callconv(.c) void;
pub extern "wayland-server" fn wl_display_run(display: *wl_display) callconv(.c) void;
pub extern "wayland-server" fn wl_display_terminate(display: *wl_display) callconv(.c) void;
pub extern "wayland-server" fn wl_display_flush_clients(display: *wl_display) callconv(.c) void;
pub extern "wayland-server" fn wl_display_get_event_loop(display: *wl_display) callconv(.c) ?*wl_event_loop;
pub extern "wayland-server" fn wl_display_add_socket_auto(display: *wl_display) callconv(.c) ?[*:0]const u8;

pub const wl_event_source = opaque {};
pub extern "wayland-server" fn wl_event_loop_add_fd(loop: *wl_event_loop, fd: c_int, mask: u32, func: *const fn (c_int, u32, ?*anyopaque) callconv(.c) c_int, data: ?*anyopaque) callconv(.c) ?*wl_event_source;
// Signal source — delivered through the event loop (signalfd-backed),
// so the callback runs in normal context, not an async signal handler.
pub extern "wayland-server" fn wl_event_loop_add_signal(loop: *wl_event_loop, signal_number: c_int, func: *const fn (c_int, ?*anyopaque) callconv(.c) c_int, data: ?*anyopaque) callconv(.c) ?*wl_event_source;
pub extern "wayland-server" fn wl_event_source_remove(source: *wl_event_source) callconv(.c) c_int;
// Force every Wayland client connection closed and run their destroy
// listeners. Called before wl_display_destroy at shutdown so the
// per-surface/per-client destroy chain runs while Server state is
// still alive — without it, dangling listeners in wlroots' own
// teardown segfaulted the process at Mod+Shift+Q when Emacs was mapped.
pub extern "wayland-server" fn wl_display_destroy_clients(display: *wl_display) callconv(.c) void;
// Timer event source — wl_event_loop_add_timer creates a disarmed timer;
// wl_event_source_timer_update arms it for `ms_delay` from now (0 = disarm).
pub extern "wayland-server" fn wl_event_loop_add_timer(
    loop: *wl_event_loop,
    func: *const fn (?*anyopaque) callconv(.c) c_int,
    data: ?*anyopaque,
) callconv(.c) ?*wl_event_source;
pub extern "wayland-server" fn wl_event_source_timer_update(
    source: *wl_event_source,
    ms_delay: c_int,
) callconv(.c) c_int;
// Idle event source — fires ONCE the next time the event loop goes idle
// (i.e. after the current dispatch fully unwinds), then auto-removes itself.
// Used to defer wlr_scene_node_destroy out of a mid-dispatch close path so a
// buffer's internal signal can't fire against freed pane memory. NOTE: the
// idle func returns void (unlike the timer func's c_int) and the source must
// NOT be wl_event_source_remove'd from inside its own callback.
pub extern "wayland-server" fn wl_event_loop_add_idle(
    loop: *wl_event_loop,
    func: *const fn (?*anyopaque) callconv(.c) void,
    data: ?*anyopaque,
) callconv(.c) ?*wl_event_source;
// libwayland event-mask bits (wayland-server-core.h). Only READABLE is
// passed to wl_event_loop_add_fd; HANGUP/ERROR are never requested but
// epoll always reports them, so fd handlers must test for them.
pub const WL_EVENT_READABLE: u32 = 0x01;
pub const WL_EVENT_WRITABLE: u32 = 0x02;
pub const WL_EVENT_HANGUP: u32 = 0x04;
pub const WL_EVENT_ERROR: u32 = 0x08;

test "WL_EVENT mask bits match the libwayland ABI" {
    // wayland-server-core.h. fd handlers (ptyReadable, execReadable)
    // branch on these — a wrong value silently dead-ends a HANGUP path.
    // This is the v0.6.10 shell-exit blocker frozen as a regression test:
    // the handler tested 0x10 when WL_EVENT_HANGUP is 0x04.
    try std.testing.expectEqual(@as(u32, 0x01), WL_EVENT_READABLE);
    try std.testing.expectEqual(@as(u32, 0x02), WL_EVENT_WRITABLE);
    try std.testing.expectEqual(@as(u32, 0x04), WL_EVENT_HANGUP);
    try std.testing.expectEqual(@as(u32, 0x08), WL_EVENT_ERROR);
}

/// wl_signal_add is static inline in wayland headers — implement in Zig.
/// Inserts listener at the end of the signal's listener list.
pub fn wl_signal_add(signal: *wl_signal, listener: *wl_listener) void {
    wl_list_insert(signal.listener_list.prev orelse &signal.listener_list, &listener.link);
}

pub extern "wayland-server" fn wl_list_insert(list: *wl_list, elm: *wl_list) callconv(.c) void;
pub extern "wayland-server" fn wl_list_remove(elm: *wl_list) callconv(.c) void;

// ── wlroots backend ────────────────────────────────────────────

pub extern "wlroots-0.18" fn wlr_backend_autocreate(event_loop: *wl_event_loop, session_ptr: ?*?*wlr_session) callconv(.c) ?*wlr_backend;
pub extern "wlroots-0.18" fn wlr_backend_start(backend: *wlr_backend) callconv(.c) bool;
pub extern "wlroots-0.18" fn wlr_backend_destroy(backend: *wlr_backend) callconv(.c) void;

// Headless backend: a virtual output that renders the same scene into memory.
// Used by VR station mode — the capture client mirrors it while the physical
// panel is powered off (a disabled real output stops committing, and
// wlr-screencopy then has nothing to copy).
pub extern "wlroots-0.18" fn wlr_headless_backend_create(event_loop: *wl_event_loop) callconv(.c) ?*wlr_backend;
pub extern "wlroots-0.18" fn wlr_headless_add_output(backend: *wlr_backend, width: c_uint, height: c_uint) callconv(.c) ?*wlr_output;

// ── wlroots renderer ──────────────────────────────────────────

pub extern "wlroots-0.18" fn wlr_renderer_autocreate(backend: *wlr_backend) callconv(.c) ?*wlr_renderer;
pub extern "wlroots-0.18" fn wlr_renderer_init_wl_display(renderer: *wlr_renderer, display: *wl_display) callconv(.c) bool;

// ── wlroots allocator ─────────────────────────────────────────

pub extern "wlroots-0.18" fn wlr_allocator_autocreate(backend: *wlr_backend, renderer: *wlr_renderer) callconv(.c) ?*wlr_allocator;

// ── wlroots scene graph ───────────────────────────────────────

pub extern "wlroots-0.18" fn wlr_scene_create() callconv(.c) ?*wlr_scene;
pub extern "wlroots-0.18" fn wlr_scene_output_layout_create(scene: *wlr_scene) callconv(.c) ?*wlr_scene_output_layout;
pub extern "wlroots-0.18" fn wlr_scene_output_create(scene: *wlr_scene, output: *wlr_output) callconv(.c) ?*wlr_scene_output;
pub extern "wlroots-0.18" fn wlr_scene_attach_output_layout(scene: *wlr_scene, layout: *wlr_output_layout) callconv(.c) ?*wlr_scene_output_layout;

// ── wlroots output ────────────────────────────────────────────

pub extern "wlroots-0.18" fn wlr_output_layout_create(display: *wl_display) callconv(.c) ?*wlr_output_layout;
pub extern "wlroots-0.18" fn wlr_output_layout_add_auto(layout: *wlr_output_layout, output: *wlr_output) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_output_layout_add(layout: *wlr_output_layout, output: *wlr_output, lx: c_int, ly: c_int) callconv(.c) ?*anyopaque;
pub extern "wlroots-0.18" fn wlr_output_layout_remove(layout: *wlr_output_layout, output: *wlr_output) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_output_layout_get_box(layout: *wlr_output_layout, reference: ?*wlr_output, box: *wlr_box) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_scene_output_set_position(scene_output: *wlr_scene_output, lx: c_int, ly: c_int) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_output_init_render(output: *wlr_output, allocator: *wlr_allocator, renderer: *wlr_renderer) callconv(.c) bool;
pub extern "wlroots-0.18" fn wlr_output_schedule_frame(output: *wlr_output) callconv(.c) void;

// ── wlroots xdg-shell ─────────────────────────────────────────

pub extern "wlroots-0.18" fn wlr_xdg_shell_create(display: *wl_display, version: u32) callconv(.c) ?*wlr_xdg_shell;

// ── wlroots seat ──────────────────────────────────────────────

pub extern "wlroots-0.18" fn wlr_seat_create(display: *wl_display, name: [*:0]const u8) callconv(.c) ?*wlr_seat;

// ── wlroots compositor + subcompositor + data device ──────────

pub extern "wlroots-0.18" fn wlr_compositor_create(display: *wl_display, version: u32, renderer: *wlr_renderer) callconv(.c) ?*wlr_compositor;
pub extern "wlroots-0.18" fn wlr_subcompositor_create(display: *wl_display) callconv(.c) ?*wlr_subcompositor;
pub extern "wlroots-0.18" fn wlr_data_device_manager_create(display: *wl_display) callconv(.c) ?*wlr_data_device_manager;

// ── zwlr_screencopy_manager_v1 ────────────────────────────────
// Wayland protocol for screen/output capture. wlroots ships the entire
// implementation — one call wires it up and advertises the global.
// Consumers: grim, slurp+grim, wf-recorder, OBS via PipeWire, …

pub const wlr_screencopy_manager_v1 = opaque {};
pub extern "wlroots-0.18" fn wlr_screencopy_manager_v1_create(display: *wl_display) callconv(.c) ?*wlr_screencopy_manager_v1;

// ── xdg_activation_v1 — focus-request / urgency (since v0.4.17) ──

pub const wlr_xdg_activation_v1 = opaque {};
pub const wlr_xdg_activation_v1_request_activate_event = opaque {};
pub extern "wlroots-0.18" fn wlr_xdg_activation_v1_create(display: *wl_display) callconv(.c) ?*wlr_xdg_activation_v1;

// Glue accessors (defined in vendor/miozu-wlr-glue.c)
pub extern "c" fn miozu_xdg_activation_request_activate(a: *wlr_xdg_activation_v1) callconv(.c) *wl_signal;
pub extern "c" fn miozu_xdg_activation_event_surface(e: *wlr_xdg_activation_v1_request_activate_event) callconv(.c) ?*wlr_surface;
pub extern "c" fn miozu_xdg_toplevel_from_surface(s: *wlr_surface) callconv(.c) ?*wlr_xdg_toplevel;

/// True iff the surface resource is still live AND the surface is
/// currently mapped. Guards the pointer-motion path — scene nodes can
/// out-live their underlying surface briefly during unmap→destroy,
/// and wlr_seat_pointer_notify_enter asserts on a freed resource.
pub extern "c" fn miozu_surface_is_live(s: *wlr_surface) callconv(.c) c_int;
pub extern "c" fn miozu_surface_has_resource(s: *wlr_surface) callconv(.c) c_int;

/// True iff both surfaces are alive and belong to the same wl_client.
/// Used by focusView to decide whether the pointer-entered leaf is
/// a safe target for keyboard_notify_enter (vs. stale / cross-client).
pub extern "c" fn miozu_surfaces_same_client(a: *wlr_surface, b: *wlr_surface) callconv(.c) c_int;

/// Currently-pressed keycodes on the seat's active keyboard, used by
/// focusView to tell the newly-focused client which keys are held.
/// Without this, browsers and IMEs treat focus-enter as "no keys
/// pressed" which can swallow click-time modifier-held actions.
pub extern "c" fn miozu_keyboard_keycodes(k: *wlr_keyboard) callconv(.c) ?[*]const u32;
pub extern "c" fn miozu_keyboard_num_keycodes(k: *wlr_keyboard) callconv(.c) usize;

/// True iff the scene node is a `WLR_SCENE_NODE_BUFFER`.
/// `wlr_scene_buffer_from_node` *asserts* on any other node type — must
/// pre-filter since `wlr_scene_node_at` returns rects / trees too.
pub extern "c" fn miozu_scene_node_is_buffer(n: *wlr_scene_node) callconv(.c) c_int;
pub extern "c" fn miozu_scene_node_parent_node(n: *wlr_scene_node) callconv(.c) ?*wlr_scene_node;
pub extern "c" fn miozu_scene_node_enabled(n: *wlr_scene_node) callconv(.c) bool;
/// Z-order walk over a scene tree's direct children, bottom to top:
/// `first_child` is the bottom-most child, `next_sibling` the node directly
/// above; null at the end.
pub extern "c" fn miozu_scene_tree_first_child(tree: *wlr_scene_tree) callconv(.c) ?*wlr_scene_node;
pub extern "c" fn miozu_scene_node_next_sibling(n: *wlr_scene_node) callconv(.c) ?*wlr_scene_node;

// ── wlroots cursor ────────────────────────────────────────────

pub extern "wlroots-0.18" fn wlr_cursor_create() callconv(.c) ?*wlr_cursor;
pub extern "wlroots-0.18" fn wlr_cursor_attach_output_layout(cursor: *wlr_cursor, layout: *wlr_output_layout) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_xcursor_manager_create(name: ?[*:0]const u8, size: u32) callconv(.c) ?*wlr_xcursor_manager;
pub extern "wlroots-0.18" fn wlr_cursor_attach_input_device(cursor: *wlr_cursor, device: *wlr_input_device) callconv(.c) void;

// ── wlroots layer shell (for waybar, rofi, etc.) ──────────────

pub extern "wlroots-0.18" fn wlr_layer_shell_v1_create(display: *wl_display, version: u32) callconv(.c) ?*wlr_layer_shell_v1;

// ── primary-selection-v1 (middle-click paste) ─────────────────
// One call wires the global. wlroots tracks selection ownership per-seat
// and relays paste via wl_data_offer. Zero state on our side.

pub const wlr_primary_selection_v1_device_manager = opaque {};
pub extern "wlroots-0.18" fn wlr_primary_selection_v1_device_manager_create(display: *wl_display) callconv(.c) ?*wlr_primary_selection_v1_device_manager;

// ── xdg-decoration-v1 (server-side decoration negotiation) ─────
// For a tiling WM we always prefer server-side — no wasted titlebars.
// On each new toplevel decoration we call set_mode(SERVER_SIDE) once.
// Clients that insist on client-side (firefox) keep drawing their chrome
// because the protocol still allows them to override, but GTK/Qt apps
// honour the hint and skip the titlebar.

pub const wlr_xdg_decoration_manager_v1 = opaque {};
pub const wlr_xdg_toplevel_decoration_v1 = opaque {};
pub const XDG_TOPLEVEL_DECORATION_V1_MODE_CLIENT_SIDE: u32 = 1;
pub const XDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE: u32 = 2;

pub extern "wlroots-0.18" fn wlr_xdg_decoration_manager_v1_create(display: *wl_display) callconv(.c) ?*wlr_xdg_decoration_manager_v1;
pub extern "wlroots-0.18" fn wlr_xdg_toplevel_decoration_v1_set_mode(dec: *wlr_xdg_toplevel_decoration_v1, mode: u32) callconv(.c) u32;

pub extern "c" fn miozu_xdg_decoration_new_toplevel_decoration(mgr: *wlr_xdg_decoration_manager_v1) callconv(.c) *wl_signal;

// ── idle-notify-v1 (laptop sleep, screensaver) ────────────────
// Idle-timer clients subscribe; we call notify_activity on every
// real input event. wlroots handles idle-timer bookkeeping and
// notifies subscribers when their threshold is crossed. Cost per
// input event: one indirect call, amortised across many events per
// frame.

pub const wlr_idle_notifier_v1 = opaque {};
pub extern "wlroots-0.18" fn wlr_idle_notifier_v1_create(display: *wl_display) callconv(.c) ?*wlr_idle_notifier_v1;
pub extern "wlroots-0.18" fn wlr_idle_notifier_v1_notify_activity(notifier: *wlr_idle_notifier_v1, seat: *wlr_seat) callconv(.c) void;

// ── zxdg_output_manager_v1 ─────────────────────────────────────
// Advertises output logical geometry (name, description, size, pos)
// via a dedicated protocol. wlr-screencopy falls back to guessing
// without it — and "guessing" on headless / nested outputs produces
// 0×0 buffers that fail png encoding. grim and many compositor-
// aware tools check for this global.
pub const wlr_xdg_output_manager_v1 = opaque {};
pub extern "wlroots-0.18" fn wlr_xdg_output_manager_v1_create(display: *wl_display, layout: *wlr_output_layout) callconv(.c) ?*wlr_xdg_output_manager_v1;

// ── Protocols chromium requires to progress past its splash ────
//
// All of these are single-call wlroots globals with zero listener
// wiring. Together they unblock chromium's Viz/WebRender subsurface
// + picture-cache path. Firefox (Gecko) doesn't use any of them;
// chromium hard-depends on them (notably viewporter — its Viz
// renderer commits page-content tiles as wl_subsurfaces clipped via
// viewporter, so without the global those buffers never commit and
// the browser sits on its welcome screen forever).

pub const wlr_viewporter = opaque {};
pub extern "wlroots-0.18" fn wlr_viewporter_create(display: *wl_display) callconv(.c) ?*wlr_viewporter;

pub const wlr_linux_dmabuf_v1 = opaque {};
pub extern "wlroots-0.18" fn wlr_linux_dmabuf_v1_create_with_renderer(display: *wl_display, version: u32, renderer: *wlr_renderer) callconv(.c) ?*wlr_linux_dmabuf_v1;

pub const wlr_single_pixel_buffer_manager_v1 = opaque {};
pub extern "wlroots-0.18" fn wlr_single_pixel_buffer_manager_v1_create(display: *wl_display) callconv(.c) ?*wlr_single_pixel_buffer_manager_v1;

pub const wlr_fractional_scale_manager_v1 = opaque {};
pub extern "wlroots-0.18" fn wlr_fractional_scale_manager_v1_create(display: *wl_display, version: u32) callconv(.c) ?*wlr_fractional_scale_manager_v1;

pub const wlr_presentation = opaque {};
pub extern "wlroots-0.18" fn wlr_presentation_create(display: *wl_display) callconv(.c) ?*wlr_presentation;

pub const wlr_cursor_shape_manager_v1 = opaque {};
pub const wlr_cursor_shape_manager_v1_request_set_shape_event = opaque {};
pub extern "wlroots-0.18" fn wlr_cursor_shape_manager_v1_create(display: *wl_display, version: u32) callconv(.c) ?*wlr_cursor_shape_manager_v1;

pub extern "c" fn miozu_cursor_shape_request_set_shape(mgr: *wlr_cursor_shape_manager_v1) callconv(.c) *wl_signal;
pub extern "c" fn miozu_cursor_shape_event_from_focused(event: *wlr_cursor_shape_manager_v1_request_set_shape_event, seat: *wlr_seat) callconv(.c) c_int;
pub extern "c" fn miozu_cursor_shape_event_shape(event: *wlr_cursor_shape_manager_v1_request_set_shape_event) callconv(.c) c_int;
pub extern "c" fn miozu_cursor_shape_name(shape: c_int) callconv(.c) ?[*:0]const u8;

// libinput touchpad config — enables tap-to-click + natural scroll + DWT
// for any libinput-backed pointer device. No-op on non-libinput devices.
pub extern "c" fn miozu_configure_libinput_pointer(device: *wlr_input_device, natural_scroll: c_int, disable_while_typing: c_int, flat_accel: c_int, accel_speed: f64) callconv(.c) void;

// ── Protocol pack #2 — clipboard managers + tearing opt-in ─────
//
// wlr_data_control_v1: wl-clipboard / cliphist / clipman clients that
// read/write the seat's clipboard without a focused surface. Needed
// for password managers, clipboard history, and scripted copy.
// Fire-and-forget: wlroots wires the manager to all existing seats
// automatically.
pub const wlr_data_control_manager_v1 = opaque {};
pub extern "wlroots-0.18" fn wlr_data_control_manager_v1_create(display: *wl_display) callconv(.c) ?*wlr_data_control_manager_v1;

// wp_tearing_control_v1: GNU game devs + emulators opt specific
// surfaces into tearing present (no vsync on that pane) to lower
// input latency. wlroots reads the hint during wlr_output_commit_state
// — no listener required on our side. Version 1 is the only version
// today.
pub const wlr_tearing_control_manager_v1 = opaque {};
pub extern "wlroots-0.18" fn wlr_tearing_control_manager_v1_create(display: *wl_display, version: u32) callconv(.c) ?*wlr_tearing_control_manager_v1;
// True only when this surface explicitly requested async presentation. Tearing
// is opt-in per surface at the protocol level, so honouring it globally cannot
// introduce tearing into clients that never asked.
pub extern "c" fn miozu_surface_wants_tearing(mgr: ?*wlr_tearing_control_manager_v1, surface: ?*wlr_surface) callconv(.c) bool;
// wlr_scene_output_commit() plus an optional tearing page-flip. tearing=false
// delegates straight to upstream, so the normal path is unchanged.
pub extern "c" fn miozu_scene_output_commit_ex(scene_output: *wlr_scene_output, tearing: bool, vrr: bool) callconv(.c) bool;

// wp_linux_drm_syncobj_v1: explicit GPU sync. The NVIDIA driver
// implements no implicit sync on dmabufs — without this global its
// Vulkan/Xwayland clients fall back to conservative blocking waits
// on every frame handoff (observed 2026-08-06: Overwatch walled at
// 110 fps = exactly 2/3 of the 165 Hz panel with GPU and CPU both
// half-idle). wlroots' scene graph does all timeline wait/signal
// bookkeeping internally — the compositor only advertises the
// global. Creation needs a DRM fd with timeline-syncobj caps, so
// the pixman/headless test path (drm_fd = -1) must skip it.
pub const wlr_linux_drm_syncobj_manager_v1 = opaque {};
pub extern "wlroots-0.18" fn wlr_linux_drm_syncobj_manager_v1_create(display: *wl_display, version: u32, drm_fd: c_int) callconv(.c) ?*wlr_linux_drm_syncobj_manager_v1;
pub extern "wlroots-0.18" fn wlr_renderer_get_drm_fd(renderer: *wlr_renderer) callconv(.c) c_int;

// wlr_idle_inhibit_v1: clients (mpv, browsers, video calls) pin an
// inhibitor to a surface while they need the screen awake. We count
// inhibitors and flip wlr_idle_notifier_v1's inhibited flag
// accordingly so idle subscribers stop firing during playback. Needs
// a new_inhibitor listener + per-inhibitor destroy listener.
pub const wlr_idle_inhibit_manager_v1 = opaque {};
pub const wlr_idle_inhibitor_v1 = opaque {};
pub extern "wlroots-0.18" fn wlr_idle_inhibit_v1_create(display: *wl_display) callconv(.c) ?*wlr_idle_inhibit_manager_v1;
pub extern "wlroots-0.18" fn wlr_idle_notifier_v1_set_inhibited(notifier: *wlr_idle_notifier_v1, inhibited: bool) callconv(.c) void;

// wlr_output_power_management_v1 — DPMS (display power). Clients
// (wlopm, idle-timer scripts, display arrangement tools) toggle each
// output's enabled state; we honour it via wlr_output_state + commit.
// Rate-limit equal-state commits to avoid DRM thrash.
pub const wlr_output_power_manager_v1 = opaque {};
pub const wlr_output_power_v1_set_mode_event = opaque {};
pub extern "wlroots-0.18" fn wlr_output_power_manager_v1_create(display: *wl_display) callconv(.c) ?*wlr_output_power_manager_v1;
pub extern "c" fn miozu_output_power_mgr_set_mode(mgr: *wlr_output_power_manager_v1) callconv(.c) *wl_signal;
pub extern "c" fn miozu_output_power_event_output(e: *wlr_output_power_v1_set_mode_event) callconv(.c) *wlr_output;
pub extern "c" fn miozu_output_power_event_mode_on(e: *wlr_output_power_v1_set_mode_event) callconv(.c) c_int;
pub extern "c" fn miozu_output_commit_enabled(output: *wlr_output, enabled: c_int) callconv(.c) c_int;
pub extern "c" fn miozu_output_enabled(output: *wlr_output) callconv(.c) c_int;
/// Enable an output with an explicit mode. Headless outputs have no preferred
/// mode, and their refresh (mHz) sets the headless frame-timer period.
pub extern "c" fn miozu_output_enable_custom(output: *wlr_output, width: c_int, height: c_int, refresh_mhz: c_int) callconv(.c) c_int;

// wlr_virtual_keyboard_v1 / wlr_virtual_pointer_v1 — synthetic input
// from wtype / ydotool / wlrctl / accessibility tools. Each new
// object embeds a real wlr_keyboard / wlr_pointer and feeds through
// the same seat + cursor paths as physical devices.
pub const wlr_virtual_keyboard_manager_v1 = opaque {};
pub const wlr_virtual_keyboard_v1 = opaque {};
pub const wlr_virtual_pointer_manager_v1 = opaque {};
pub const wlr_virtual_pointer_v1 = opaque {};
pub const wlr_virtual_pointer_v1_new_pointer_event = opaque {};
pub extern "wlroots-0.18" fn wlr_virtual_keyboard_manager_v1_create(display: *wl_display) callconv(.c) ?*wlr_virtual_keyboard_manager_v1;
pub extern "wlroots-0.18" fn wlr_virtual_pointer_manager_v1_create(display: *wl_display) callconv(.c) ?*wlr_virtual_pointer_manager_v1;
pub extern "c" fn miozu_virtual_keyboard_mgr_new(mgr: *wlr_virtual_keyboard_manager_v1) callconv(.c) *wl_signal;
pub extern "c" fn miozu_virtual_pointer_mgr_new(mgr: *wlr_virtual_pointer_manager_v1) callconv(.c) *wl_signal;
pub extern "c" fn miozu_virtual_keyboard_input_device(vkbd: *wlr_virtual_keyboard_v1) callconv(.c) *wlr_input_device;
pub extern "c" fn miozu_virtual_pointer_new_pointer(event: *wlr_virtual_pointer_v1_new_pointer_event) callconv(.c) *wlr_input_device;

// wlr_output_management_v1 — kanshi, wlr-randr, wdisplays. Clients
// list our outputs and apply/test configurations (enable/disable,
// mode, scale, transform, position). Two-phase: test before apply.
pub const wlr_output_manager_v1 = opaque {};
pub const wlr_output_configuration_v1 = opaque {};
pub extern "wlroots-0.18" fn wlr_output_manager_v1_create(display: *wl_display) callconv(.c) ?*wlr_output_manager_v1;
pub extern "c" fn miozu_output_manager_apply(mgr: *wlr_output_manager_v1) callconv(.c) *wl_signal;
pub extern "c" fn miozu_output_manager_test(mgr: *wlr_output_manager_v1) callconv(.c) *wl_signal;
pub extern "c" fn miozu_output_apply_config(layout: *wlr_output_layout, cfg: *wlr_output_configuration_v1, test_only: c_int) callconv(.c) c_int;
pub extern "c" fn miozu_output_push_state(mgr: *wlr_output_manager_v1, layout: *wlr_output_layout, outputs: [*]*wlr_output, n_outputs: c_int) callconv(.c) void;
pub extern "c" fn miozu_output_config_send_succeeded(cfg: *wlr_output_configuration_v1) callconv(.c) void;
pub extern "c" fn miozu_output_config_send_failed(cfg: *wlr_output_configuration_v1) callconv(.c) void;

// wlr_foreign_toplevel_management_v1 — zwlr taskbar / window-switcher
// protocol. waybar 0.11's wlr/taskbar module, wlrctl, nwg-panel,
// rofi-wayland all speak this. One handle per mapped xdg toplevel;
// client requests (activate / close) route into our focus/close paths.
pub const wlr_foreign_toplevel_manager_v1 = opaque {};
pub const wlr_foreign_toplevel_handle_v1 = opaque {};
pub const wlr_foreign_toplevel_handle_v1_activated_event = opaque {};
pub extern "wlroots-0.18" fn wlr_foreign_toplevel_manager_v1_create(display: *wl_display) callconv(.c) ?*wlr_foreign_toplevel_manager_v1;
pub extern "wlroots-0.18" fn wlr_foreign_toplevel_handle_v1_create(manager: *wlr_foreign_toplevel_manager_v1) callconv(.c) ?*wlr_foreign_toplevel_handle_v1;
pub extern "wlroots-0.18" fn wlr_foreign_toplevel_handle_v1_destroy(handle: *wlr_foreign_toplevel_handle_v1) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_foreign_toplevel_handle_v1_set_title(handle: *wlr_foreign_toplevel_handle_v1, title: [*:0]const u8) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_foreign_toplevel_handle_v1_set_app_id(handle: *wlr_foreign_toplevel_handle_v1, app_id: [*:0]const u8) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_foreign_toplevel_handle_v1_set_activated(handle: *wlr_foreign_toplevel_handle_v1, activated: bool) callconv(.c) void;
pub extern "c" fn miozu_ftl_request_activate(handle: *wlr_foreign_toplevel_handle_v1) callconv(.c) *wl_signal;
pub extern "c" fn miozu_ftl_request_close(handle: *wlr_foreign_toplevel_handle_v1) callconv(.c) *wl_signal;
pub extern "c" fn miozu_ftl_handle_destroy_signal(handle: *wlr_foreign_toplevel_handle_v1) callconv(.c) *wl_signal;

// Glue — signal accessors and list_length helper.
pub extern "c" fn miozu_idle_inhibit_new_inhibitor(mgr: *wlr_idle_inhibit_manager_v1) callconv(.c) *wl_signal;
pub extern "c" fn miozu_idle_inhibitor_destroy(inhibitor: *wlr_idle_inhibitor_v1) callconv(.c) *wl_signal;
pub extern "c" fn miozu_idle_inhibit_count(mgr: *wlr_idle_inhibit_manager_v1) callconv(.c) c_int;

// ── C stdlib (for setenv) ──────────────────────────────────────

pub extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) callconv(.c) c_int;

/// `access(2)`. Used with `F_OK` by ServerSocketGuard to confirm the Wayland
/// socket path still exists; a plain existence probe needs no `struct stat`
/// layout, so it stays free of libc-struct guesswork.
pub extern "c" fn access(path: [*:0]const u8, mode: c_int) callconv(.c) c_int;
pub const F_OK: c_int = 0;

/// `symlink(2)`. ServerSocketGuard points the original socket name at a
/// replacement socket so clients holding the old `WAYLAND_DISPLAY` still
/// connect — `connect(2)` resolves symlinks like any other path.
pub extern "c" fn symlink(target: [*:0]const u8, linkpath: [*:0]const u8) callconv(.c) c_int;

/// `unlink(2)`. Only ever used to clear a socket path that has already been
/// confirmed non-resolving — never a live socket.
pub extern "c" fn unlink(path: [*:0]const u8) callconv(.c) c_int;

// ── C glue accessors (vendor/miozu-wlr-glue.c) ────────────────
// Safe access to wlroots struct fields without replicating C layouts.

// Backend signals
pub extern "c" fn miozu_backend_new_output(backend: *wlr_backend) callconv(.c) *wl_signal;
pub extern "c" fn miozu_backend_new_input(backend: *wlr_backend) callconv(.c) *wl_signal;

// Output signals & fields
pub extern "c" fn miozu_output_frame(output: *wlr_output) callconv(.c) *wl_signal;
pub extern "c" fn miozu_output_request_state(output: *wlr_output) callconv(.c) *wl_signal;
pub extern "c" fn miozu_output_commit_request_state(event: *wlr_output_event_request_state) callconv(.c) c_int;
pub extern "c" fn miozu_output_destroy(output: *wlr_output) callconv(.c) *wl_signal;
pub extern "c" fn miozu_output_width(output: *wlr_output) callconv(.c) c_int;
pub extern "c" fn miozu_output_refresh_mhz(output: *wlr_output) callconv(.c) c_int;
pub extern "c" fn miozu_output_height(output: *wlr_output) callconv(.c) c_int;
pub extern "c" fn miozu_output_name(output: *wlr_output) callconv(.c) ?[*:0]const u8;

// XDG shell signals
pub extern "c" fn miozu_xdg_shell_new_toplevel(shell: *wlr_xdg_shell) callconv(.c) *wl_signal;

// XDG toplevel signals & fields
pub extern "c" fn miozu_xdg_toplevel_destroy(toplevel: *wlr_xdg_toplevel) callconv(.c) *wl_signal;
pub extern "c" fn miozu_xdg_toplevel_request_move(toplevel: *wlr_xdg_toplevel) callconv(.c) *wl_signal;
pub extern "c" fn miozu_xdg_toplevel_request_resize(toplevel: *wlr_xdg_toplevel) callconv(.c) *wl_signal;
pub extern "c" fn miozu_xdg_toplevel_request_fullscreen(toplevel: *wlr_xdg_toplevel) callconv(.c) *wl_signal;
pub extern "c" fn miozu_xdg_toplevel_requested_fullscreen(toplevel: *wlr_xdg_toplevel) callconv(.c) bool;
pub extern "c" fn miozu_xdg_toplevel_request_show_window_menu(toplevel: *wlr_xdg_toplevel) callconv(.c) *wl_signal;

pub extern "c" fn miozu_xdg_toplevel_base(toplevel: *wlr_xdg_toplevel) callconv(.c) ?*wlr_xdg_surface;
pub extern "c" fn miozu_xdg_toplevel_app_id(toplevel: *wlr_xdg_toplevel) callconv(.c) ?[*:0]const u8;
pub extern "c" fn miozu_xdg_toplevel_title(toplevel: *wlr_xdg_toplevel) callconv(.c) ?[*:0]const u8;
pub extern "c" fn miozu_xdg_toplevel_parent(toplevel: *wlr_xdg_toplevel) callconv(.c) ?*wlr_xdg_toplevel;
pub extern "wlroots-0.18" fn wlr_xdg_surface_get_geometry(surface: *wlr_xdg_surface, box: *wlr_box) callconv(.c) void;

// XDG surface signals
pub extern "c" fn miozu_xdg_surface_new_popup(surface: *wlr_xdg_surface) callconv(.c) *wl_signal;

// XDG surface fields
pub extern "c" fn miozu_xdg_surface_surface(surface: *wlr_xdg_surface) callconv(.c) ?*wlr_surface;
pub extern "c" fn miozu_xdg_surface_initial_commit(surface: *wlr_xdg_surface) callconv(.c) bool;

// XDG popup fields
pub extern "c" fn miozu_xdg_popup_base(popup: *wlr_xdg_popup) callconv(.c) ?*wlr_xdg_surface;
pub extern "c" fn miozu_xdg_popup_destroy(popup: *wlr_xdg_popup) callconv(.c) *wl_signal;

// XDG popup positioning
pub extern "c" fn wlr_xdg_popup_unconstrain_from_box(popup: *wlr_xdg_popup, box: ?*const wlr_box) callconv(.c) void;

// wlr_surface signals (map/unmap/commit live on wlr_surface in 0.18)
pub extern "c" fn miozu_surface_map(surface: *wlr_surface) callconv(.c) *wl_signal;
pub extern "c" fn miozu_surface_unmap(surface: *wlr_surface) callconv(.c) *wl_signal;
pub extern "c" fn miozu_surface_commit(surface: *wlr_surface) callconv(.c) *wl_signal;

// Cursor signals & fields
pub extern "c" fn miozu_cursor_motion(cursor: *wlr_cursor) callconv(.c) *wl_signal;
pub extern "c" fn miozu_cursor_motion_absolute(cursor: *wlr_cursor) callconv(.c) *wl_signal;
pub extern "c" fn miozu_cursor_button(cursor: *wlr_cursor) callconv(.c) *wl_signal;
pub extern "c" fn miozu_cursor_axis(cursor: *wlr_cursor) callconv(.c) *wl_signal;
pub extern "c" fn miozu_cursor_frame(cursor: *wlr_cursor) callconv(.c) *wl_signal;
pub extern "c" fn miozu_cursor_x(cursor: *wlr_cursor) callconv(.c) f64;
pub extern "c" fn miozu_cursor_y(cursor: *wlr_cursor) callconv(.c) f64;

// Keyboard signals & fields
pub extern "c" fn miozu_keyboard_key(keyboard: *wlr_keyboard) callconv(.c) *wl_signal;
pub extern "c" fn miozu_keyboard_modifiers(keyboard: *wlr_keyboard) callconv(.c) *wl_signal;
pub extern "c" fn miozu_keyboard_xkb_state(keyboard: *wlr_keyboard) callconv(.c) ?*xkb_state;
pub extern "c" fn miozu_keyboard_modifiers_ptr(keyboard: *wlr_keyboard) callconv(.c) ?*anyopaque;

// Input device fields
pub extern "c" fn miozu_input_device_type(device: *wlr_input_device) callconv(.c) c_int;
pub extern "c" fn miozu_input_device_keyboard(device: *wlr_input_device) callconv(.c) ?*wlr_keyboard;
pub extern "c" fn miozu_input_device_destroy(device: *wlr_input_device) callconv(.c) *wl_signal;

// Scene graph fields
pub extern "c" fn miozu_scene_tree(scene: *wlr_scene) callconv(.c) ?*wlr_scene_tree;
pub extern "c" fn miozu_scene_tree_node(tree: *wlr_scene_tree) callconv(.c) ?*wlr_scene_node;
pub extern "c" fn miozu_scene_buffer_node(buffer: *wlr_scene_buffer) callconv(.c) ?*wlr_scene_node;

// Scene graph topology — scratchpad park/unpark needs to reparent scene
// nodes into a permanently-disabled "hidden" tree. set_enabled alone
// isn't reliable: wlroots' scene → output damage path can skip the
// DRM commit when only the enabled flag flipped (verified on tty3/eDP-1,
// v0.6.4). Reparenting changes topology, which always damages both old
// and new AABBs and forces the next commit.
pub extern "c" fn wlr_scene_tree_create(parent: *wlr_scene_tree) callconv(.c) ?*wlr_scene_tree;
pub extern "c" fn wlr_scene_node_reparent(node: *wlr_scene_node, new_parent: *wlr_scene_tree) callconv(.c) void;

// Output enable+commit helper
pub extern "c" fn miozu_output_enable_and_commit(output: *wlr_output) callconv(.c) bool;

// Output layout signals
pub extern "c" fn miozu_output_layout_change(layout: *wlr_output_layout) callconv(.c) *wl_signal;

// Seat keyboard accessor
pub extern "c" fn miozu_seat_get_keyboard(seat: *wlr_seat) callconv(.c) ?*wlr_keyboard;

// Pointer's focused surface — wlroots-managed (auto-nulled on destroy), safe to
// read. Use instead of a raw latched surface pointer that can dangle on popups.
pub extern "c" fn miozu_seat_pointer_focused_surface(seat: *wlr_seat) callconv(.c) ?*wlr_surface;

// Seat request signals
pub extern "c" fn miozu_seat_request_set_cursor(seat: *wlr_seat) callconv(.c) *wl_signal;
pub extern "c" fn miozu_seat_request_set_selection(seat: *wlr_seat) callconv(.c) *wl_signal;

// Compositor-owned clipboard: read the PNG at `path` into memory and publish
// it as the seat selection, offered as `image/png` (so screenshots can be
// pasted into other apps). Returns 0 on success, -1 on any failure.
pub extern "c" fn miozu_set_clipboard_png_from_file(seat: *wlr_seat, display: *wl_display, path: [*:0]const u8) callconv(.c) c_int;

// Compositor-owned TEXT clipboard (native-pane copy). Publishes a copy of
// `data` as the seat selection, offered as the UTF-8 mime family (+ the
// X11 names so Xwayland clients can paste via the xwm selection proxy).
// Returns 0 on success, -1 on failure.
pub extern "c" fn miozu_set_clipboard_text(seat: *wlr_seat, display: *wl_display, data: [*]const u8, len: usize) callconv(.c) c_int;

// Paste-side selection access. `wlr_data_source` is the wlroots-owned
// source behind the current seat selection; `send` asks its owner to write
// the given mime representation into a pipe fd.
pub const wlr_data_source = opaque {};
pub extern "c" fn miozu_seat_selection_source(seat: *wlr_seat) callconv(.c) ?*wlr_data_source;
pub extern "c" fn miozu_selection_is_own_text(seat: *wlr_seat) callconv(.c) c_int;
pub extern "c" fn miozu_data_source_pick_text_mime(src: *wlr_data_source) callconv(.c) ?[*:0]const u8;
pub extern "wlroots-0.18" fn wlr_data_source_send(src: *wlr_data_source, mime: [*:0]const u8, fd: c_int) callconv(.c) void;

// Clipboard relay: forward a client's copy request (regular + primary
// selection) to the seat. Without this, client copies are silently dropped.
pub extern "c" fn miozu_seat_request_set_primary_selection(seat: *wlr_seat) callconv(.c) *wl_signal;
pub extern "c" fn miozu_relay_set_selection(event: *anyopaque, seat: *wlr_seat) callconv(.c) void;
pub extern "c" fn miozu_seat_request_start_drag(seat: *wlr_seat) callconv(.c) *wl_signal;
pub extern "c" fn miozu_seat_start_drag(seat: *wlr_seat) callconv(.c) *wl_signal;
pub extern "c" fn miozu_relay_start_drag(event: *anyopaque, seat: *wlr_seat) callconv(.c) void;
pub extern "c" fn miozu_drag_icon_attach(event: *anyopaque, root: ?*wlr_scene_tree, x: f64, y: f64) callconv(.c) void;
pub extern "c" fn miozu_drag_icon_move(x: f64, y: f64) callconv(.c) void;
pub extern "c" fn miozu_seat_add_capability(seat: *wlr_seat, cap: u32) callconv(.c) void;
pub extern "c" fn miozu_relay_set_primary_selection(event: *anyopaque, seat: *wlr_seat) callconv(.c) void;

// ── Additional opaque types for glue ───────────────────────────

pub const wlr_scene_node = opaque {};
pub const xkb_state = opaque {};
pub const wlr_output_event_request_state = opaque {};

// ── Constants ──────────────────────────────────────────────────

pub const WLR_INPUT_DEVICE_KEYBOARD: c_int = 0;
pub const WLR_INPUT_DEVICE_POINTER: c_int = 1;

// ── Additional wlroots functions needed for output handling ────

pub extern "wlroots-0.18" fn wlr_output_commit_state(output: *wlr_output, state: *wlr_output_state) callconv(.c) bool;
pub extern "wlroots-0.18" fn wlr_output_state_init(state: *wlr_output_state) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_output_state_finish(state: *wlr_output_state) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_output_state_set_enabled(state: *wlr_output_state, enabled: bool) callconv(.c) void;

pub extern "wlroots-0.18" fn wlr_scene_get_scene_output(scene: *wlr_scene, output: *wlr_output) callconv(.c) ?*wlr_scene_output;
pub extern "wlroots-0.18" fn wlr_scene_output_commit(scene_output: *wlr_scene_output, options: ?*anyopaque) callconv(.c) bool;
// Fires wl_surface.frame callbacks for every surface rendered by the last
// scene_output_commit. Without this, Chromium/Ozone throttles itself after
// the first commit waiting for a callback that never arrives — which
// manifests as Vivaldi freezing on its loading splash and Chromium only
// ever painting the initial frame.
pub extern "wlroots-0.18" fn wlr_scene_output_send_frame_done(scene_output: *wlr_scene_output, now: *const std.c.timespec) callconv(.c) void;

pub extern "wlroots-0.18" fn wlr_keyboard_set_keymap(keyboard: *wlr_keyboard, keymap: *xkb_keymap) callconv(.c) bool;
pub extern "wlroots-0.18" fn wlr_keyboard_set_repeat_info(keyboard: *wlr_keyboard, rate: i32, delay: i32) callconv(.c) void;

pub extern "wlroots-0.18" fn wlr_seat_set_keyboard(seat: *wlr_seat, keyboard: ?*wlr_keyboard) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_seat_set_capabilities(seat: *wlr_seat, capabilities: u32) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_seat_keyboard_notify_enter(seat: *wlr_seat, surface: *wlr_surface, keycodes: ?[*]const u32, num_keycodes: usize, modifiers: ?*anyopaque) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_seat_keyboard_notify_key(seat: *wlr_seat, time_msec: u32, key: u32, state: u32) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_seat_keyboard_notify_modifiers(seat: *wlr_seat, modifiers: ?*anyopaque) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_seat_keyboard_notify_clear_focus(seat: *wlr_seat) callconv(.c) void;

pub extern "wlroots-0.18" fn wlr_scene_xdg_surface_create(parent: *wlr_scene_tree, surface: *wlr_xdg_surface) callconv(.c) ?*wlr_scene_tree;
pub extern "wlroots-0.18" fn wlr_scene_subsurface_tree_create(parent: *wlr_scene_tree, surface: *wlr_surface) callconv(.c) ?*wlr_scene_tree;
pub extern "wlroots-0.18" fn wlr_scene_node_set_position(node: *wlr_scene_node, x: c_int, y: c_int) callconv(.c) void;
/// Layout coordinates of `node`: its position plus every ancestor's. Returns
/// whether the node and all its ancestors are enabled.
pub extern "wlroots-0.18" fn wlr_scene_node_coords(node: *wlr_scene_node, lx: *c_int, ly: *c_int) callconv(.c) bool;
pub extern "wlroots-0.18" fn wlr_scene_node_set_enabled(node: *wlr_scene_node, enabled: bool) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_xdg_toplevel_set_size(toplevel: *wlr_xdg_toplevel, width: u32, height: u32) callconv(.c) u32;
pub extern "wlroots-0.18" fn wlr_xdg_toplevel_set_activated(toplevel: *wlr_xdg_toplevel, activated: bool) callconv(.c) u32;
pub extern "wlroots-0.18" fn wlr_xdg_toplevel_set_fullscreen(toplevel: *wlr_xdg_toplevel, fullscreen: bool) callconv(.c) u32;
pub extern "wlroots-0.18" fn wlr_scene_rect_create(parent: *wlr_scene_tree, width: c_int, height: c_int, color: *const [4]f32) callconv(.c) ?*wlr_scene_rect;
pub extern "wlroots-0.18" fn wlr_scene_rect_set_size(rect: *wlr_scene_rect, width: c_int, height: c_int) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_scene_rect_set_color(rect: *wlr_scene_rect, color: *const [4]f32) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_scene_node_lower_to_bottom(node: *wlr_scene_node) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_scene_node_raise_to_top(node: *wlr_scene_node) callconv(.c) void;
pub extern "c" fn miozu_scene_rect_node(rect: *wlr_scene_rect) callconv(.c) *wlr_scene_node;

// xkbcommon
/// Mirrors `struct xkb_rule_names` in <xkbcommon/xkbcommon.h>. All fields
/// are optional nul-terminated C strings; a null field tells libxkbcommon
/// to consult the corresponding XKB_DEFAULT_* env var, then its built-in
/// default. Pass a pointer to this to xkb_keymap_new_from_names, or pass
/// null to get full env/default resolution for every field.
pub const XkbRuleNames = extern struct {
    rules: ?[*:0]const u8 = null,
    model: ?[*:0]const u8 = null,
    layout: ?[*:0]const u8 = null,
    variant: ?[*:0]const u8 = null,
    options: ?[*:0]const u8 = null,
};

pub extern "xkbcommon" fn xkb_context_new(flags: c_int) callconv(.c) ?*xkb_context;
pub extern "xkbcommon" fn xkb_context_unref(context: *xkb_context) callconv(.c) void;
pub extern "xkbcommon" fn xkb_keymap_new_from_names(context: *xkb_context, names: ?*const XkbRuleNames, flags: c_int) callconv(.c) ?*xkb_keymap;
pub extern "xkbcommon" fn xkb_keymap_unref(keymap: *xkb_keymap) callconv(.c) void;
pub extern "xkbcommon" fn xkb_keymap_ref(keymap: *xkb_keymap) callconv(.c) *xkb_keymap;
pub extern "xkbcommon" fn xkb_state_key_get_one_sym(state: *xkb_state, key: u32) callconv(.c) u32;
pub extern "xkbcommon" fn xkb_state_mod_name_is_active(state: *xkb_state, name: [*:0]const u8, kind: c_int) callconv(.c) c_int;
pub extern "xkbcommon" fn xkb_state_key_get_utf8(state: *xkb_state, key: u32, buffer: [*]u8, size: usize) callconv(.c) c_int;

// Active layout detection (for status-bar keymap widget)
pub extern "xkbcommon" fn xkb_state_serialize_layout(state: *xkb_state, components: c_uint) callconv(.c) u32;
pub extern "xkbcommon" fn xkb_keymap_layout_get_name(keymap: *xkb_keymap, idx: u32) callconv(.c) ?[*:0]const u8;
pub extern "xkbcommon" fn xkb_state_get_keymap(state: *xkb_state) callconv(.c) ?*xkb_keymap;
pub extern "xkbcommon" fn xkb_keymap_get_as_string(keymap: *xkb_keymap, format: c_int) callconv(.c) ?[*:0]u8;
pub const XKB_STATE_LAYOUT_EFFECTIVE: c_uint = 0x80;
pub const XKB_KEYMAP_FORMAT_TEXT_V1: c_int = 1;
// free() for strings allocated by xkbcommon
pub extern "c" fn free(ptr: ?*anyopaque) callconv(.c) void;

// xkb modifier name constants
pub const XKB_MOD_NAME_LOGO = "Mod4";
pub const XKB_MOD_NAME_ALT = "Mod1";
pub const XKB_MOD_NAME_SHIFT = "Shift";
pub const XKB_MOD_NAME_CTRL = "Control";
pub const XKB_STATE_MODS_EFFECTIVE: c_int = 8;

// xkb keysym constants (from xkbcommon-keysyms.h)
pub const XKB_KEY_Return: u32 = 0xff0d;
pub const XKB_KEY_Escape: u32 = 0xff1b;
pub const XKB_KEY_Alt_R: u32 = 0xffea;

/// wlroots 0.18: delta_discrete is in "v120" units — one mouse-wheel notch is
/// 120, not 1 (WLR_POINTER_AXIS_DISCRETE_STEP in wlr/types/wlr_pointer.h).
pub const WLR_POINTER_AXIS_DISCRETE_STEP: i32 = 120;
pub const XKB_KEY_space: u32 = 0x0020;
pub const XKB_KEY_j: u32 = 0x006a;
pub const XKB_KEY_k: u32 = 0x006b;
pub const XKB_KEY_h: u32 = 0x0068;
pub const XKB_KEY_l: u32 = 0x006c;
pub const XKB_KEY_d: u32 = 0x0064;
pub const XKB_KEY_f: u32 = 0x0066;
pub const XKB_KEY_c: u32 = 0x0063;
pub const XKB_KEY_q: u32 = 0x0071;
pub const XKB_KEY_1: u32 = 0x0031;
pub const XKB_KEY_0: u32 = 0x0030;

// cursor motion event types
pub const wlr_pointer_motion_event = opaque {};
pub const wlr_pointer_motion_absolute_event = opaque {};
pub const wlr_pointer_button_event = opaque {};

// Cursor motion helpers
pub extern "wlroots-0.18" fn wlr_cursor_move(cursor: *wlr_cursor, device: ?*wlr_input_device, delta_x: f64, delta_y: f64) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_cursor_warp_absolute(cursor: *wlr_cursor, device: ?*wlr_input_device, x: f64, y: f64) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_cursor_warp_closest(cursor: *wlr_cursor, device: ?*wlr_input_device, lx: f64, ly: f64) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_cursor_set_xcursor(cursor: *wlr_cursor, mgr: *wlr_xcursor_manager, name: [*:0]const u8) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_cursor_set_surface(cursor: *wlr_cursor, surface: ?*wlr_surface, hotspot_x: i32, hotspot_y: i32) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_seat_pointer_notify_enter(seat: *wlr_seat, surface: *wlr_surface, sx: f64, sy: f64) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_seat_pointer_notify_motion(seat: *wlr_seat, time_msec: u32, sx: f64, sy: f64) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_seat_pointer_notify_button(seat: *wlr_seat, time_msec: u32, button: u32, state: u32) callconv(.c) u32;
pub extern "wlroots-0.18" fn wlr_seat_pointer_notify_frame(seat: *wlr_seat) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_seat_pointer_clear_focus(seat: *wlr_seat) callconv(.c) void;

// ── pointer-constraints-v1 + relative-pointer-v1 ───────────────
// Cursor lock + raw relative motion for games / nested gamescope mouselook.
// teruwm activates a constraint while its surface holds pointer focus;
// ServerCursor freezes the cursor while a LOCKED constraint is active AND
// its surface still holds keyboard focus (so the freeze always releases on
// focus change). relative-pointer motion is sent on every pointer motion.
pub const wlr_relative_pointer_manager_v1 = opaque {};
pub extern "wlroots-0.18" fn wlr_relative_pointer_manager_v1_create(display: *wl_display) callconv(.c) ?*wlr_relative_pointer_manager_v1;
pub extern "wlroots-0.18" fn wlr_relative_pointer_manager_v1_send_relative_motion(manager: *wlr_relative_pointer_manager_v1, seat: *wlr_seat, time_usec: u64, dx: f64, dy: f64, dx_unaccel: f64, dy_unaccel: f64) callconv(.c) void;

pub const wlr_pointer_constraints_v1 = opaque {};
pub const wlr_pointer_constraint_v1 = opaque {};
pub extern "wlroots-0.18" fn wlr_pointer_constraints_v1_create(display: *wl_display) callconv(.c) ?*wlr_pointer_constraints_v1;
pub extern "wlroots-0.18" fn wlr_pointer_constraints_v1_constraint_for_surface(constraints: *wlr_pointer_constraints_v1, surface: *wlr_surface, seat: *wlr_seat) callconv(.c) ?*wlr_pointer_constraint_v1;
pub extern "wlroots-0.18" fn wlr_pointer_constraint_v1_send_activated(constraint: *wlr_pointer_constraint_v1) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_pointer_constraint_v1_send_deactivated(constraint: *wlr_pointer_constraint_v1) callconv(.c) void;

// Glue accessors (vendor/miozu-wlr-glue.c)
pub extern "c" fn miozu_pointer_constraints_new_constraint(mgr: *wlr_pointer_constraints_v1) callconv(.c) *wl_signal;
pub extern "c" fn miozu_pointer_constraint_surface(c: *wlr_pointer_constraint_v1) callconv(.c) ?*wlr_surface;
pub extern "c" fn miozu_pointer_constraint_type(c: *wlr_pointer_constraint_v1) callconv(.c) c_int;
pub extern "c" fn miozu_pointer_constraint_destroy_signal(c: *wlr_pointer_constraint_v1) callconv(.c) *wl_signal;
pub extern "c" fn miozu_seat_keyboard_focused_surface(seat: *wlr_seat) callconv(.c) ?*wlr_surface;

// Scene node hit testing + surface resolution
pub extern "wlroots-0.18" fn wlr_scene_node_at(node: *wlr_scene_node, lx: f64, ly: f64, nx: *f64, ny: *f64) callconv(.c) ?*wlr_scene_node;
pub extern "wlroots-0.18" fn wlr_scene_buffer_from_node(node: *wlr_scene_node) callconv(.c) ?*wlr_scene_buffer;
pub extern "wlroots-0.18" fn wlr_scene_surface_try_from_buffer(buffer: *wlr_scene_buffer) callconv(.c) ?*wlr_scene_surface;

// XDG toplevel close
pub extern "wlroots-0.18" fn wlr_xdg_toplevel_send_close(toplevel: *wlr_xdg_toplevel) callconv(.c) void;

// Scene surface → wlr_surface accessor (in glue)
pub extern "c" fn miozu_scene_surface_get_surface(scene_surface: *wlr_scene_surface) callconv(.c) ?*wlr_surface;

// Output primary dimensions (in glue — returns first output w/h)

// Request set cursor event accessors (in glue)
pub extern "c" fn miozu_set_cursor_event_surface(event: *anyopaque) callconv(.c) ?*wlr_surface;
pub extern "c" fn miozu_set_cursor_event_hotspot_x(event: *anyopaque) callconv(.c) i32;
pub extern "c" fn miozu_set_cursor_event_hotspot_y(event: *anyopaque) callconv(.c) i32;
pub extern "c" fn miozu_set_cursor_event_from_focused(event: *anyopaque, seat: *wlr_seat) callconv(.c) c_int;

// Pointer motion event accessors (in glue)
pub extern "c" fn miozu_pointer_motion_dx(event: *wlr_pointer_motion_event) callconv(.c) f64;
pub extern "c" fn miozu_pointer_motion_dy(event: *wlr_pointer_motion_event) callconv(.c) f64;
pub extern "c" fn miozu_pointer_motion_time(event: *wlr_pointer_motion_event) callconv(.c) u32;
pub extern "c" fn miozu_pointer_motion_abs_x(event: *wlr_pointer_motion_absolute_event) callconv(.c) f64;
pub extern "c" fn miozu_pointer_motion_abs_y(event: *wlr_pointer_motion_absolute_event) callconv(.c) f64;
pub extern "c" fn miozu_pointer_motion_abs_time(event: *wlr_pointer_motion_absolute_event) callconv(.c) u32;
pub extern "c" fn miozu_pointer_motion_unaccel_dx(event: *wlr_pointer_motion_event) callconv(.c) f64;
pub extern "c" fn miozu_pointer_motion_unaccel_dy(event: *wlr_pointer_motion_event) callconv(.c) f64;
pub extern "c" fn miozu_pointer_button_button(event: *wlr_pointer_button_event) callconv(.c) u32;
pub extern "c" fn miozu_pointer_button_state(event: *wlr_pointer_button_event) callconv(.c) u32;
pub extern "c" fn miozu_pointer_button_time(event: *wlr_pointer_button_event) callconv(.c) u32;

// Axis (scroll wheel) event accessors (in glue)
pub const wlr_pointer_axis_event = opaque {};
pub extern "c" fn miozu_pointer_axis_delta(event: *wlr_pointer_axis_event) callconv(.c) f64;
pub extern "c" fn miozu_pointer_axis_orientation(event: *wlr_pointer_axis_event) callconv(.c) u32;
pub extern "c" fn miozu_pointer_axis_source(event: *wlr_pointer_axis_event) callconv(.c) u32;
pub extern "c" fn miozu_pointer_axis_time(event: *wlr_pointer_axis_event) callconv(.c) u32;
pub extern "c" fn miozu_pointer_axis_delta_discrete(event: *wlr_pointer_axis_event) callconv(.c) i32;
pub extern "c" fn wlr_seat_pointer_notify_axis(seat: *wlr_seat, time: u32, orientation: u32, delta: f64, delta_discrete: i32, source: u32, relative_direction: u32) callconv(.c) void;

// Keyboard event accessor (in glue)
pub extern "c" fn miozu_keyboard_key_keycode(event: *anyopaque) callconv(.c) u32;
pub extern "c" fn miozu_keyboard_key_state(event: *anyopaque) callconv(.c) u32;
pub extern "c" fn miozu_keyboard_key_time(event: *anyopaque) callconv(.c) u32;

// WL_SEAT capability bits
pub const WL_SEAT_CAPABILITY_POINTER: u32 = 1;
pub const WL_SEAT_CAPABILITY_KEYBOARD: u32 = 2;

// ── Session (VT switching) ──────────────────────────────────────

pub extern "wlroots-0.18" fn wlr_session_change_vt(session: *wlr_session, vt: c_uint) callconv(.c) bool;
// Releases the libseat/logind session control (close_seat → ReleaseControl).
// Called on hot-restart, after wlr_backend_destroy, so the re-exec'd process
// can re-acquire the seat. wlr_backend_autocreate captures this session via its
// out-param; the caller owns it (the backend does NOT destroy it on 0.18).
pub extern "wlroots-0.18" fn wlr_session_destroy(session: *wlr_session) callconv(.c) void;

// XKB keysyms for VT switching (Ctrl+Alt+F1-F12)
pub const XKB_KEY_XF86Switch_VT_1: u32 = 0x1008FE01;

// ── XWayland ───────────────────────────────────────────────────

pub const wlr_xwayland = opaque {};
pub const wlr_xwayland_surface = opaque {};

pub extern "wlroots-0.18" fn wlr_xwayland_create(display: *wl_display, compositor: *wlr_compositor, lazy: bool) callconv(.c) ?*wlr_xwayland;
pub extern "wlroots-0.18" fn wlr_xwayland_destroy(xwayland: *wlr_xwayland) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_xwayland_surface_configure(surface: *wlr_xwayland_surface, x: i16, y: i16, width: u16, height: u16) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_xwayland_surface_activate(surface: *wlr_xwayland_surface, activated: bool) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_xwayland_surface_close(surface: *wlr_xwayland_surface) callconv(.c) void;
/// Restack the window in the X SERVER's own stacking order. Xwayland
/// routes pointer input by re-picking against X stacking (DIX
/// XYToWindow), NOT by which wl_surface the compositor entered — and
/// wlroots' xwm demotes every managed window to the X-stack bottom at
/// MapNotify, expecting the compositor to raise it back. Every scene
/// raise of an X11 window must be mirrored through this or pixels and
/// click delivery diverge (the Steam-dialog / game-over-Steam bug).
pub extern "wlroots-0.18" fn wlr_xwayland_surface_restack(surface: *wlr_xwayland_surface, sibling: ?*wlr_xwayland_surface, mode: c_int) callconv(.c) void;
/// xcb_stack_mode_t values (xcb/xproto.h) for wlr_xwayland_surface_restack.
pub const XCB_STACK_MODE_ABOVE: c_int = 0;
pub const XCB_STACK_MODE_BELOW: c_int = 1;
pub extern "wlroots-0.18" fn wlr_xwayland_set_seat(xwayland: *wlr_xwayland, seat: *wlr_seat) callconv(.c) void;

// ICCCM input models (wlr/xwayland/xwayland.h). Which one a client advertises
// decides whether wlroots will call XSetInputFocus for it at all: for GLOBAL
// ("Globally Active" — WM_HINTS.input == False plus WM_TAKE_FOCUS, which is
// Wine/Proton's default) wlroots only sends WM_TAKE_FOCUS and trusts the client
// to focus itself.
pub const WLR_ICCCM_INPUT_MODEL_NONE: c_int = 0;
pub const WLR_ICCCM_INPUT_MODEL_PASSIVE: c_int = 1;
pub const WLR_ICCCM_INPUT_MODEL_LOCAL: c_int = 2;
pub const WLR_ICCCM_INPUT_MODEL_GLOBAL: c_int = 3;
pub extern "wlroots-0.18" fn wlr_xwayland_icccm_input_model(surface: *const wlr_xwayland_surface) callconv(.c) c_int;

// XWayland C glue accessors
pub extern "c" fn miozu_xwayland_new_surface(xwl: *wlr_xwayland) callconv(.c) *wl_signal;
pub extern "c" fn miozu_xwayland_ready(xwl: *wlr_xwayland) callconv(.c) *wl_signal;
pub extern "c" fn miozu_xwayland_display_name(xwl: *wlr_xwayland) callconv(.c) ?[*:0]const u8;
pub extern "c" fn miozu_xwayland_surface_surface(surface: *wlr_xwayland_surface) callconv(.c) ?*wlr_surface;
pub extern "c" fn miozu_xwayland_pid_of_surface(surface: ?*wlr_surface) callconv(.c) c_int;
pub extern "c" fn miozu_xwayland_surface_override_redirect(surface: *wlr_xwayland_surface) callconv(.c) bool;
pub extern "c" fn miozu_xwayland_surface_class(surface: *wlr_xwayland_surface) callconv(.c) ?[*:0]const u8;
pub extern "c" fn miozu_xwayland_surface_title(surface: *wlr_xwayland_surface) callconv(.c) ?[*:0]const u8;
pub extern "c" fn miozu_xwayland_surface_x(surface: *wlr_xwayland_surface) callconv(.c) i16;
pub extern "c" fn miozu_xwayland_surface_y(surface: *wlr_xwayland_surface) callconv(.c) i16;
pub extern "c" fn miozu_xwayland_surface_width(surface: *wlr_xwayland_surface) callconv(.c) u16;
pub extern "c" fn miozu_xwayland_surface_height(surface: *wlr_xwayland_surface) callconv(.c) u16;
pub extern "c" fn miozu_xwayland_surface_map(surface: *wlr_xwayland_surface) callconv(.c) *wl_signal;
pub extern "c" fn miozu_xwayland_surface_unmap(surface: *wlr_xwayland_surface) callconv(.c) *wl_signal;
pub extern "c" fn miozu_xwayland_surface_destroy(surface: *wlr_xwayland_surface) callconv(.c) *wl_signal;
pub extern "c" fn miozu_xwayland_surface_request_configure(surface: *wlr_xwayland_surface) callconv(.c) *wl_signal;
pub extern "c" fn miozu_xwayland_surface_is_fixed_size(surface: *wlr_xwayland_surface) callconv(.c) bool;
pub extern "c" fn miozu_xwayland_surface_has_parent(surface: *wlr_xwayland_surface) callconv(.c) bool;
pub extern "c" fn miozu_xwayland_surface_is_modal(surface: *wlr_xwayland_surface) callconv(.c) bool;
pub extern "c" fn miozu_xwayland_surface_set_geometry(surface: *wlr_xwayland_surface) callconv(.c) *wl_signal;
pub extern "c" fn miozu_xwayland_surface_request_fullscreen(surface: *wlr_xwayland_surface) callconv(.c) *wl_signal;
pub extern "c" fn miozu_xwayland_surface_set_override_redirect(surface: *wlr_xwayland_surface) callconv(.c) *wl_signal;
pub extern "c" fn miozu_xwayland_surface_request_activate(surface: *wlr_xwayland_surface) callconv(.c) *wl_signal;
pub extern "c" fn miozu_xwayland_surface_request_minimize(surface: *wlr_xwayland_surface) callconv(.c) *wl_signal;
pub extern "c" fn miozu_xwayland_surface_fullscreen(surface: *wlr_xwayland_surface) callconv(.c) bool;

/// request_configure event payload (struct wlr_xwayland_surface_configure_event).
pub const wlr_xwayland_surface_configure_event = opaque {};
pub extern "c" fn miozu_xwayland_configure_event_x(e: *wlr_xwayland_surface_configure_event) callconv(.c) i16;
pub extern "c" fn miozu_xwayland_configure_event_y(e: *wlr_xwayland_surface_configure_event) callconv(.c) i16;
pub extern "c" fn miozu_xwayland_configure_event_width(e: *wlr_xwayland_surface_configure_event) callconv(.c) u16;
pub extern "c" fn miozu_xwayland_configure_event_height(e: *wlr_xwayland_surface_configure_event) callconv(.c) u16;
pub extern "wlroots-0.18" fn wlr_xwayland_surface_set_fullscreen(surface: *wlr_xwayland_surface, fullscreen: bool) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_xwayland_surface_set_minimized(surface: *wlr_xwayland_surface, minimized: bool) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_xwayland_or_surface_wants_focus(surface: *const wlr_xwayland_surface) callconv(.c) bool;
pub extern "c" fn miozu_scene_node_destroy_signal(node: *wlr_scene_node) callconv(.c) *wl_signal;

// ── Custom pixel buffer for terminal panes ─────────────────────

pub extern "c" fn miozu_pixel_buffer_create(width: c_int, height: c_int) callconv(.c) ?*wlr_buffer;
pub extern "c" fn miozu_pixel_buffer_data(buffer: *wlr_buffer) callconv(.c) ?[*]u32;
pub extern "c" fn miozu_pixel_buffer_resize(buffer: *wlr_buffer, width: c_int, height: c_int) callconv(.c) bool;

pub const wlr_buffer = opaque {};

pub extern "wlroots-0.18" fn wlr_scene_buffer_create(parent: *wlr_scene_tree, buffer: ?*wlr_buffer) callconv(.c) ?*wlr_scene_buffer;
pub extern "wlroots-0.18" fn wlr_scene_buffer_set_buffer(scene_buffer: *wlr_scene_buffer, buffer: ?*wlr_buffer) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_scene_buffer_set_buffer_with_damage(scene_buffer: *wlr_scene_buffer, buffer: ?*wlr_buffer, damage: ?*anyopaque) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_scene_buffer_set_dest_size(scene_buffer: *wlr_scene_buffer, width: c_int, height: c_int) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_scene_buffer_set_opacity(scene_buffer: *wlr_scene_buffer, opacity: f32) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_buffer_drop(buffer: *wlr_buffer) callconv(.c) void;
pub extern "wlroots-0.18" fn wlr_scene_node_destroy(node: *wlr_scene_node) callconv(.c) void;

/// Input-region test: does the wl_surface accept pointer input at
/// (sx, sy)? Returns false when the surface has an explicitly
/// empty input region — e.g. chromium's content-tile subsurfaces,
/// which expect pointer events to route through the parent toplevel.
/// Without this check, clients that paint-as-multiple-subsurfaces
/// silently drop clicks.
pub extern "wlroots-0.18" fn wlr_surface_point_accepts_input(surface: *wlr_surface, sx: f64, sy: f64) callconv(.c) bool;

/// Pass dirty_y0 = -1 (or dirty_y1 <= dirty_y0) for full-buffer damage.
/// border_thickness = 0 when the pane has no focus border drawn.
pub extern "c" fn miozu_scene_buffer_commit_dirty(
    sb: *wlr_scene_buffer,
    buf: *wlr_buffer,
    fb_w: c_int,
    fb_h: c_int,
    dirty_y0: c_int,
    dirty_y1: c_int,
    border_thickness: c_int,
) callconv(.c) void;

// ── Client surface-tree readback (screenshots) ─────────────────

/// Composite every mapped surface in an xdg-surface tree (root +
/// subsurfaces + popups, rendering order) into a 0xAARRGGBB output
/// buffer at the node-rect origin; the CSD window-geometry offset is
/// subtracted inside the glue. Opaque copy, clipped to dst bounds.
/// Returns the number of surfaces blitted (0 = nothing readable).
pub extern "c" fn miozu_capture_xdg_surface_tree(xdg: *wlr_xdg_surface, dst: [*]u32, dst_w: c_int, dst_h: c_int, dst_x: c_int, dst_y: c_int) callconv(.c) c_int;
/// Plain wl_surface variant (xwayland roots: root + subsurfaces only).
pub extern "c" fn miozu_capture_surface_tree(root: *wlr_surface, dst: [*]u32, dst_w: c_int, dst_h: c_int, dst_x: c_int, dst_y: c_int) callconv(.c) c_int;

// ── Utility: container-of pattern ──────────────────────────────

/// Helper to get the container struct from a wl_listener pointer.
/// Usage: const server = listenerParent(Server, "new_output", listener);
pub fn listenerParent(comptime T: type, comptime field: []const u8, listener: *wl_listener) *T {
    return @fieldParentPtr(field, listener);
}
