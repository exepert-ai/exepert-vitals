//! Depth and touch, after OpenCode's desktop app: its elevation tokens
//! (--v2-elevation-raised, -floating, -input and the button lift) drawn with
//! dvui's gradients and box shadows. Surfaces are lit from above: a fill a
//! little lighter at the top, a bevel edge (a lit top, a darker ring below) and
//! a soft drop shadow. Buttons are keys: a face over a darker skirt that the
//! face sinks into when pressed, its shadow shrinking as it goes. Wells and
//! tracks are pressed into the surface. How strong all of it is comes from the
//! depth level (Tactile, Soft, Flat) in `theme.params`.

const std = @import("std");
const dvui = @import("dvui");
const th = @import("theme.zig");

const Color = dvui.Color;
const Cog = dvui.ColorOrGradient;

fn arena() std.mem.Allocator {
    return dvui.currentWindow().arena();
}

fn same(a: Color, b: Color) bool {
    return a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a;
}

/// Top to bottom. The stops live in the frame's arena, as long as the frame.
pub fn vgrad(top: Color, bottom: Color) Cog {
    if (same(top, bottom)) return .{ .color = top };
    const stops = arena().alloc(dvui.Gradient.Stop, 2) catch return .{ .color = bottom };
    stops[0] = .{ .color = top, .offset = 0 };
    stops[1] = .{ .color = bottom, .offset = 1 };
    return .{ .gradient = .{ .linear = .{ .stops = stops, .angle_degrees = 90 } } };
}

fn alpha(c: Color, a: f32) Color {
    return c.opacity(std.math.clamp(a, 0, 1));
}

/// A raised fill: lighter at the top by the level's gradient.
pub fn liftFill(c: Color) Cog {
    const g = th.params.gradient;
    if (g <= 0) return .{ .color = c };
    return vgrad(c.lerp(.white, g), c.lerp(.black, g * 0.35));
}

/// The bevel: a lit top edge over a ring that darkens toward the bottom.
pub fn bevel() Cog {
    const pr = th.params;
    if (pr.lit <= 0 and pr.ring <= 0) return .{ .color = th.line };
    if (th.dark) {
        return vgrad(alpha(.white, th.p.lit * pr.lit + th.p.ring * pr.ring), alpha(.white, th.p.ring * pr.ring * 0.45));
    }
    return vgrad(alpha(.black, th.p.ring * pr.ring * 0.6), alpha(.black, th.p.ring * pr.ring * 1.5));
}

/// A pressed-in edge: dark at the top (in shadow), lit at the bottom.
pub fn sunkenEdge() Cog {
    const k = th.params.inset;
    if (k <= 0) return .{ .color = th.line_muted };
    if (th.dark) return vgrad(alpha(.black, 0.55 * k), alpha(.white, 0.07 * k));
    return vgrad(alpha(.black, 0.2 * k), alpha(.white, 0.9 * k));
}

pub fn sunkenFill(c: Color) Cog {
    const k = th.params.inset;
    if (k <= 0) return .{ .color = c };
    return vgrad(c.lerp(.black, @as(f32, if (th.dark) 0.35 else 0.08) * k), c);
}

pub fn shadow(offset: f32, fade: f32, strength: f32) ?dvui.Options.BoxShadow {
    if (th.params.shadow <= 0) return null;
    return .{
        .color = .black,
        .offset = .{ .x = 0, .y = offset },
        .fade = fade,
        .alpha = std.math.clamp(th.p.shadow * th.params.shadow * strength, 0, 0.9),
    };
}

pub fn corner() f32 {
    return th.params.corner;
}

/// Options for a raised surface (`--v2-elevation-raised`): cards and panels.
pub fn raised(o_in: dvui.Options) dvui.Options {
    return surface(o_in, th.layer1, false);
}

/// Options for a floating surface (`--v2-elevation-floating`/`-overlay`):
/// dialogs and menus.
pub fn floating(o_in: dvui.Options) dvui.Options {
    return surface(o_in, th.layer2, true);
}

pub fn surface(o_in: dvui.Options, fill: Color, float: bool) dvui.Options {
    var o = o_in;
    o.background = true;
    o.color_fill = liftFill(fill);
    o.color_border = bevel();
    o.border = o.border orelse .all(1);
    o.corners = o.corners orelse .all(if (float) th.params.corner + 2 else th.params.corner);
    o.box_shadow = if (float)
        shadow(th.params.float_offset, th.params.float_fade, 1.15)
    else
        shadow(th.params.offset, th.params.fade, 1.0);
    return o;
}

/// Options for a well (`--v2-elevation-input`, pressed in): inputs,
/// sparkline wells, meter tracks.
pub fn inset(o_in: dvui.Options) dvui.Options {
    var o = o_in;
    o.background = true;
    o.color_fill = sunkenFill(th.base);
    o.color_border = sunkenEdge();
    o.border = o.border orelse .all(1);
    o.corners = o.corners orelse .all(@max(3, th.params.corner * 0.6));
    return o;
}

/// Draw a well into a rectangle (for widgets that draw their own content).
pub fn drawWell(r: dvui.Rect.Physical, s: f32, fill: Color, radius: f32) void {
    const corners: dvui.CornerRect.Physical = .round(radius * s);
    r.fill(corners, .{ .color = sunkenFill(fill) });
    r.stroke(corners, .{ .thickness = 1 * s, .color = sunkenEdge() });
}

