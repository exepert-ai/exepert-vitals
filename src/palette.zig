//! Colour themes as plain data: no GUI. A theme is fifteen colour roles in
//! dark and light (OpenCode's terminal theme roles); `build` turns one mode of
//! them into a full palette with layered surfaces (each a little lighter as it
//! rises, as OpenCode's desktop app does), lines, readable text and the depth
//! numbers the window draws its bevels and shadows from.

const std = @import("std");
const gen = @import("themes_gen.zig");

pub const Rgba = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    pub const white: Rgba = .{ .r = 255, .g = 255, .b = 255 };
    pub const black: Rgba = .{ .r = 0, .g = 0, .b = 0 };

    /// 0xRRGGBBAA: what tools/gen-themes.mjs writes (no parsing at compile time).
    pub fn u(v: u32) Rgba {
        return .{ .r = @truncate(v >> 24), .g = @truncate(v >> 16), .b = @truncate(v >> 8), .a = @truncate(v) };
    }

    /// "#rgb", "#rrggbb" or "#rrggbbaa", checked at compile time.
    pub fn hex(comptime s: []const u8) Rgba {
        comptime {
            @setEvalBranchQuota(20_000);
            return parse(s) orelse @compileError("not a colour: " ++ s);
        }
    }

    pub fn parse(s: []const u8) ?Rgba {
        if (s.len == 0 or s[0] != '#') return null;
        const h = s[1..];
        const nib = struct {
            fn f(c: u8) ?u8 {
                return std.fmt.charToDigit(c, 16) catch null;
            }
        }.f;
        switch (h.len) {
            3 => return .{
                .r = (nib(h[0]) orelse return null) * 17,
                .g = (nib(h[1]) orelse return null) * 17,
                .b = (nib(h[2]) orelse return null) * 17,
            },
            6, 8 => {
                var v: [4]u8 = .{ 0, 0, 0, 255 };
                var i: usize = 0;
                while (i < h.len / 2) : (i += 1) {
                    v[i] = (nib(h[2 * i]) orelse return null) * 16 + (nib(h[2 * i + 1]) orelse return null);
                }
                return .{ .r = v[0], .g = v[1], .b = v[2], .a = v[3] };
            },
            else => return null,
        }
    }

    /// Straight blend in sRGB, `t` of the way from `a` to `b`.
    pub fn mix(a: Rgba, b: Rgba, t: f32) Rgba {
        const k = std.math.clamp(t, 0, 1);
        const f = struct {
            fn ch(x: u8, y: u8, kk: f32) u8 {
                const v = @as(f32, @floatFromInt(x)) + (@as(f32, @floatFromInt(y)) - @as(f32, @floatFromInt(x))) * kk;
                return @intFromFloat(@round(std.math.clamp(v, 0, 255)));
            }
        }.ch;
        return .{ .r = f(a.r, b.r, k), .g = f(a.g, b.g, k), .b = f(a.b, b.b, k), .a = f(a.a, b.a, k) };
    }

    pub fn eql(a: Rgba, b: Rgba) bool {
        return a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a;
    }

    /// WCAG relative luminance, 0 (black) to 1 (white).
    pub fn luminance(c: Rgba) f64 {
        const lin = struct {
            fn f(x: u8) f64 {
                const v = @as(f64, @floatFromInt(x)) / 255.0;
                return if (v <= 0.04045) v / 12.92 else std.math.pow(f64, (v + 0.055) / 1.055, 2.4);
            }
        }.f;
        return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b);
    }

    /// Distance in RGB, 0 to about 441.
    pub fn distance(a: Rgba, b: Rgba) f32 {
        const d = struct {
            fn f(x: u8, y: u8) f32 {
                const v = @as(f32, @floatFromInt(x)) - @as(f32, @floatFromInt(y));
                return v * v;
            }
        }.f;
        return @sqrt(d(a.r, b.r) + d(a.g, b.g) + d(a.b, b.b));
    }
};

