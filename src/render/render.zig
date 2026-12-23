//! Rendering subsystem for teru.
//!
//! Two-tier rendering architecture:
//!   CPU  — SIMD software raster + X11 SHM (primary, works everywhere)
//!   TTY  — VT output to host terminal (SSH, server, container, --raw mode)

pub const SoftwareRenderer = @import("software.zig").SoftwareRenderer;
pub const FontAtlas = @import("FontAtlas.zig");
pub const GlyphInfo = FontAtlas.GlyphInfo;

pub const tier = @import("tier.zig");
pub const RenderTier = tier.RenderTier;
pub const detectTier = tier.detectTier;

pub const BarWidget = @import("BarWidget.zig");
pub const BarRenderer = @import("BarRenderer.zig");
pub const PushWidget = @import("PushWidget.zig");
pub const Ui = @import("Ui.zig");
pub const Keycaps = @import("Keycaps.zig");

test {
    _ = @import("software.zig");
    _ = FontAtlas;
    _ = @import("FontSynth.zig");
    _ = @import("GlyphCache.zig");
    _ = @import("FallbackFonts.zig");
    _ = tier;
    _ = BarWidget;
    _ = BarRenderer;
    _ = PushWidget;
    _ = Keycaps;
}
