//! The EXEPERT look: lime #c8f000 on near-black, as on the org's profile.

const dvui = @import("dvui");

pub const lime: dvui.Color = .fromHex("#c8f000");
pub const lime_dim: dvui.Color = .fromHex("#6f8500");
pub const cyan: dvui.Color = .fromHex("#00e5ff");
pub const magenta: dvui.Color = .fromHex("#ff2bd6");
pub const amber: dvui.Color = .fromHex("#ffb020");
pub const red: dvui.Color = .fromHex("#ff4d5e");

pub const bg: dvui.Color = .fromHex("#070907");
pub const panel: dvui.Color = .fromHex("#0e120d");
pub const card: dvui.Color = .fromHex("#121711");
pub const row_alt: dvui.Color = .fromHex("#0b0e0a");
pub const line: dvui.Color = .fromHex("#222b1b");
pub const text: dvui.Color = .fromHex("#dbe4cf");
pub const dim: dvui.Color = .fromHex("#7c8a70");
pub const faint: dvui.Color = .fromHex("#4a5541");

pub const theme: dvui.Theme = blk: {
    @setEvalBranchQuota(4000);
    break :blk .{
        .name = "EXEPERT Vitals",
        .dark = true,
        // Bitstream Vera, already inside dvui for its default themes.
        .embedded_fonts = dvui.Theme.builtin.adwaita_dark.embedded_fonts,
        .font_body = .find(.{ .family = "Vera Sans" }),
        .font_heading = .find(.{ .family = "Vera Sans", .weight = .bold }),
        .font_title = .find(.{ .family = "Vera Sans", .weight = .bold, .size = dvui.Font.DefaultSize + 4 }),
        .font_mono = .find(.{ .family = "Vera Sans Mono" }),

        .focus = lime,
        .text_select = lime_dim,
        .fill = panel,
        .fill_hover = .fromHex("#172015"),
        .fill_press = .fromHex("#1d2a17"),
        .text = text,
        .border = line,

        .control = .{
            .fill = .fromHex("#161d13"),
            .fill_hover = .fromHex("#212c18"),
            .fill_press = lime,
            .text = text,
            .text_press = bg,
            .border = .fromHex("#2c3822"),
        },
        .window = .{
            .fill = bg,
            .text = text,
        },
        .highlight = .{
            .fill = lime,
            .fill_hover = .fromHex("#d6ff33"),
            .fill_press = lime_dim,
            .text = bg,
            .border = lime,
        },
        .err = .{
            .fill = .fromHex("#3a0d14"),
            .fill_hover = .fromHex("#4d1019"),
            .fill_press = red,
            .text = red,
            .border = red,
        },
        // Cards.
        .app1 = .{ .fill = card, .border = line, .text = text },
        // Accent text.
        .app2 = .{ .text = lime },
        // Quiet text.
        .app3 = .{ .text = dim },
        .corner = .round(6),
    };
};