/// WCAG contrast ratio, 1 to 21.
pub fn contrast(a: Rgba, b: Rgba) f64 {
    const la = a.luminance();
    const lb = b.luminance();
    return (@max(la, lb) + 0.05) / (@min(la, lb) + 0.05);
}

/// OpenCode's terminal theme roles, in one mode.
pub const Roles = struct {
    primary: Rgba,
    secondary: Rgba,
    accent: Rgba,
    err: Rgba,
    warning: Rgba,
    success: Rgba,
    info: Rgba,
    text: Rgba,
    text_muted: Rgba,
    background: Rgba,
    background_panel: Rgba,
    background_element: Rgba,
    border: Rgba,
    border_active: Rgba,
    border_subtle: Rgba,
};

pub const Source = struct {
    id: []const u8,
    name: []const u8,
    dark: Roles,
    light: Roles,
};

pub const Mode = enum { dark, light };

/// Everything the window draws with.
pub const Palette = struct {
    dark: bool,
    /// Surfaces, lowest first: the canvas, the base, then layers 1 to 3,
    /// each a step up (lighter in dark; white cards over grey in light).
    deep: Rgba,
    base: Rgba,
    layer1: Rgba,
    layer2: Rgba,
    layer3: Rgba,
    line: Rgba,
    line_muted: Rgba,
    line_strong: Rgba,
    text: Rgba,
    muted: Rgba,
    faint: Rgba,
    /// CPU, memory and the app's own accents.
    accent: Rgba,
    accent_dim: Rgba,
    on_accent: Rgba,
    /// The GPU and wake-up series, kept apart from the accent.
    gpu: Rgba,
    wake: Rgba,
    ok: Rgba,
    warn: Rgba,
    danger: Rgba,
    /// Hover and press overlays are `ink` at these alphas: white on dark,
    /// black on light (OpenCode's overlay-simple-overlay-hover/-pressed).
    ink: Rgba,
    hover: f32,
    press: f32,
    /// The lit top edge is white at `lit`; the ring is `ring_ink` at `ring`;
    /// drop shadows are black at `shadow` (OpenCode's --v2-elevation-raised).
    lit: f32,
    ring_ink: Rgba,
    ring: f32,
    shadow: f32,
};

fn above(c: Rgba, lower: Rgba, toward: Rgba, step: f32) Rgba {
    return if (c.luminance() > lower.luminance() + 0.004) c else Rgba.mix(lower, toward, step);
}

fn below(c: Rgba, upper: Rgba, toward: Rgba, step: f32) Rgba {
    return if (c.luminance() + 0.004 < upper.luminance()) c else Rgba.mix(upper, toward, step);
}

/// `c` moved toward `toward` until it reads at `ratio` against `bg`.
fn readable(c: Rgba, bg: Rgba, ratio: f64, toward: Rgba) Rgba {
    var t: f32 = 0;
    var out = c;
    while (t <= 1.0001) : (t += 0.04) {
        out = Rgba.mix(c, toward, t);
        if (contrast(out, bg) >= ratio) return out;
    }
    return out;
}

/// The first candidate that does not look like any colour in `taken`.
fn distinct(candidates: []const Rgba, taken: []const Rgba) Rgba {
    for (candidates) |c| {
        const clash = for (taken) |t| {
            if (Rgba.distance(c, t) < 90) break true;
        } else false;
        if (!clash) return c;
    }
    return candidates[0];
}

