//! A bounded time series of samples: what the sparklines draw and what the
//! JSON report exports.

const std = @import("std");
const model = @import("model.zig");
const tree = @import("tree.zig");

const nan32 = std.math.nan(f32);
const none64 = std.math.maxInt(u64);

/// One process at one sample, compactly.
pub const ProcPoint = struct {
    pid: u32,
    threads: u32,
    handles: u32,
    cpu_pct: f32,
    faults_per_s: f32,
    io_read_bps: f32,
    io_write_bps: f32,
    wakeups_per_s: f32,
    /// NaN when unknown.
    gpu_pct: f32,
    private_ws: u64,
    ws: u64,
    commit: u64,
    /// maxInt(u64) when unknown.
    gpu_dedicated: u64,
    gpu_shared: u64,

    pub fn from(r: *const model.Row) ProcPoint {
        return .{
            .pid = r.pid,
            .threads = r.threads,
            .handles = r.handles,
            .cpu_pct = @floatCast(r.cpu_pct),
            .faults_per_s = @floatCast(r.faults_per_s),
            .io_read_bps = @floatCast(r.io_read_bps),
            .io_write_bps = @floatCast(r.io_write_bps),
            .wakeups_per_s = @floatCast(r.wakeups_per_s),
            .gpu_pct = if (r.gpu_pct) |v| @floatCast(v) else nan32,
            .private_ws = r.private_ws,
            .ws = r.ws,
            .commit = r.commit,
            .gpu_dedicated = r.gpu_dedicated orelse none64,
            .gpu_shared = r.gpu_shared orelse none64,
        };
    }
};

pub const Point = struct {
    t_ms: u64,
    unix_ms: i64,
    target_found: bool,
    totals: model.Totals,
    commit_total: u64,
    commit_limit: u64,
    pagefile_total: u64,
    pagefile_in_use: u64,
    phys_available: u64,
    explorer_pid: u32,
    explorer_commit: u64,
    /// NaN until a minute of samples exists.
    explorer_rate: f32,
    self: ProcPoint,
    sample_ms: f32,
    /// NaN without a frame trace.
    ui_thread_pct: f32,
    frame_p95_ms: f32,
    frame_max_ms: f32,
    draws_per_s: f32,
    procs: []ProcPoint,
};

/// What is known about a process that appears anywhere in the history.
pub const Meta = struct {
    parent: u32,
    depth: u8,
    kind: tree.Kind,
    name: model.ProcName,
    first: usize,
};

