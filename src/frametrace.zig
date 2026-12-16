//! Reads the lines EXEPERT Desktop's GPUI build prints with
//! `EXEPERT_FRAME_TRACE=1`, for example
//!
//!   frame-trace 2.0s ui-thread 50% | EXEPERT · IDE 10/s mean 10.50 p95 19.00 max 20.00 ms gap 33.4 | EXEPERT Brain 1/s mean 4.00 p95 4.00 max 4.00 ms
//!
//! Pure, so it is unit-tested without Windows. `Tail` (in sampler.zig)
//! follows the file; this file only parses.

const std = @import("std");

pub const max_windows = 8;

pub const Window = struct {
    label_buf: [48]u8 = undefined,
    label_len: u8 = 0,
    draws_per_s: f64 = 0,
    mean_ms: f64 = 0,
    p95_ms: f64 = 0,
    max_ms: f64 = 0,
    /// Longest wait between two draws, when the line has one.
    gap_ms: ?f64 = null,

    pub fn label(self: *const Window) []const u8 {
        return self.label_buf[0..self.label_len];
    }
};

pub const Report = struct {
    /// Length of the interval the line covers.
    seconds: f64 = 0,
    /// How busy the UI thread was; null when the line says `?`.
    ui_thread_pct: ?f64 = null,
    windows: [max_windows]Window = undefined,
    window_count: u8 = 0,

    pub fn slice(self: *const Report) []const Window {
        return self.windows[0..self.window_count];
    }

    /// The window with the worst p95 draw time, or null with no frames.
    pub fn worst(self: *const Report) ?*const Window {
        var best: ?*const Window = null;
        for (self.slice()) |*w| {
            if (best == null or w.p95_ms > best.?.p95_ms) best = w;
        }
        return best;
    }
};

/// Parse one `frame-trace` line; null for any other line.
pub fn parseLine(line_in: []const u8) ?Report {
    const line = std.mem.trim(u8, line_in, " \r\n\t");
    if (!std.mem.startsWith(u8, line, "frame-trace ")) return null;
    var report: Report = .{};
    var parts = std.mem.splitSequence(u8, line, " | ");
    const head = parts.next() orelse return null;
    {
        var toks = std.mem.tokenizeScalar(u8, head, ' ');
        _ = toks.next(); // frame-trace
        const secs = toks.next() orelse return null;
        if (secs.len < 2 or secs[secs.len - 1] != 's') return null;
        report.seconds = std.fmt.parseFloat(f64, secs[0 .. secs.len - 1]) catch return null;
        if (toks.next()) |k| {
            if (std.mem.eql(u8, k, "ui-thread")) {
                if (toks.next()) |v| {
                    if (v.len > 1 and v[v.len - 1] == '%') {
                        report.ui_thread_pct = std.fmt.parseFloat(f64, v[0 .. v.len - 1]) catch null;
                    }
                }
            }
        }
    }
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "no frames")) continue;
        if (report.window_count == max_windows) break;
        if (parseWindow(part)) |w| {
            report.windows[report.window_count] = w;
            report.window_count += 1;
        }
    }
    return report;
}

/// `<label> <rate>/s mean <m> p95 <p> max <x> ms[ gap <g>]`. The label may
/// contain spaces, so the numbers are found from the ` mean ` marker.
fn parseWindow(part: []const u8) ?Window {
    const mean_at = std.mem.lastIndexOf(u8, part, "/s mean ") orelse return null;
    const before = part[0..mean_at];
    const sp = std.mem.lastIndexOfScalar(u8, before, ' ') orelse return null;
    var w: Window = .{};
    const label = std.mem.trim(u8, before[0..sp], " ");
    w.label_len = @intCast(@min(label.len, w.label_buf.len));
    @memcpy(w.label_buf[0..w.label_len], label[0..w.label_len]);
    w.draws_per_s = std.fmt.parseFloat(f64, before[sp + 1 ..]) catch return null;
    var toks = std.mem.tokenizeScalar(u8, part[mean_at + "/s mean ".len ..], ' ');
    w.mean_ms = std.fmt.parseFloat(f64, toks.next() orelse return null) catch return null;
    if (!std.mem.eql(u8, toks.next() orelse return null, "p95")) return null;
    w.p95_ms = std.fmt.parseFloat(f64, toks.next() orelse return null) catch return null;
    if (!std.mem.eql(u8, toks.next() orelse return null, "max")) return null;
    w.max_ms = std.fmt.parseFloat(f64, toks.next() orelse return null) catch return null;
    _ = toks.next(); // ms
    if (toks.next()) |k| {
        if (std.mem.eql(u8, k, "gap")) {
            if (toks.next()) |g| w.gap_ms = std.fmt.parseFloat(f64, g) catch null;
        }
    }
    return w;
}

test "a frame-trace line gives the UI thread's load and each window's draw times" {
    const line = "frame-trace 2.0s ui-thread 50% | EXEPERT \xc2\xb7 IDE 10/s mean 10.50 p95 19.00 max 20.00 ms gap 33.4 | EXEPERT Brain 1/s mean 4.00 p95 4.00 max 4.00 ms\r\n";
    const r = parseLine(line).?;
    try std.testing.expectEqual(@as(f64, 2.0), r.seconds);
    try std.testing.expectEqual(@as(?f64, 50), r.ui_thread_pct);
    try std.testing.expectEqual(@as(u8, 2), r.window_count);
    const ide = r.slice()[0];
    try std.testing.expectEqualStrings("EXEPERT \xc2\xb7 IDE", ide.label());
    try std.testing.expectEqual(@as(f64, 10), ide.draws_per_s);
    try std.testing.expectEqual(@as(f64, 10.5), ide.mean_ms);
    try std.testing.expectEqual(@as(f64, 19), ide.p95_ms);
    try std.testing.expectEqual(@as(f64, 20), ide.max_ms);
    try std.testing.expectEqual(@as(?f64, 33.4), ide.gap_ms);
    const brain = r.slice()[1];
    try std.testing.expectEqualStrings("EXEPERT Brain", brain.label());
    try std.testing.expectEqual(@as(?f64, null), brain.gap_ms);
    try std.testing.expectEqualStrings("EXEPERT \xc2\xb7 IDE", r.worst().?.label());
}

test "idle lines, unknown load and other trace lines" {
    const idle = parseLine("frame-trace 2.0s ui-thread ? | no frames").?;
    try std.testing.expectEqual(@as(?f64, null), idle.ui_thread_pct);
    try std.testing.expectEqual(@as(u8, 0), idle.window_count);
    try std.testing.expectEqual(@as(?*const Window, null), idle.worst());
    try std.testing.expectEqual(@as(?Report, null), parseLine("frame-spans | brain-stage 60/s mean 1.50 ms (90 ms/s)"));
    try std.testing.expectEqual(@as(?Report, null), parseLine("frame-note |     12.0 ms | covered"));
    try std.testing.expectEqual(@as(?Report, null), parseLine("frame-trace garbage"));
}