pub fn build(r: Roles) Palette {
    const white: Rgba = .white;
    const black: Rgba = .black;
    const dark = r.background.luminance() < 0.2;
    var p: Palette = undefined;
    p.dark = dark;
    const up = if (dark) white else black;
    if (dark) {
        p.deep = Rgba.mix(r.background, black, 0.35);
        p.base = r.background;
        p.layer1 = above(r.background_panel, p.base, white, 0.05);
        p.layer2 = above(r.background_element, p.layer1, white, 0.045);
        p.layer3 = above(Rgba.mix(p.layer2, white, 0.06), p.layer2, white, 0.06);
    } else {
        p.deep = Rgba.mix(r.background, black, 0.07);
        p.base = Rgba.mix(r.background, black, 0.035);
        p.layer1 = Rgba.mix(r.background, white, 0.6);
        p.layer2 = Rgba.mix(r.background, white, 0.85);
        p.layer3 = white;
        p.deep = below(p.deep, p.base, black, 0.035);
    }
    p.line = Rgba.mix(p.layer1, r.border_subtle, 0.75);
    if (contrast(p.line, p.layer1) < 1.25) p.line = Rgba.mix(p.layer1, up, 0.16);
    p.line_muted = Rgba.mix(p.layer1, p.line, 0.6);
    p.line_strong = readable(r.border, p.layer1, 1.6, up);

    p.text = readable(readable(r.text, p.layer1, 4.5, up), p.base, 4.5, up);
    p.muted = readable(r.text_muted, p.layer1, 3.2, up);
    p.faint = readable(Rgba.mix(p.muted, p.layer1, 0.4), p.layer1, 2.0, up);

    p.accent = readable(readable(r.primary, p.layer1, 3.0, up), p.deep, 3.0, up);
    p.accent_dim = Rgba.mix(p.accent, p.layer1, 0.45);
    p.on_accent = if (contrast(black, p.accent) >= contrast(white, p.accent)) Rgba.mix(black, p.accent, 0.12) else white;

    const gpu_raw = distinct(&.{ r.info, r.secondary, r.accent, r.success, r.warning }, &.{p.accent});
    p.gpu = readable(gpu_raw, p.layer1, 3.0, up);
    const wake_raw = distinct(&.{ r.secondary, r.accent, r.warning, r.info, r.err }, &.{ p.accent, p.gpu });
    p.wake = readable(wake_raw, p.layer1, 3.0, up);
    p.ok = readable(r.success, p.layer1, 3.0, up);
    p.warn = readable(r.warning, p.layer1, 3.0, up);
    p.danger = readable(r.err, p.layer1, 3.0, up);

    if (dark) {
        p.ink = white;
        p.hover = 0.06;
        p.press = 0.11;
        p.lit = 0.10;
        p.ring_ink = white;
        p.ring = 0.10;
        p.shadow = 0.55;
    } else {
        p.ink = black;
        p.hover = 0.045;
        p.press = 0.09;
        p.lit = 0.85;
        p.ring_ink = black;
        p.ring = 0.10;
        p.shadow = 0.16;
    }
    return p;
}

// ------------------------------------------------------------ depth

pub const Depth = enum { tactile, soft, flat };

/// How strongly surfaces are lifted and pressed. The alphas multiply the
/// palette's `lit`, `ring` and `shadow`; lengths are in natural pixels.
pub const DepthParams = struct {
    /// How much lighter the top of a raised fill is than its bottom.
    gradient: f32,
    lit: f32,
    ring: f32,
    shadow: f32,
    offset: f32,
    fade: f32,
    float_offset: f32,
    float_fade: f32,
    /// How far a pressed control's content moves down.
    travel: f32,
    corner: f32,
    /// How deep wells and tracks look (0: flush).
    inset: f32,
};

pub fn depthParams(d: Depth) DepthParams {
    return switch (d) {
        .tactile => .{ .gradient = 0.085, .lit = 1.5, .ring = 1.2, .shadow = 1.35, .offset = 3, .fade = 7, .float_offset = 12, .float_fade = 26, .travel = 2, .corner = 10, .inset = 1.0 },
        .soft => .{ .gradient = 0.04, .lit = 1.0, .ring = 1.0, .shadow = 1.0, .offset = 2, .fade = 4, .float_offset = 8, .float_fade = 16, .travel = 1, .corner = 8, .inset = 0.7 },
        .flat => .{ .gradient = 0, .lit = 0, .ring = 0, .shadow = 0, .offset = 0, .fade = 0, .float_offset = 0, .float_fade = 0, .travel = 0, .corner = 6, .inset = 0 },
    };
}

