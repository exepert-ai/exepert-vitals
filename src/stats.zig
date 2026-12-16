//! Rate and summary maths. Pure, so it is unit-tested without Windows.

const std = @import("std");

/// Change of a cumulative counter per second. A counter that went down was
/// reset (the process restarted under the same id, or a thread that held
/// part of the sum exited), so the interval reads as zero, not negative.
pub fn rate(prev: u64, now: u64, dt_s: f64) f64 {
    if (dt_s <= 0 or now < prev) return 0;
    return @as(f64, @floatFromInt(now - prev)) / dt_s;
}

/// CPU share of the whole machine, as Task Manager shows it: CPU time used
/// (100 ns units, kernel + user) over wall time times logical processors.
pub fn cpuPercent(prev_100ns: u64, now_100ns: u64, dt_s: f64, cpus: u32) f64 {
    if (dt_s <= 0 or cpus == 0 or now_100ns < prev_100ns) return 0;
    const used_s = @as(f64, @floatFromInt(now_100ns - prev_100ns)) / 10_000_000.0;
    const pct = used_s / (dt_s * @as(f64, @floatFromInt(cpus))) * 100.0;
    return @min(pct, 100.0);
}

/// One thread's context switches at a sample.
pub const ThreadCount = struct { tid: u32, switches: u32 };

/// Wake-ups in an interval from per-thread context-switch counts. A thread
/// seen in both samples adds its difference; a thread that is new adds all
/// of its switches (it was created during the interval); a thread that
/// exited is dropped, so its last switches are not counted. `prev` must be
/// sorted by tid.
pub fn wakeups(prev: []const ThreadCount, now: []const ThreadCount) u64 {
    var total: u64 = 0;
    for (now) |t| {
        if (findTid(prev, t.tid)) |p| {
            // A u32 counter that wrapped (a thread with four billion switches).
            total += t.switches -% p.switches;
        } else {
            total += t.switches;
        }
    }
    return total;
}

fn findTid(sorted: []const ThreadCount, tid: u32) ?ThreadCount {
    var lo: usize = 0;
    var hi: usize = sorted.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (sorted[mid].tid == tid) return sorted[mid];
        if (sorted[mid].tid < tid) lo = mid + 1 else hi = mid;
    }
    return null;
}

pub fn sortThreads(threads: []ThreadCount) void {
    std.mem.sort(ThreadCount, threads, {}, struct {
        fn lessThan(_: void, a: ThreadCount, b: ThreadCount) bool {
            return a.tid < b.tid;
        }
    }.lessThan);
}

pub const Summary = struct {
    n: usize = 0,
    min: f64 = 0,
    mean: f64 = 0,
    p50: f64 = 0,
    p95: f64 = 0,
    max: f64 = 0,
    last: f64 = 0,
};

/// Nearest-rank percentile of an ascending slice: the smallest value with at
/// least `p` percent of the values at or below it.
pub fn percentile(sorted: []const f64, p: f64) f64 {
    if (sorted.len == 0) return 0;
    const n: f64 = @floatFromInt(sorted.len);
    const rank = @ceil(p / 100.0 * n);
    const idx: usize = @intFromFloat(std.math.clamp(rank, 1, n));
    return sorted[idx - 1];
}

/// p50, p95, max and friends of `values`, using `scratch` (at least as long)
/// to sort. NaN values (a sample where the metric was not available) are
/// skipped.
pub fn summarize(scratch: []f64, values: []const f64) Summary {
    var n: usize = 0;
    var sum: f64 = 0;
    var last: f64 = 0;
    for (values) |v| {
        if (std.math.isNan(v)) continue;
        scratch[n] = v;
        n += 1;
        sum += v;
        last = v;
    }
    if (n == 0) return .{};
    const s = scratch[0..n];
    std.mem.sort(f64, s, {}, std.sort.asc(f64));
    return .{
        .n = n,
        .min = s[0],
        .mean = sum / @as(f64, @floatFromInt(n)),
        .p50 = percentile(s, 50),
        .p95 = percentile(s, 95),
        .max = s[n - 1],
        .last = last,
    };
}

/// Least-squares slope of `values` against `t_s` (seconds), per minute.
/// Null with fewer than two points or no spread in time.
pub fn slopePerMinute(t_s: []const f64, values: []const f64) ?f64 {
    const n = @min(t_s.len, values.len);
    if (n < 2) return null;
    var mt: f64 = 0;
    var mv: f64 = 0;
    for (0..n) |i| {
        mt += t_s[i];
        mv += values[i];
    }
    const nf: f64 = @floatFromInt(n);
    mt /= nf;
    mv /= nf;
    var num: f64 = 0;
    var den: f64 = 0;
    for (0..n) |i| {
        const dt = t_s[i] - mt;
        num += dt * (values[i] - mv);
        den += dt * dt;
    }
    if (den <= 0) return null;
    return num / den * 60.0;
}

