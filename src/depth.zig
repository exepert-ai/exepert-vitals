//! Depth and touch, after OpenCode's desktop app: its elevation tokens
//! (--v2-elevation-raised, -floating, -input and the button lift). Surfaces
//! are lit from above: a fill a little lighter at the top, a bevel edge (a lit
//! top, a darker ring below) and a soft drop shadow. Buttons are keys: a face
//! over a darker skirt that the face sinks into when pressed, its shadow
//! shrinking as it goes. Wells and tracks are pressed into the surface. How
//! strong all of it is comes from the depth level (Tactile, Soft, Flat) in
//! `theme.params`.
//!
//! Each element is one triangle mesh, drawn in one call (`Mesh`): its
//! shadow, skirt, bevel and face are rounded rectangles tessellated here, and
//! the vertical gradients are vertex colours, which is exact for two stops.
//! Drawn with dvui's own fills, the same element took three to six draw
//! calls and a ramp texture per gradient. dvui's DX11 backend makes new
//! buffers for every draw call and WARP keeps them in its pools: that cost
//! the monitor 3.6 MB in 0.2.0. The text entries and the Settings window are
//! still drawn by dvui (`inset`, `floating`).

const std = @import("std");
const dvui = @import("dvui");
const th = @import("theme.zig");

const Color = dvui.Color;
const Cog = dvui.ColorOrGradient;
const Rect = dvui.Rect.Physical;
const Index = dvui.Vertex.Index;

fn arena() std.mem.Allocator {
    return dvui.currentWindow().arena();
}

fn alpha(c: Color, a: f32) Color {
    return c.opacity(std.math.clamp(a, 0, 1));
}

/// `layer`, which may be translucent, laid over `base`.
fn over(base: Color, layer: Color) Color {
    const a = @as(f32, @floatFromInt(layer.a)) / 255;
    return base.lerp(.{ .r = layer.r, .g = layer.g, .b = layer.b, .a = base.a }, a);
}

// ------------------------------------------------------------ colours

/// Two colours, top to bottom.
pub const Grad = struct {
    top: Color,
    bottom: Color,

    pub fn solid(c: Color) Grad {
        return .{ .top = c, .bottom = c };
    }

    fn at(g: Grad, t: f32) Color {
        return g.top.lerp(g.bottom, std.math.clamp(t, 0, 1));
    }

    /// `top` and `bottom` (translucent layers) laid over the two ends.
    pub fn under(g: Grad, top: Color, bottom: Color) Grad {
        return .{ .top = over(g.top, top), .bottom = over(g.bottom, bottom) };
    }
};

/// A raised face: lighter at the top by the level's gradient.
pub fn lift(c: Color) Grad {
    const g = th.params.gradient;
    if (g <= 0) return .solid(c);
    return .{ .top = c.lerp(.white, g), .bottom = c.lerp(.black, g * 0.35) };
}

/// A pressed-in fill: darker at the top, in shadow.
pub fn sunken(c: Color) Grad {
    const k = th.params.inset;
    if (k <= 0) return .solid(c);
    return .{ .top = c.lerp(.black, @as(f32, if (th.dark) 0.35 else 0.08) * k), .bottom = c };
}

/// The bevel's colours (a lit top edge over a ring that darkens toward the
/// bottom), translucent, to lay over a face.
fn bevelLayer() [2]Color {
    const pr = th.params;
    if (pr.lit <= 0 and pr.ring <= 0) return .{ th.line, th.line };
    if (th.dark) return .{
        alpha(.white, th.p.lit * pr.lit + th.p.ring * pr.ring),
        alpha(.white, th.p.ring * pr.ring * 0.45),
    };
    return .{ alpha(.black, th.p.ring * pr.ring * 0.6), alpha(.black, th.p.ring * pr.ring * 1.5) };
}

/// A pressed-in edge: dark at the top, lit at the bottom.
fn sunkenEdgeLayer() [2]Color {
    const k = th.params.inset;
    if (k <= 0) return .{ th.line_muted, th.line_muted };
    if (th.dark) return .{ alpha(.black, 0.55 * k), alpha(.white, 0.07 * k) };
    return .{ alpha(.black, 0.2 * k), alpha(.white, 0.9 * k) };
}

/// The level's shadow strength, 0 for none.
fn shadowAlpha(strength: f32) f32 {
    if (th.params.shadow <= 0) return 0;
    return std.math.clamp(th.p.shadow * th.params.shadow * strength, 0, 0.9);
}