// ------------------------------------------------------------ the themes

/// EXEPERT's own look: lime on near-black, as on the org's profile.
pub const exepert: Source = .{
    .id = "exepert",
    .name = "EXEPERT",
    .dark = .{
        .primary = .hex("#c8f000"),
        .secondary = .hex("#ff2bd6"),
        .accent = .hex("#ffb020"),
        .err = .hex("#ff4d5e"),
        .warning = .hex("#ffb020"),
        .success = .hex("#c8f000"),
        .info = .hex("#00e5ff"),
        .text = .hex("#dbe4cf"),
        .text_muted = .hex("#8b9a7e"),
        .background = .hex("#070907"),
        .background_panel = .hex("#0f140e"),
        .background_element = .hex("#151c13"),
        .border = .hex("#2c3822"),
        .border_active = .hex("#6f8500"),
        .border_subtle = .hex("#222b1b"),
    },
    .light = .{
        .primary = .hex("#5e7d00"),
        .secondary = .hex("#b0108f"),
        .accent = .hex("#a86100"),
        .err = .hex("#c62a3a"),
        .warning = .hex("#9a5b00"),
        .success = .hex("#4b7a00"),
        .info = .hex("#00778f"),
        .text = .hex("#141a0f"),
        .text_muted = .hex("#55613f"),
        .background = .hex("#eef2e6"),
        .background_panel = .hex("#ffffff"),
        .background_element = .hex("#ffffff"),
        .border = .hex("#bfcaa9"),
        .border_active = .hex("#5e7d00"),
        .border_subtle = .hex("#dfe6d2"),
    },
};

/// OpenCode's desktop app (its v2 tokens, from anomalyco/rune's
/// themes/opencode/assets/theme.json, MIT): neutral greys and blue.
pub const opencode_desktop: Source = .{
    .id = "opencode-desktop",
    .name = "OpenCode Desktop",
    .dark = .{
        .primary = .hex("#a2bcff"),
        .secondary = .hex("#7698fd"),
        .accent = .hex("#3b5cf6"),
        .err = .hex("#f17471"),
        .warning = .hex("#f2cf76"),
        .success = .hex("#6bd586"),
        .info = .hex("#7698fd"),
        .text = .hex("#fafafa"),
        .text_muted = .hex("#aeaeae"),
        .background = .hex("#161616"),
        .background_panel = .hex("#242424"),
        .background_element = .hex("#2e2e2e"),
        .border = .hex("#4f4f4f"),
        .border_active = .hex("#a2bcff"),
        .border_subtle = .hex("#3a3a3a"),
    },
    .light = .{
        .primary = .hex("#3b5cf6"),
        .secondary = .hex("#3250df"),
        .accent = .hex("#3b5cf6"),
        .err = .hex("#b82d35"),
        .warning = .hex("#cb9f34"),
        .success = .hex("#198b43"),
        .info = .hex("#3250df"),
        .text = .hex("#161616"),
        .text_muted = .hex("#5c5c5c"),
        .background = .hex("#f2f2f2"),
        .background_panel = .hex("#fafafa"),
        .background_element = .hex("#ffffff"),
        .border = .hex("#cccccc"),
        .border_active = .hex("#3b5cf6"),
        .border_subtle = .hex("#e5e5e5"),
    },
};

pub const sources = [_]Source{ exepert, opencode_desktop } ++ gen.themes;
pub const default_id = exepert.id;
pub const source_commit = gen.source_commit;

pub fn indexOf(id: []const u8) ?usize {
    for (sources, 0..) |s, i| {
        if (std.mem.eql(u8, s.id, id)) return i;
    }
    return null;
}