/// Draw a raised bar (a meter's fill, a knob) into a rectangle.
pub fn drawLifted(r: dvui.Rect.Physical, s: f32, fill: Color, radius: f32, with_shadow: bool) void {
    const corners: dvui.CornerRect.Physical = .round(radius * s);
    if (with_shadow) {
        if (shadow(1, 2, 0.8)) |bs| r.offsetPoint(.{ .x = 0, .y = bs.offset.y * s }).fill(corners, .{ .color = .{ .color = bs.color.opacity(bs.alpha) }, .fade = bs.fade * s });
    }
    r.fill(corners, .{ .color = liftFill(fill) });
    if (th.params.lit > 0) {
        // A thin lit line along the top: the bar catches the light.
        const lit: dvui.Rect.Physical = .{ .x = r.x + radius * s * 0.5, .y = r.y, .w = @max(0, r.w - radius * s), .h = @min(1 * s, r.h) };
        lit.fill(.all(0), .{ .color = .{ .color = alpha(.white, @as(f32, if (th.dark) 0.22 else 0.5) * th.params.lit) } });
    }
}

// ------------------------------------------------------------ buttons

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
    opts.background = false;
    opts.border = .all(0);
    opts.padding = opts.padding orelse .{ .x = 12, .y = 5, .w = 12, .h = 5 };
    opts.margin = opts.margin orelse .{ .x = 3, .y = 1, .w = 3, .h = 1 };
    opts.corners = opts.corners orelse .all(@max(4, th.params.corner - 3));
    var bw: dvui.ButtonWidget = undefined;
    bw.init(src, .{ .grayed = bo.grayed }, opts);
    bw.processEvents();
    const pressed = bw.pressed() and !bo.grayed;
    const hover_t = if (bo.grayed) 0 else dvui.hoverFade(bw.data().id, bw.hovered());
    const travel = if (bo.kind == .ghost and !bo.selected) 0 else th.params.travel;

    const rs = bw.data().borderRectScale();
    const s = rs.s;
    const corners = bw.data().options.cornersGet().scale(s, dvui.CornerRect.Physical);
    const solid = bo.kind != .ghost or bo.selected;
    const base_face: Color = switch (bo.kind) {
        .accent => th.accent,
        .danger => th.danger.lerp(th.layer2, 0.72),
        .neutral, .ghost => if (bo.selected) th.layer3 else th.layer2,
    };
    var face_c = base_face;
    if (hover_t > 0) face_c = if (bo.kind == .accent) face_c.lerp(.white, 0.12 * hover_t) else th.overlay(face_c, th.p.hover * hover_t);
    if (pressed) face_c = if (bo.kind == .accent) face_c.lerp(.black, 0.12) else th.overlay(face_c, th.p.press);

    if (!rs.r.empty() and (solid or hover_t > 0 or pressed)) {
        const t = travel * s;
        if (solid) {
            const off = if (pressed) @max(0.5, th.params.offset - travel) else th.params.offset;
            if (shadow(off, th.params.fade * 0.6, if (pressed) 0.55 else 0.85)) |bs| {
                rs.r.offsetPoint(.{ .x = 0, .y = bs.offset.y * s }).fill(corners, .{ .color = .{ .color = bs.color.opacity(bs.alpha) }, .fade = bs.fade * s });
            }
            // The skirt: the key's side, seen below the face while it is up.
            if (t > 0) rs.r.fill(corners, .{ .color = .{ .color = base_face.lerp(.black, @as(f32, if (th.dark) 0.5 else 0.28)) } });
        }
        var face = rs.r;
        if (solid and t > 0) {
            face.h -= t;
            if (pressed) face.y += t;
        }
        face.fill(corners, .{ .color = if (solid) liftFill(face_c) else Cog{ .color = face_c } });
        if (solid) face.stroke(corners, .{ .thickness = 1 * s, .color = if (bo.kind == .accent) vgrad(alpha(.white, 0.45 * th.params.lit), alpha(.black, 0.25)) else bevel() });
    }

    // The label rides on the face: centred in it, up or down.
    const m: dvui.Rect = if (pressed) .{ .x = 0, .y = travel, .w = 0, .h = 0 } else .{ .x = 0, .y = 0, .w = 0, .h = travel };
    const text_c: Color = switch (bo.kind) {
        .accent => th.on_accent,
        .danger => th.danger,
        .neutral => if (bo.selected) th.accent else th.text,
        .ghost => if (bo.selected) th.accent else if (hover_t > 0.5) th.text else th.dim,
    };
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_x = 0.5, .gravity_y = 0.5, .margin = m, .padding = .all(0) });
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
    var o = inset(opts);
    o.padding = o.padding orelse .all(2);
    var track = dvui.box(src, .{ .dir = .horizontal }, o);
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
            const on = dvui.stateFade(bw.data().id, "_on", value.*, 0.14);
            const radius = r.h / 2 / s;
            const track_c = th.base.lerp(th.accent, on * 0.85);
            drawWell(r, s, track_c, radius);
            const pad = 2 * s;
            const d = r.h - 2 * pad;
            const knob: dvui.Rect.Physical = .{ .x = r.x + pad + (r.w - d - 2 * pad) * on, .y = r.y + pad, .w = d, .h = d };
            const knob_c = if (th.dark) th.layer3.lerp(.white, 0.55 + 0.2 * hover_t) else Color.white;
            drawLifted(knob, s, knob_c, d / 2 / s, true);
            if (th.params.lit > 0 or th.params.ring > 0) knob.stroke(.round(d / 2), .{ .thickness = 1 * s, .color = bevel() });
        }
        if (label.len > 0) dvui.labelNoFmt(@src(), label, .{}, .{ .color_text = .{ .color = th.text }, .gravity_y = 0.5, .padding = .all(0) });
    }
    bw.drawFocus();
    bw.deinit();
    return clicked;
}