pub fn corner() f32 {
    return th.params.corner;
}

// ------------------------------------------------------------ the mesh

/// Triangles in the frame's arena, drawn in one call.
pub const Mesh = struct {
    vtx: std.ArrayList(dvui.Vertex) = .empty,
    idx: std.ArrayList(Index) = .empty,
    lo: [2]f32 = .{ std.math.floatMax(f32), std.math.floatMax(f32) },
    hi: [2]f32 = .{ -std.math.floatMax(f32), -std.math.floatMax(f32) },
    failed: bool = false,

    pub fn vertex(m: *Mesh, x: f32, y: f32, c: Color) Index {
        const i: Index = @intCast(m.vtx.items.len);
        m.vtx.append(arena(), .{ .pos = .{ .x = x, .y = y }, .col = .fromColor(c) }) catch {
            m.failed = true;
        };
        m.lo = .{ @min(m.lo[0], x), @min(m.lo[1], y) };
        m.hi = .{ @max(m.hi[0], x), @max(m.hi[1], y) };
        return i;
    }

    pub fn tri(m: *Mesh, a: Index, b: Index, c: Index) void {
        m.idx.appendSlice(arena(), &.{ a, b, c }) catch {
            m.failed = true;
        };
    }

    /// Room for `n` more vertexes under the index type's limit; drawn and
    /// started again otherwise.
    pub fn reserve(m: *Mesh, n: usize) void {
        if (m.vtx.items.len + n >= std.math.maxInt(Index)) m.draw();
    }

    /// Draw everything added, in one call, and start again.
    pub fn draw(m: *Mesh) void {
        defer m.* = .{};
        if (m.failed or m.idx.items.len == 0) return;
        dvui.renderTriangles(.{
            .vertexes = m.vtx.items,
            .indices = m.idx.items,
            .bounds = .{ .x = m.lo[0], .y = m.lo[1], .w = m.hi[0] - m.lo[0], .h = m.hi[1] - m.lo[1] },
        }, null) catch {};
    }

    /// A rounded rectangle (`radius` in physical pixels) filled top to bottom
    /// with `g`, its edge faded to transparent over `fade` physical pixels:
    /// 1 smooths the edge; above 1 the fade starts half a pixel inside and
    /// the rest is outside, as dvui's.
    pub fn rrect(m: *Mesh, r: Rect, radius: f32, g: Grad, fade: f32) void {
        if (!(r.w > 0 and r.h > 0)) return;
        const rad = std.math.clamp(radius, 0, @min(r.w, r.h) / 2);
        const f = @max(fade, 0);
        const h_in: f32 = if (f > 1) 0.5 else f / 2;
        const h_out: f32 = if (f > 1) f - 0.5 else f / 2;
        // Points on each quarter circle: more for larger corners.
        const n: usize = if (rad < 0.5) 0 else @min(8, @as(usize, @intFromFloat(@ceil(rad / 2))));
        const per = n + 1;
        const count = 4 * per;
        m.reserve(1 + 2 * count);

        const span = @max(r.h, 1);
        const ri = @max(rad, h_in);
        const pi = std.math.pi;
        // Clockwise on screen from the top-left corner: centres of the
        // outline's corners and of the inner edge's, the start angle, and the
        // corner's direction for square corners.
        const corners = [4][7]f32{
            .{ r.x + rad, r.y + rad, r.x + ri, r.y + ri, pi, -1, -1 },
            .{ r.x + r.w - rad, r.y + rad, r.x + r.w - ri, r.y + ri, 1.5 * pi, 1, -1 },
            .{ r.x + r.w - rad, r.y + r.h - rad, r.x + r.w - ri, r.y + r.h - ri, 0, 1, 1 },
            .{ r.x + rad, r.y + r.h - rad, r.x + ri, r.y + r.h - ri, 0.5 * pi, -1, 1 },
        };

        const centre = m.vertex(r.x + r.w / 2, r.y + r.h / 2, g.at(0.5));
        const first_in: usize = m.vtx.items.len;
        for (corners) |c| {
            for (0..per) |j| {
                var x = c[2];
                var y = c[3];
                if (n > 0) {
                    const a = c[4] + 0.5 * pi * @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(n));
                    x += @cos(a) * (ri - h_in);
                    y += @sin(a) * (ri - h_in);
                }
                _ = m.vertex(x, y, g.at((y - r.y) / span));
            }
        }
        const first_out: usize = m.vtx.items.len;
        if (f > 0) {
            for (corners) |c| {
                for (0..per) |j| {
                    var x = c[0];
                    var y = c[1];
                    if (n > 0) {
                        const a = c[4] + 0.5 * pi * @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(n));
                        x += @cos(a) * (rad + h_out);
                        y += @sin(a) * (rad + h_out);
                    } else {
                        x += c[5] * h_out;
                        y += c[6] * h_out;
                    }
                    _ = m.vertex(x, y, g.at((y - r.y) / span).opacity(0));
                }
            }
        }
        // The outline runs clockwise on screen; dvui's DX11 backend culls
        // clockwise triangles, so each one is wound the other way.
        for (0..count) |i| {
            const a: Index = @intCast(first_in + i);
            const b: Index = @intCast(first_in + (i + 1) % count);
            m.tri(centre, b, a);
            if (f > 0) {
                const oa: Index = @intCast(first_out + i);
                const ob: Index = @intCast(first_out + (i + 1) % count);
                m.tri(a, ob, oa);
                m.tri(a, b, ob);
            }
        }
    }

    /// The level's drop shadow under `r`, `offset` and `fade` in logical
    /// pixels.
    pub fn shadow(m: *Mesh, r: Rect, radius: f32, s: f32, offset: f32, fade: f32, strength: f32) void {
        const a = shadowAlpha(strength);
        if (a <= 0) return;
        m.rrect(r.offsetPoint(.{ .x = 0, .y = offset * s }), radius, .solid(alpha(.black, a)), fade * s);
    }

    /// A raised face with its bevel: the ring, then the face a pixel inside.
    pub fn raised(m: *Mesh, r: Rect, radius: f32, s: f32, face: Grad) void {
        const b = bevelLayer();
        m.rrect(r, radius, face.under(b[0], b[1]), 1);
        m.rrect(r.insetAll(s), @max(0, radius - s), face, 1);
    }

    /// A well pressed into the surface, filled with `fill`.
    pub fn well(m: *Mesh, r: Rect, radius: f32, s: f32, fill: Color) void {
        const f = sunken(fill);
        const e = sunkenEdgeLayer();
        m.rrect(r, radius, f.under(e[0], e[1]), 1);
        m.rrect(r.insetAll(s), @max(0, radius - s), f, 1);
    }

    /// A raised bar (a meter's fill, a dot): its face and a thin lit line
    /// along the top, where it catches the light.
    pub fn bar(m: *Mesh, r: Rect, radius: f32, s: f32, fill: Color) void {
        m.rrect(r, radius, lift(fill), 1);
        if (th.params.lit <= 0) return;
        const lit: Rect = .{ .x = r.x + radius * 0.5, .y = r.y, .w = @max(0, r.w - radius), .h = @min(s, r.h) };
        m.rrect(lit, 0, .solid(alpha(.white, @as(f32, if (th.dark) 0.22 else 0.5) * th.params.lit)), 0);
    }
};