test "a counter's rate per second, and a reset reads as zero" {
    try std.testing.expectEqual(@as(f64, 50), rate(100, 150, 1.0));
    try std.testing.expectEqual(@as(f64, 25), rate(100, 150, 2.0));
    try std.testing.expectEqual(@as(f64, 0), rate(150, 100, 1.0));
    try std.testing.expectEqual(@as(f64, 0), rate(100, 150, 0));
}

test "CPU percent is a share of every logical processor" {
    // 0.5 s of CPU in 1 s on 4 processors is 12.5 %.
    try std.testing.expectApproxEqAbs(@as(f64, 12.5), cpuPercent(0, 5_000_000, 1.0, 4), 1e-9);
    // A full core on one processor is 100 %, and never more.
    try std.testing.expectApproxEqAbs(@as(f64, 100), cpuPercent(0, 20_000_000, 1.0, 1), 1e-9);
    try std.testing.expectEqual(@as(f64, 0), cpuPercent(10, 5, 1.0, 4));
}

test "wake-ups add each thread's switches, new threads in full, exited ones not at all" {
    var prev = [_]ThreadCount{ .{ .tid = 8, .switches = 100 }, .{ .tid = 4, .switches = 10 }, .{ .tid = 12, .switches = 7 } };
    sortThreads(&prev);
    const now = [_]ThreadCount{
        .{ .tid = 4, .switches = 13 }, // +3
        .{ .tid = 8, .switches = 160 }, // +60
        .{ .tid = 20, .switches = 5 }, // new: +5
        // 12 exited
    };
    try std.testing.expectEqual(@as(u64, 68), wakeups(&prev, &now));
    // A counter that wrapped still counts forward.
    const wrapped_prev = [_]ThreadCount{.{ .tid = 1, .switches = std.math.maxInt(u32) - 1 }};
    const wrapped_now = [_]ThreadCount{.{ .tid = 1, .switches = 3 }};
    try std.testing.expectEqual(@as(u64, 5), wakeups(&wrapped_prev, &wrapped_now));
}

test "percentiles use the nearest rank and skip missing samples" {
    var values: [20]f64 = undefined;
    for (&values, 0..) |*v, i| v.* = @floatFromInt(20 - i); // 20..1, unsorted
    var scratch: [21]f64 = undefined;
    const s = summarize(&scratch, &values);
    try std.testing.expectEqual(@as(usize, 20), s.n);
    try std.testing.expectEqual(@as(f64, 10), s.p50);
    try std.testing.expectEqual(@as(f64, 19), s.p95);
    try std.testing.expectEqual(@as(f64, 20), s.max);
    try std.testing.expectEqual(@as(f64, 1), s.min);
    try std.testing.expectEqual(@as(f64, 1), s.last);
    try std.testing.expectApproxEqAbs(@as(f64, 10.5), s.mean, 1e-9);

    const gappy = [_]f64{ 3, std.math.nan(f64), 1, 2 };
    const g = summarize(&scratch, &gappy);
    try std.testing.expectEqual(@as(usize, 3), g.n);
    try std.testing.expectEqual(@as(f64, 2), g.p50);
    try std.testing.expectEqual(@as(f64, 2), g.last);
    try std.testing.expectEqual(Summary{}, summarize(&scratch, &.{}));
    try std.testing.expectEqual(@as(f64, 7), percentile(&.{7}, 95));
}

test "a leak's slope in MB per minute from noisy samples" {
    // 22 MB/min = 0.3667 MB/s, sampled every 10 s with +-1 MB of noise.
    var t: [13]f64 = undefined;
    var v: [13]f64 = undefined;
    for (0..13) |i| {
        const ts: f64 = @floatFromInt(i * 10);
        t[i] = ts;
        const noise: f64 = if (i % 2 == 0) 1.0 else -1.0;
        v[i] = 1950.0 + ts * (22.0 / 60.0) + noise;
    }
    const slope = slopePerMinute(&t, &v).?;
    try std.testing.expectApproxEqAbs(@as(f64, 22.0), slope, 0.2);
    try std.testing.expectEqual(@as(?f64, null), slopePerMinute(&.{1}, &.{1}));
    try std.testing.expectEqual(@as(?f64, null), slopePerMinute(&.{ 5, 5 }, &.{ 1, 2 }));
}