pub fn forTheme(index: usize, mode: Mode) Palette {
    const s = &sources[@min(index, sources.len - 1)];
    return build(if (mode == .dark) s.dark else s.light);
}

// ------------------------------------------------------------ tests

test "hex colours parse" {
    try std.testing.expect(Rgba.eql(Rgba.parse("#c8f000").?, .{ .r = 0xc8, .g = 0xf0, .b = 0 }));
    try std.testing.expect(Rgba.eql(Rgba.parse("#fff").?, .white));
    try std.testing.expectEqual(@as(u8, 0x80), Rgba.parse("#00000080").?.a);
    try std.testing.expect(Rgba.parse("c8f000") == null);
    try std.testing.expect(Rgba.parse("#c8f00") == null);
    try std.testing.expect(Rgba.parse("#zzzzzz") == null);
}

test "contrast follows WCAG" {
    try std.testing.expectApproxEqAbs(@as(f64, 21), contrast(.black, .white), 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 1), contrast(.white, .white), 0.0001);
}

test "theme ids are unique and the default is first" {
    try std.testing.expectEqualStrings("exepert", sources[0].id);
    for (sources, 0..) |a, i| {
        for (sources[i + 1 ..]) |b| try std.testing.expect(!std.mem.eql(u8, a.id, b.id));
    }
    try std.testing.expect(sources.len >= 30);
    try std.testing.expectEqual(@as(?usize, 1), indexOf("opencode-desktop"));
    try std.testing.expect(indexOf("tokyonight") != null);
    try std.testing.expect(indexOf("no-such-theme") == null);
}

test "every theme builds a readable, layered palette in both modes" {
    for (sources) |s| {
        for ([_]Mode{ .dark, .light }) |mode| {
            const p = build(if (mode == .dark) s.dark else s.light);
            errdefer std.debug.print("theme {s} ({t})\n", .{ s.id, mode });
            try std.testing.expect(contrast(p.text, p.base) >= 4.5);
            try std.testing.expect(contrast(p.text, p.layer1) >= 4.5);
            try std.testing.expect(contrast(p.muted, p.layer1) >= 3.0);
            try std.testing.expect(contrast(p.accent, p.layer1) >= 3.0);
            try std.testing.expect(contrast(p.danger, p.layer1) >= 3.0);
            try std.testing.expect(contrast(p.on_accent, p.accent) >= 3.0);
            if (p.dark) {
                // Each surface a step lighter than the one below it.
                try std.testing.expect(p.deep.luminance() <= p.base.luminance());
                try std.testing.expect(p.base.luminance() < p.layer1.luminance());
                try std.testing.expect(p.layer1.luminance() < p.layer2.luminance());
                try std.testing.expect(p.layer2.luminance() < p.layer3.luminance());
            } else {
                // White cards over a grey canvas.
                try std.testing.expect(p.deep.luminance() < p.layer1.luminance());
                try std.testing.expect(p.base.luminance() < p.layer1.luminance());
            }
        }
    }
}

test "the series colours stay apart from the accent" {
    const p = forTheme(0, .dark);
    try std.testing.expect(Rgba.distance(p.gpu, p.accent) >= 90);
    try std.testing.expect(Rgba.distance(p.wake, p.accent) >= 90);
    try std.testing.expect(Rgba.distance(p.wake, p.gpu) >= 90);
}

test "flat depth draws no bevel, gradient or shadow; tactile is the strongest" {
    const f = depthParams(.flat);
    try std.testing.expectEqual(@as(f32, 0), f.gradient + f.lit + f.ring + f.shadow + f.offset + f.fade + f.travel + f.inset);
    const t = depthParams(.tactile);
    const s = depthParams(.soft);
    try std.testing.expect(t.shadow > s.shadow and t.travel > s.travel and t.gradient > s.gradient);
}