// ------------------------------------------------------------ surfaces

/// How a `box` is drawn.
pub const Look = union(enum) {
    /// A card or panel (`--v2-elevation-raised`) in this colour.
    raised: Color,
    /// Pressed in (`--v2-elevation-input`): wells, the table header.
    inset: Color,
    /// The header bar: a lifted fill, a line along the bottom, a shadow below.
    bar: Color,
    /// A face and a ring of fixed colours (the monitor's own row).
    tinted: struct { face: Grad, ring: Color },
};

fn cornerOf(o: dvui.Options, default: f32) f32 {
    return if (o.corners) |c| c.tl.radius() else default;
}

/// `dvui.box`, drawn as one mesh under its children: its shadow, bevel and
/// fill. dvui's own background, border and shadow are left off, and the
/// border's pixel becomes padding, so the layout is unchanged.
pub fn box(src: std.builtin.SourceLocation, init: dvui.BoxWidget.InitOptions, opts_in: dvui.Options, look: Look) *dvui.BoxWidget {
    const radius_l = cornerOf(opts_in, switch (look) {
        .raised => th.params.corner,
        .inset => @max(3, th.params.corner * 0.6),
        .bar => 0,
        .tinted => 6,
    });
    var o = opts_in;
    var pad = o.padding orelse dvui.Rect{};
    const edge: f32 = 1;
    switch (look) {
        // The bar's line is along the bottom only.
        .bar => pad.h += edge,
        else => {
            pad.x += edge;
            pad.y += edge;
            pad.w += edge;
            pad.h += edge;
        },
    }
    o.padding = pad;
    o.background = false;
    o.border = .{};
    o.box_shadow = null;
    o.corners = .all(radius_l);
    const b = dvui.box(src, init, o);

    const rs = b.data().borderRectScale();
    if (rs.r.empty()) return b;
    const s = rs.s;
    const radius = radius_l * s;
    var m: Mesh = .{};
    switch (look) {
        .raised => |c| {
            m.shadow(rs.r, radius, s, th.params.offset, th.params.fade, 1.0);
            m.raised(rs.r, radius, s, lift(c));
        },
        .inset => |c| m.well(rs.r, radius, s, c),
        .bar => |c| {
            m.shadow(rs.r, 0, s, th.params.offset * 0.7, th.params.fade, 0.8);
            m.rrect(rs.r, 0, .{ .top = c.lerp(.white, th.params.gradient * 0.5), .bottom = c }, 0);
            m.rrect(.{ .x = rs.r.x, .y = rs.r.y + rs.r.h - s, .w = rs.r.w, .h = s }, 0, .solid(th.line), 0);
        },
        .tinted => |t| {
            m.rrect(rs.r, radius, t.face.under(t.ring, t.ring), 1);
            m.rrect(rs.r.insetAll(s), @max(0, radius - s), t.face, 1);
        },
    }
    m.draw();
    return b;
}