pub const History = struct {
    gpa: std.mem.Allocator,
    points: []Point,
    len: usize = 0,
    head: usize = 0,
    /// Total points ever pushed, so `Meta.first` survives the ring wrapping.
    pushed: usize = 0,
    meta: std.AutoArrayHashMapUnmanaged(u32, Meta) = .empty,

    pub fn init(gpa: std.mem.Allocator, cap: usize) !History {
        const points = try gpa.alloc(Point, @max(cap, 2));
        return .{ .gpa = gpa, .points = points };
    }

    pub fn deinit(self: *History) void {
        self.clear();
        self.gpa.free(self.points);
        self.meta.deinit(self.gpa);
    }

    pub fn clear(self: *History) void {
        for (0..self.len) |i| self.gpa.free(self.at(i).procs);
        self.len = 0;
        self.head = 0;
        self.meta.clearRetainingCapacity();
    }

    pub fn count(self: *const History) usize {
        return self.len;
    }

    /// The i-th oldest point.
    pub fn at(self: *const History, i: usize) *Point {
        const cap = self.points.len;
        return &self.points[(self.head + cap - self.len + i) % cap];
    }

    pub fn last(self: *const History) ?*Point {
        if (self.len == 0) return null;
        return self.at(self.len - 1);
    }

    pub fn push(self: *History, snap: *const model.Snapshot) !void {
        const procs = try self.gpa.alloc(ProcPoint, snap.rows.items.len);
        errdefer self.gpa.free(procs);
        for (snap.rows.items, procs) |*r, *p| {
            p.* = .from(r);
            const gop = try self.meta.getOrPut(self.gpa, r.pid);
            if (!gop.found_existing) gop.value_ptr.first = self.pushed;
            gop.value_ptr.parent = r.parent;
            gop.value_ptr.depth = r.depth;
            gop.value_ptr.kind = r.kind;
            gop.value_ptr.name = r.name;
        }
        const cap = self.points.len;
        if (self.len == cap) {
            // Drop the oldest.
            self.gpa.free(self.at(0).procs);
            self.len -= 1;
        }
        var worst_p95: f32 = nan32;
        var worst_max: f32 = nan32;
        var draws: f32 = nan32;
        var ui: f32 = nan32;
        if (snap.frames) |*f| {
            if (f.ui_thread_pct) |v| ui = @floatCast(v);
            if (f.worst()) |w| {
                worst_p95 = @floatCast(w.p95_ms);
                worst_max = @floatCast(w.max_ms);
                draws = @floatCast(w.draws_per_s);
            }
        }
        self.points[self.head] = .{
            .t_ms = snap.t_ms,
            .unix_ms = snap.unix_ms,
            .target_found = snap.target_found,
            .totals = snap.totals,
            .commit_total = snap.system.commit_total,
            .commit_limit = snap.system.commit_limit,
            .pagefile_total = snap.system.pagefile_total,
            .pagefile_in_use = snap.system.pagefile_in_use,
            .phys_available = snap.system.phys_available,
            .explorer_pid = snap.explorer.pid,
            .explorer_commit = snap.explorer.commit,
            .explorer_rate = if (snap.explorer.mb_per_min) |v| @floatCast(v) else nan32,
            .self = .from(&snap.self_row),
            .sample_ms = @floatCast(snap.sample_ms),
            .ui_thread_pct = ui,
            .frame_p95_ms = worst_p95,
            .frame_max_ms = worst_max,
            .draws_per_s = draws,
            .procs = procs,
        };
        self.head = (self.head + 1) % cap;
        self.len += 1;
        self.pushed += 1;
    }

    /// The last `out.len` values (or fewer) of a metric, oldest first.
    pub fn tail(self: *const History, out: []f32, comptime get: fn (*const Point) f64) []f32 {
        const n = @min(out.len, self.len);
        for (0..n) |k| out[k] = @floatCast(get(self.at(self.len - n + k)));
        return out[0..n];
    }

    /// A process's point at sample i, or null if it was not in the tree.
    pub fn procAt(self: *const History, i: usize, pid: u32) ?*const ProcPoint {
        for (self.at(i).procs) |*p| if (p.pid == pid) return p;
        return null;
    }
};

test "the history keeps the newest points and frees the oldest" {
    var h = try History.init(std.testing.allocator, 3);
    defer h.deinit();
    var snap: model.Snapshot = .{};
    defer snap.deinit(std.testing.allocator);
    var row: model.Row = .{ .pid = 42, .commit = 1000 };
    row.name.set("a.exe");
    for (0..5) |i| {
        snap.rows.clearRetainingCapacity();
        row.cpu_pct = @floatFromInt(i);
        try snap.rows.append(std.testing.allocator, row);
        snap.t_ms = i * 1000;
        snap.totals = .{};
        snap.totals.add(&row);
        try h.push(&snap);
    }
    try std.testing.expectEqual(@as(usize, 3), h.count());
    try std.testing.expectEqual(@as(u64, 2000), h.at(0).t_ms);
    try std.testing.expectEqual(@as(u64, 4000), h.last().?.t_ms);
    var out: [8]f32 = undefined;
    const cpu = h.tail(&out, struct {
        fn f(p: *const Point) f64 {
            return p.totals.cpu_pct;
        }
    }.f);
    try std.testing.expectEqualSlices(f32, &.{ 2, 3, 4 }, cpu);
    try std.testing.expectEqual(@as(f32, 3), h.procAt(1, 42).?.cpu_pct);
    try std.testing.expectEqual(@as(?*const ProcPoint, null), h.procAt(1, 7));
    try std.testing.expectEqualStrings("a.exe", h.meta.get(42).?.name.get());
}
