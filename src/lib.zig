//! libteru — AI-first terminal emulator core library.
//!
//! This is the kernel of teru: a C-ABI compatible library containing
//! all platform-independent terminal emulation logic.
//!
//! Modules:
//!   pty      — Pseudoterminal management (spawn, read, write, resize)
//!   graph    — Process graph (DAG of all processes/agents)
//!   agent    — Agent protocol parser (OSC 9999) and MCP bridge
//!   core     — Terminal state, raw mode, I/O loop
//!   tiling   — Layout engine (master-stack, grid, monocle, floating)
//!   config   — Configuration file parser and plugin hooks
//!   persist  — Session serialization and scrollback compression

pub const Pty = @import("pty/pty.zig").Pty;
pub const RemotePty = @import("pty/pty.zig").RemotePty;
pub const ProcessGraph = @import("graph/ProcessGraph.zig");
pub const protocol = @import("agent/protocol.zig");
pub const HookHandler = @import("agent/HookHandler.zig");
pub const McpServer = @import("agent/McpServer.zig");
pub const McpServerTools = @import("agent/McpServerTools.zig");
pub const McpDispatch = @import("agent/McpDispatch.zig");
pub const McpBridge = @import("agent/McpBridge.zig");
pub const McpTools = @import("agent/McpTools.zig");
pub const McpFramework = @import("agent/McpFramework.zig");
pub const in_band = @import("agent/in_band.zig");
pub const forward = @import("agent/forward.zig");
pub const PaneBackend = @import("agent/PaneBackend.zig");
pub const HookListener = @import("agent/HookListener.zig");
pub const Terminal = @import("core/Terminal.zig");
pub const Grid = @import("core/Grid.zig");
pub const VtParser = @import("core/VtParser.zig");
pub const Pane = @import("core/Pane.zig");
pub const Multiplexer = @import("core/Multiplexer.zig");
pub const Selection = @import("core/Selection.zig");
pub const mouse = @import("input/mouse.zig");
pub const mouse_report = @import("input/mouse_report.zig");
pub const Clipboard = @import("core/Clipboard.zig");
pub const KeyHandler = @import("core/KeyHandler.zig");
pub const SignalManager = @import("core/SignalManager.zig");
pub const UrlDetector = @import("core/UrlDetector.zig");
pub const Session = @import("persist/Session.zig");
pub const Scrollback = @import("persist/Scrollback.zig");
pub const LayoutEngine = @import("tiling/LayoutEngine.zig");
pub const Workspace = @import("tiling/Workspace.zig");
pub const render = @import("render/render.zig");
pub const Compositor = @import("render/Compositor.zig");
pub const Ui = @import("render/Ui.zig");
pub const Config = @import("config/Config.zig");
pub const Hooks = @import("config/Hooks.zig");
pub const Keybinds = @import("config/Keybinds.zig");
pub const LeaderKey = @import("config/LeaderKey.zig");
pub const LeaderDefs = @import("config/LeaderDefs.zig");
pub const SessionDef = @import("config/SessionDef.zig");
pub const WinPty = @import("pty/WinPty.zig");
pub const ipc = @import("server/ipc.zig");
pub const compat = @import("compat.zig");
pub const log = @import("log.zig");
pub const build_options = @import("build_options");
pub const png = @import("png.zig");
pub const keysyms = @import("input/keysyms.zig");
pub const TuiScreen = @import("render/TuiScreen.zig");
pub const TuiRenderer = @import("render/TuiRenderer.zig");
pub const TuiInput = @import("input/TuiInput.zig");

test {
    _ = Pty;
    _ = RemotePty;
    _ = ProcessGraph;
    _ = protocol;
    _ = HookHandler;
    _ = McpServer;
    _ = McpServerTools;
    _ = McpDispatch;
    _ = McpBridge;
    _ = in_band;
    _ = forward;
    _ = PaneBackend;
    _ = HookListener;
    _ = Terminal;
    _ = Grid;
    _ = VtParser;
    _ = Pane;
    _ = Multiplexer;
    _ = Selection;
    _ = mouse;
    _ = mouse_report;
    _ = Clipboard;
    _ = KeyHandler;
    _ = SignalManager;
    _ = UrlDetector;
    _ = Session;
    _ = Scrollback;
    _ = LayoutEngine;
    _ = Workspace;
    _ = render;
    _ = Config;
    _ = Hooks;
    _ = Keybinds;
    _ = SessionDef;
    _ = WinPty;
    _ = ipc;
    _ = png;
    _ = keysyms;
    _ = TuiScreen;
    _ = TuiRenderer;
    _ = TuiInput;
    // Mode-layer helpers (CLI/daemon glue). Referenced only in the test graph
    // so the modes/common.zig regression tests (e.g. multi-pane state-sync
    // re-linking) run under `zig build test` without exposing modes/* as
    // public library API.
    _ = @import("modes/common.zig");
    // Files whose tests nothing above pulls in.
    _ = @import("config/ConfigWatcher.zig");
    _ = @import("config/themes.zig");
    _ = @import("core/ViMode.zig");
    _ = @import("input/MuxLeader.zig");
    _ = @import("server/daemon.zig");
    _ = @import("tiling/layouts.zig");
    _ = @import("tiling/types.zig");
    // The Windows backend's pure helpers (size decoding, modifier masks,
    // event queue, key tables) are tested on every host. Its Win32 calls
    // are only reached from code these tests do not touch.
    _ = @import("platform/windows/platform.zig");
    _ = @import("platform/windows/keyboard.zig");
}