/// A meter: a raised bar for `frac` (0..1) in a well.
pub fn meter(r: Rect, s: f32, frac: f32, color: Color) void {
    if (r.empty()) return;
    var m: Mesh = .{};
    m.well(r, 4 * s, s, th.base);
    if (frac > 0) {
        const pad = s;
        const done: Rect = .{ .x = r.x + pad, .y = r.y + pad, .w = @max((r.w - 2 * pad) * frac, 5 * s), .h = r.h - 2 * pad };
        m.bar(done, 3 * s, s, color);
    }
    m.draw();
}

/// A round lit dot, with a shadow or a soft glow around it.
pub fn dot(r: Rect, s: f32, color: Color, around: enum { shadow, glow }) void {
    var m: Mesh = .{};
    const d = @min(r.w, r.h);
    switch (around) {
        .shadow => m.shadow(r, d / 2, s, 1, 2, 0.8),
        .glow => m.rrect(r.insetAll(-2.5 * s), d, .solid(color.opacity(0.22)), 3 * s),
    }
    m.bar(r, d / 2, s, color);
    m.draw();
}

// ------------------------------------------------------------ dvui-drawn

/// Top to bottom, for dvui's own fills. The stops live in the frame's arena.
pub fn vgrad(top: Color, bottom: Color) Cog {
    if (top.r == bottom.r and top.g == bottom.g and top.b == bottom.b and top.a == bottom.a) return .{ .color = top };
    const stops = arena().alloc(dvui.Gradient.Stop, 2) catch return .{ .color = bottom };
    stops[0] = .{ .color = top, .offset = 0 };
    stops[1] = .{ .color = bottom, .offset = 1 };
    return .{ .gradient = .{ .linear = .{ .stops = stops, .angle_degrees = 90 } } };
}

fn cog(g: Grad) Cog {
    return vgrad(g.top, g.bottom);
}

pub fn shadow(offset: f32, fade: f32, strength: f32) ?dvui.Options.BoxShadow {
    const a = shadowAlpha(strength);
    if (a <= 0) return null;
    return .{ .color = .black, .offset = .{ .x = 0, .y = offset }, .fade = fade, .alpha = a };
}

/// Options for a floating surface drawn by dvui (`--v2-elevation-floating`):
/// the Settings window.
pub fn floating(o_in: dvui.Options) dvui.Options {
    var o = o_in;
    const b = bevelLayer();
    o.background = true;
    o.color_fill = cog(lift(th.layer2));
    o.color_border = vgrad(b[0], b[1]);
    o.border = o.border orelse .all(1);
    o.corners = o.corners orelse .all(th.params.corner + 2);
    o.box_shadow = shadow(th.params.float_offset, th.params.float_fade, 1.15);
    return o;
}

