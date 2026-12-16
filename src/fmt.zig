//! Human-readable numbers for the table and the text output.

const std = @import("std");

/// Bytes as `812 KB`, `48.2 MB` or `1.95 GB` (binary units, as Task
/// Manager shows them).
pub fn bytes(buf: []u8, v: u64) []const u8 {
    const kb = 1024.0;
    const f: f64 = @floatFromInt(v);
    if (f < kb) return std.fmt.bufPrint(buf, "{d} B", .{v}) catch "?";
    if (f < kb * kb) return std.fmt.bufPrint(buf, "{d:.0} KB", .{f / kb}) catch "?";
    if (f < kb * kb * kb) {
        const mb = f / (kb * kb);
        if (mb < 100) return std.fmt.bufPrint(buf, "{d:.1} MB", .{mb}) catch "?";
        return std.fmt.bufPrint(buf, "{d:.0} MB", .{mb}) catch "?";
    }
    return std.fmt.bufPrint(buf, "{d:.2} GB", .{f / (kb * kb * kb)}) catch "?";
}

pub fn optBytes(buf: []u8, v: ?u64) []const u8 {
    return if (v) |x| bytes(buf, x) else "-";
}

/// A per-second rate of bytes.
pub fn bytesPerSec(buf: []u8, v: f64) []const u8 {
    if (v < 0.5) return "0";
    var tmp: [32]u8 = undefined;
    const b = bytes(&tmp, @intFromFloat(@round(v)));
    return std.fmt.bufPrint(buf, "{s}/s", .{b}) catch "?";
}

pub fn pct(buf: []u8, v: f64) []const u8 {
    if (v < 0.05) return "0%";
    if (v < 10) return std.fmt.bufPrint(buf, "{d:.1}%", .{v}) catch "?";
    return std.fmt.bufPrint(buf, "{d:.0}%", .{v}) catch "?";
}

pub fn optPct(buf: []u8, v: ?f64) []const u8 {
    return if (v) |x| pct(buf, x) else "-";
}

pub fn rate(buf: []u8, v: f64) []const u8 {
    if (v < 0.05) return "0";
    if (v < 10) return std.fmt.bufPrint(buf, "{d:.1}", .{v}) catch "?";
    return std.fmt.bufPrint(buf, "{d:.0}", .{v}) catch "?";
}

test "bytes read like Task Manager" {
    var b: [32]u8 = undefined;
    try std.testing.expectEqualStrings("512 B", bytes(&b, 512));
    try std.testing.expectEqualStrings("2 KB", bytes(&b, 2048));
    try std.testing.expectEqualStrings("48.2 MB", bytes(&b, 50_541_363));
    try std.testing.expectEqualStrings("150 MB", bytes(&b, 157_286_400));
    try std.testing.expectEqualStrings("1.95 GB", bytes(&b, 2_093_796_557));
    try std.testing.expectEqualStrings("-", optBytes(&b, null));
    try std.testing.expectEqualStrings("1.5%", pct(&b, 1.5));
    try std.testing.expectEqualStrings("42%", pct(&b, 42.2));
    try std.testing.expectEqualStrings("0", rate(&b, 0.01));
    try std.testing.expectEqualStrings("3 KB/s", bytesPerSec(&b, 3072));
}
