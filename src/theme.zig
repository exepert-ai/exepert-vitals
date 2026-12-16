//! The active theme as dvui colours. `apply` switches palette (a theme, in
//! dark or light) and depth level at runtime; the rest of the window reads the
//! colours from here, so a switch shows on the next frame.

const std = @import("std");
const dvui = @import("dvui");
const core = @import("core");

const palette = core.palette;

pub var p: palette.Palette = undefined;
pub var depth: palette.Depth = .tactile;
pub var params: palette.DepthParams = palette.depthParams(.tactile);
pub var theme_index: usize = 0;
pub var dark: bool = true;

// Surfaces, lowest first.
pub var deep: dvui.Color = .black;
pub var base: dvui.Color = .black;
pub var layer1: dvui.Color = .black;
pub var layer2: dvui.Color = .black;
pub var layer3: dvui.Color = .black;
pub var zebra: dvui.Color = .black;
pub var line: dvui.Color = .black;
pub var line_muted: dvui.Color = .black;
pub var line_strong: dvui.Color = .black;
// Text.
pub var text: dvui.Color = .white;
pub var dim: dvui.Color = .white;
pub var faint: dvui.Color = .white;
// Accents and series.
pub var accent: dvui.Color = .white;
pub var accent_dim: dvui.Color = .white;
pub var on_accent: dvui.Color = .black;
pub var gpu: dvui.Color = .white;
pub var wake: dvui.Color = .white;
pub var ok: dvui.Color = .white;
pub var warn: dvui.Color = .white;
pub var danger: dvui.Color = .white;
/// Hover and press overlays (white on dark, black on light).
pub var ink: dvui.Color = .white;

pub fn col(c: palette.Rgba) dvui.Color {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a };
}

/// `c` with `ink` laid over it at `alpha`.
pub fn overlay(c: dvui.Color, alpha: f32) dvui.Color {
    return c.lerp(ink, std.math.clamp(alpha, 0, 1));
}

pub fn apply(index: usize, want_dark: bool, level: palette.Depth) void {
    theme_index = @min(index, palette.sources.len - 1);
    p = palette.forTheme(theme_index, if (want_dark) .dark else .light);
    dark = p.dark;
    depth = level;
    params = palette.depthParams(level);
    deep = col(p.deep);
    base = col(p.base);
    layer1 = col(p.layer1);
    layer2 = col(p.layer2);
    layer3 = col(p.layer3);
    zebra = layer1.lerp(col(p.ink), if (p.dark) 0.025 else 0.025);
    line = col(p.line);
    line_muted = col(p.line_muted);
    line_strong = col(p.line_strong);
    text = col(p.text);
    dim = col(p.muted);
    faint = col(p.faint);
    accent = col(p.accent);
    accent_dim = col(p.accent_dim);
    on_accent = col(p.on_accent);
    gpu = col(p.gpu);
    wake = col(p.wake);
    ok = col(p.ok);
    warn = col(p.warn);
    danger = col(p.danger);
    ink = col(p.ink);
}

const builtin_fonts = dvui.Theme.builtin.adwaita_dark.embedded_fonts;

/// dvui's own theme for its stock widgets (text entries, scroll bars, the
/// floating window), in the active palette.
pub fn dvuiTheme() dvui.Theme {
    const white: dvui.Color = .white;
    const black: dvui.Color = .black;
    return .{
        .name = "EXEPERT Vitals",
        .dark = dark,
        // Bitstream Vera, already inside dvui for its default themes.
        .embedded_fonts = builtin_fonts,
        .font_body = .find(.{ .family = "Vera Sans" }),
        .font_heading = .find(.{ .family = "Vera Sans", .weight = .bold }),
        .font_title = .find(.{ .family = "Vera Sans", .weight = .bold, .size = dvui.Font.DefaultSize + 4 }),
        .font_mono = .find(.{ .family = "Vera Sans Mono" }),

        // Seen on every click, so softer than the accent itself.
        .focus = accent.opacity(0.55),
        .text_select = accent.lerp(layer1, 0.55),
        .fill = layer1,
        .fill_hover = overlay(layer1, p.hover),
        .fill_press = overlay(layer1, p.press),
        .text = text,
        .border = line,

        .control = .{
            .fill = layer2,
            .fill_hover = overlay(layer2, p.hover),
            .fill_press = overlay(layer2, p.press),
            .text = text,
            .text_press = text,
            .border = line_strong,
        },
        .window = .{
            .fill = deep,
            .text = text,
        },
        .highlight = .{
            .fill = accent,
            .fill_hover = accent.lerp(white, 0.15),
            .fill_press = accent.lerp(black, 0.15),
            .text = on_accent,
            .border = accent,
        },
        .err = .{
            .fill = danger.lerp(layer1, 0.8),
            .fill_hover = danger.lerp(layer1, 0.7),
            .fill_press = danger,
            .text = danger,
            .border = danger,
        },
        .app1 = .{ .fill = layer1, .border = line, .text = text },
        .app2 = .{ .text = accent },
        .app3 = .{ .text = dim },
        .corner = .round(@max(4, params.corner - 2)),
    };
}

/// COLORREF (0x00BBGGRR) for the title bar.
pub fn colorRef(c: dvui.Color) u32 {
    return @as(u32, c.r) | (@as(u32, c.g) << 8) | (@as(u32, c.b) << 16);
}