/// Options for a well drawn by dvui: the text entries.
pub fn inset(o_in: dvui.Options) dvui.Options {
    var o = o_in;
    const e = sunkenEdgeLayer();
    o.background = true;
    o.color_fill = cog(sunken(th.base));
    o.color_border = vgrad(e[0], e[1]);
    o.border = o.border orelse .all(1);
    o.corners = o.corners orelse .all(@max(3, th.params.corner * 0.6));
    return o;
}

// ------------------------------------------------------------ controls

pub const Kind = enum { neutral, accent, ghost, danger };

pub const ButtonOpts = struct {
    kind: Kind = .neutral,
    /// A chosen segment: raised and in the accent colour.
    selected: bool = false,
    icon: ?struct { name: []const u8, tvg: []const u8 } = null,
    grayed: bool = false,
};

/// A key: a face over a darker skirt (the travel), lit at the top, with a
/// drop shadow. Pressed, the face sinks by the travel and the shadow shrinks;
/// hovered, it brightens (faded in and out by dvui).
pub fn button(src: std.builtin.SourceLocation, label: []const u8, bo: ButtonOpts, opts_in: dvui.Options) bool {
    var opts = opts_in;
    const radius_l = cornerOf(opts_in, @max(4, th.params.corner - 3));
    opts.background = false;
    opts.border = .all(0);
    opts.padding = opts.padding orelse .{ .x = 12, .y = 5, .w = 12, .h = 5 };
    opts.margin = opts.margin orelse .{ .x = 3, .y = 1, .w = 3, .h = 1 };
    opts.corners = .all(radius_l);
    var bw: dvui.ButtonWidget = undefined;
    bw.init(src, .{ .grayed = bo.grayed }, opts);
    bw.processEvents();
    const pressed = bw.pressed() and !bo.grayed;
    const hover_t = if (bo.grayed) 0 else dvui.hoverFade(bw.data().id, bw.hovered());
    const solid = bo.kind != .ghost or bo.selected;
    const travel = if (solid) th.params.travel else 0;

    const rs = bw.data().borderRectScale();
    const s = rs.s;
    const radius = radius_l * s;
    const base_face: Color = switch (bo.kind) {
        .accent => th.accent,
        .danger => th.danger.lerp(th.layer2, 0.72),
        .neutral, .ghost => if (bo.selected) th.layer3 else th.layer2,
    };
    var face_c = base_face;
    if (hover_t > 0) face_c = if (bo.kind == .accent) face_c.lerp(.white, 0.12 * hover_t) else th.overlay(face_c, th.p.hover * hover_t);
    if (pressed) face_c = if (bo.kind == .accent) face_c.lerp(.black, 0.12) else th.overlay(face_c, th.p.press);

    if (!rs.r.empty() and (solid or hover_t > 0 or pressed)) {
        var m: Mesh = .{};
        const t = travel * s;
        var face = rs.r;
        if (solid) {
            const off = if (pressed) @max(0.5, th.params.offset - travel) else th.params.offset;
            m.shadow(rs.r, radius, s, off, th.params.fade * 0.6, if (pressed) 0.55 else 0.85);
            // The skirt: the key's side, seen below the face while it is up.
            if (t > 0) {
                m.rrect(rs.r, radius, .solid(base_face.lerp(.black, @as(f32, if (th.dark) 0.5 else 0.28))), 1);
                face.h -= t;
                if (pressed) face.y += t;
            }
            const fg = lift(face_c);
            if (bo.kind == .accent) {
                m.rrect(face, radius, fg.under(alpha(.white, 0.45 * th.params.lit), alpha(.black, 0.25)), 1);
                m.rrect(face.insetAll(s), @max(0, radius - s), fg, 1);
            } else {
                m.raised(face, radius, s, fg);
            }
        } else {
            // A ghost key shows only while hovered or pressed, fading in.
            m.rrect(face, radius, .solid(face_c.opacity(if (pressed) 1 else hover_t)), 1);
        }
        m.draw();
    }

    // The label rides on the face: centred in it, up or down.
    const lm: dvui.Rect = if (pressed) .{ .x = 0, .y = travel, .w = 0, .h = 0 } else .{ .x = 0, .y = 0, .w = 0, .h = travel };
    const text_c: Color = switch (bo.kind) {
        .accent => th.on_accent,
        .danger => th.danger,
        .neutral => if (bo.selected) th.accent else th.text,
        .ghost => if (bo.selected) th.accent else if (hover_t > 0.5) th.text else th.dim,
    };
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_x = 0.5, .gravity_y = 0.5, .margin = lm, .padding = .all(0) });
    if (bo.icon) |ic| {
        dvui.icon(@src(), ic.name, ic.tvg, .{ .fill_color = .{ .color = text_c }, .stroke_color = .transparent }, .{
            .gravity_y = 0.5,
            .min_size_content = .{ .w = 14, .h = 14 },
            .margin = .{ .x = 0, .y = 0, .w = if (label.len > 0) 6 else 0, .h = 0 },
        });
    }
    if (label.len > 0) {
        dvui.labelNoFmt(@src(), label, .{ .align_x = 0.5, .align_y = 0.5 }, .{
            .color_text = .{ .color = text_c },
            .font = opts_in.font,
            .padding = .all(0),
            .gravity_y = 0.5,
        });
    }
    row.deinit();
    bw.drawFocus();
    const clicked = bw.clicked() and !bo.grayed;
    bw.deinit();
    return clicked;
}

pub fn Choice(comptime T: type) type {
    return struct { value: T, label: []const u8 };
}

/// A row of keys in a well; the chosen one is raised. Returns true when the
/// choice changed.
pub fn segmented(src: std.builtin.SourceLocation, comptime T: type, value: *T, choices: []const Choice(T), opts: dvui.Options) bool {
    var o = opts;
    o.padding = o.padding orelse .all(2);
    var track = box(src, .{ .dir = .horizontal }, o, .{ .inset = th.base });
    defer track.deinit();
    var changed = false;
    for (choices, 0..) |c, i| {
        const sel = std.meta.eql(value.*, c.value);
        if (button(@src(), c.label, .{ .kind = .ghost, .selected = sel }, .{
            .id_extra = i,
            .margin = .{ .x = 1, .y = 1, .w = 1, .h = 1 },
            .padding = .{ .x = 11, .y = 4, .w = 11, .h = 4 },
        })) {
            if (!sel) {
                value.* = c.value;
                changed = true;
            }
        }
    }
    return changed;
}

/// A switch: a pressed-in track that fills with the accent, and a raised knob
/// that slides across. Returns true when it was flipped.
pub fn toggle(src: std.builtin.SourceLocation, value: *bool, label: []const u8, opts_in: dvui.Options) bool {
    var opts = opts_in;
    opts.background = false;
    opts.border = .all(0);
    opts.padding = opts.padding orelse .{ .x = 2, .y = 3, .w = 6, .h = 3 };
    opts.margin = opts.margin orelse .all(1);
    var bw: dvui.ButtonWidget = undefined;
    bw.init(src, .{}, opts);
    bw.processEvents();
    const clicked = bw.clicked();
    if (clicked) value.* = !value.*;
    const hover_t = dvui.hoverFade(bw.data().id, bw.hovered());
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .padding = .all(0) });
        defer row.deinit();
        {
            var trk = dvui.box(@src(), .{}, .{ .min_size_content = .{ .w = 34, .h = 18 }, .gravity_y = 0.5, .margin = .{ .x = 0, .y = 0, .w = 10, .h = 0 } });
            defer trk.deinit();
            const rs = trk.data().contentRectScale();
            const r = rs.r;
            const s = rs.s;
            if (!r.empty()) {
                const on = dvui.stateFade(bw.data().id, "_on", value.*, 0.14);
                var m: Mesh = .{};
                m.well(r, r.h / 2, s, th.base.lerp(th.accent, on * 0.85));
                const pad = 2 * s;
                const d = r.h - 2 * pad;
                const knob: Rect = .{ .x = r.x + pad + (r.w - d - 2 * pad) * on, .y = r.y + pad, .w = d, .h = d };
                const knob_c = if (th.dark) th.layer3.lerp(.white, 0.55 + 0.2 * hover_t) else Color.white;
                m.shadow(knob, d / 2, s, 1, 2, 0.8);
                m.raised(knob, d / 2, s, lift(knob_c));
                m.draw();
            }
        }
        if (label.len > 0) dvui.labelNoFmt(@src(), label, .{}, .{ .color_text = .{ .color = th.text }, .gravity_y = 0.5, .padding = .all(0) });
    }
    bw.drawFocus();
    bw.deinit();
    return clicked;
}
