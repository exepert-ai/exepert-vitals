//! GPU use per process from the kernel's graphics statistics
//! (`D3DKMTQueryStatistics` in gdi32), the source Task Manager reads:
//! committed bytes per memory segment (aperture segments are shared system
//! memory, the others dedicated) and running time per engine node.
//!
//! This replaced PDH's `GPU Engine` / `GPU Process Memory` counters, which
//! cost about 4.5 MB once loaded; gdi32 is in the process anyway.
//!
//! Struct offsets are from the Windows SDK's d3dkmthk.h (x64), checked by
//! compiling a probe against it.

const std = @import("std");
const W = @import("win.zig");

const Allocator = std.mem.Allocator;

// ---------------------------------------------------------------- gdi32

const ADAPTERINFO = extern struct {
    h_adapter: u32,
    luid_low: u32,
    luid_high: i32,
    num_sources: u32,
    precise_present_regions: i32,
};

const ENUMADAPTERS2 = extern struct {
    num_adapters: u32,
    adapters: ?[*]ADAPTERINFO,
};

const QUERYADAPTERINFO = extern struct {
    h_adapter: u32,
    type: u32,
    data: ?*anyopaque,
    size: u32,
};

comptime {
    std.debug.assert(@sizeOf(ADAPTERINFO) == 0x14);
    std.debug.assert(@sizeOf(ENUMADAPTERS2) == 0x10);
    std.debug.assert(@offsetOf(QUERYADAPTERINFO, "size") == 0x10);
}

extern "gdi32" fn D3DKMTEnumAdapters2(args: *ENUMADAPTERS2) callconv(.winapi) i32;
extern "gdi32" fn D3DKMTQueryStatistics(args: *Query) callconv(.winapi) i32;
extern "gdi32" fn D3DKMTQueryAdapterInfo(args: *QUERYADAPTERINFO) callconv(.winapi) i32;
extern "gdi32" fn D3DKMTCloseAdapter(args: *const u32) callconv(.winapi) i32;

const KMTQAITYPE_NODEMETADATA: u32 = 25;

/// D3DKMT_QUERYSTATISTICS (0x328 bytes): Type at 0, AdapterLuid at 4,
/// hProcess at 0x10, QueryResult at 0x18, the query's segment or node id
/// at 0x320.
const Query = extern struct {
    bytes: [0x328]u8 align(8) = @splat(0),

    const Type = enum(u32) { adapter = 0, segment = 3, process_segment = 4, process_node = 6, process_segment_group = 9, _ };
    const result = 0x18;

    fn init(t: Type, a: *const Adapter, process: ?W.HANDLE, id: u32) Query {
        var q: Query = .{};
        q.put(u32, 0, @backingInt(t));
        q.put(u32, 4, a.luid_low);
        q.put(i32, 8, a.luid_high);
        q.put(usize, 0x10, @intFromPtr(process));
        q.put(u32, 0x320, id);
        return q;
    }

    fn put(q: *Query, comptime T: type, off: usize, v: T) void {
        std.mem.writeInt(@Int(.unsigned, @bitSizeOf(T)), q.bytes[off..][0..@sizeOf(T)], @bitCast(v), .little);
    }

    fn get(q: *const Query, comptime T: type, off: usize) T {
        return @bitCast(std.mem.readInt(@Int(.unsigned, @bitSizeOf(T)), q.bytes[result + off ..][0..@sizeOf(T)], .little));
    }

    fn run(q: *Query) bool {
        return D3DKMTQueryStatistics(q) >= 0;
    }
};

// ---------------------------------------------------------------- adapters

pub const max_segments = 32;
pub const max_nodes = 64;

pub const Adapter = struct {
    luid_low: u32,
    luid_high: i32,
    segments: u32,
    nodes: u32,
    /// Bit i: segment i is an aperture (shared system memory) segment.
    aperture: u64 = 0,
    /// Engine type of each node (DXGK_ENGINE_TYPE), or the node's own index
    /// + 1000 when the driver does not say, so unlike nodes never group.
    engine: [max_nodes]u32 = undefined,
};

pub const Values = struct { dedicated: u64, shared: u64, pct: ?f64 };

/// What the GPU section of a sample needs: the adapters, and each watched
/// process's running time per node at the previous sample.
pub const Gpu = struct {
    const Key = struct { pid: u32, slot: u32 };
    const Prev = struct { running: i64, seen: bool };

    adapters: [8]Adapter = undefined,
    count: u8 = 0,
    prev: std.AutoHashMapUnmanaged(Key, Prev) = .empty,
    last_ns: u64 = 0,
    now_ns: u64 = 0,

    /// Null when the kernel reports no adapter (no WDDM driver).
    pub fn init() ?Gpu {
        var g: Gpu = .{};
        var e: ENUMADAPTERS2 = .{ .num_adapters = 0, .adapters = null };
        if (D3DKMTEnumAdapters2(&e) < 0 or e.num_adapters == 0) return null;
        var infos: [16]ADAPTERINFO = undefined;
        e.num_adapters = @min(e.num_adapters, infos.len);
        e.adapters = &infos;
        if (D3DKMTEnumAdapters2(&e) < 0) return null;
        for (infos[0..e.num_adapters]) |*info| {
            defer _ = D3DKMTCloseAdapter(&info.h_adapter);
            if (g.count == g.adapters.len) continue;
            var a: Adapter = .{ .luid_low = info.luid_low, .luid_high = info.luid_high, .segments = 0, .nodes = 0 };
            var q = Query.init(.adapter, &a, null, 0);
            if (!q.run()) continue;
            a.segments = @min(q.get(u32, 0), max_segments);
            a.nodes = @min(q.get(u32, 4), max_nodes);
            if (a.segments == 0 and a.nodes == 0) continue;
            for (0..a.segments) |s| {
                var qs = Query.init(.segment, &a, null, @intCast(s));
                // SEGMENT_INFORMATION.Aperture is at 0x28.
                if (qs.run() and qs.get(u32, 0x28) != 0) a.aperture |= @as(u64, 1) << @intCast(s);
            }
            for (0..a.nodes) |n| {
                a.engine[n] = 1000 + @as(u32, @intCast(n));
                // D3DKMT_NODEMETADATA: ordinal (adapter index in the high
                // word), then DXGK_NODEMETADATA.EngineType.
                var md: [0x4e]u8 align(4) = @splat(0);
                std.mem.writeInt(u32, md[0..4], @intCast(n), .little);
                var qi: QUERYADAPTERINFO = .{ .h_adapter = info.h_adapter, .type = KMTQAITYPE_NODEMETADATA, .data = &md, .size = md.len };
                if (D3DKMTQueryAdapterInfo(&qi) >= 0) a.engine[n] = std.mem.readInt(u32, md[4..8], .little);
            }
            g.adapters[g.count] = a;
            g.count += 1;
        }
        if (g.count == 0) return null;
        return g;
    }

    pub fn deinit(self: *Gpu, gpa: Allocator) void {
        self.prev.deinit(gpa);
    }

    /// Call once per sample, before the `query` calls.
    pub fn beginSample(self: *Gpu) void {
        self.last_ns = self.now_ns;
        self.now_ns = W.nowNs();
        var it = self.prev.valueIterator();
        while (it.next()) |p| p.seen = false;
    }

    /// Call once per sample, after the `query` calls: forgets processes
    /// that were not queried.
    pub fn endSample(self: *Gpu) void {
        while (true) {
            var it = self.prev.iterator();
            const gone = while (it.next()) |e| {
                if (!e.value_ptr.seen) break e.key_ptr.*;
            } else break;
            _ = self.prev.remove(gone);
        }
    }

    /// GPU memory and engine use of one process (`process` opened with
    /// PROCESS_QUERY_INFORMATION; limited rights are refused). Dedicated
    /// and shared are the bytes the process itself committed in local and
    /// aperture segments, the same as DXGI's per-process video memory usage.
    /// The engine share is null on the first sample of a process.
    pub fn query(self: *Gpu, gpa: Allocator, process: W.HANDLE, pid: u32) ?Values {
        var v: Values = .{ .dedicated = 0, .shared = 0, .pct = null };
        var any = false;
        const dt_100ns: f64 = if (self.last_ns == 0) 0 else @as(f64, @floatFromInt(self.now_ns - self.last_ns)) / 100.0;
        var busiest: f64 = 0;
        var have_rate = false;
        for (self.adapters[0..self.count], 0..) |*a, ai| {
            var on_adapter = false;
            for (0..a.segments) |s| {
                var q = Query.init(.process_segment, a, process, @intCast(s));
                if (!q.run()) {
                    // Not a process of this adapter (or no rights): skip it.
                    if (s == 0) break;
                    continue;
                }
                any = true;
                on_adapter = true;
                // PROCESS_SEGMENT_INFORMATION.BytesCommitted is at 0.
                const b = q.get(u64, 0);
                if (a.aperture & (@as(u64, 1) << @intCast(s)) != 0) v.shared += b else v.dedicated += b;
            }
            if (!on_adapter) continue;
            var deltas: [max_nodes]NodeDelta = undefined;
            var nd: usize = 0;
            for (0..a.nodes) |n| {
                var q = Query.init(.process_node, a, process, @intCast(n));
                if (!q.run()) continue;
                any = true;
                // PROCESS_NODE_INFORMATION.RunningTime (100 ns) is at 0.
                const running = q.get(i64, 0);
                const key: Key = .{ .pid = pid, .slot = @intCast(ai * max_nodes + n) };
                const gop = self.prev.getOrPut(gpa, key) catch continue;
                if (gop.found_existing and dt_100ns > 0) {
                    deltas[nd] = .{ .engine = a.engine[n], .running_100ns = running - gop.value_ptr.running };
                    nd += 1;
                }
                gop.value_ptr.* = .{ .running = running, .seen = true };
            }
            if (nd > 0) {
                have_rate = true;
                busiest = @max(busiest, busiestEngine(deltas[0..nd], dt_100ns));
            }
        }
        if (!any) return null;
        if (have_rate) v.pct = busiest;
        return v;
    }
};

pub const NodeDelta = struct { engine: u32, running_100ns: i64 };

/// The busiest engine type's share, in percent, the way Task Manager adds
/// it up: nodes of one engine type are summed, and the busiest type wins.
/// `interval_100ns` is the wall time between the two readings.
pub fn busiestEngine(deltas: []const NodeDelta, interval_100ns: f64) f64 {
    if (interval_100ns <= 0) return 0;
    var best: f64 = 0;
    for (deltas, 0..) |d, i| {
        // Sum this engine type once, at its first node.
        var first = true;
        for (deltas[0..i]) |e| {
            if (e.engine == d.engine) first = false;
        }
        if (!first) continue;
        var sum: f64 = 0;
        for (deltas[i..]) |e| {
            if (e.engine == d.engine) sum += @floatFromInt(@max(e.running_100ns, 0));
        }
        best = @max(best, sum / interval_100ns * 100.0);
    }
    return @min(best, 100.0);
}

test "engine share sums nodes of one type and shows the busiest type" {
    const second: f64 = 10_000_000; // 1 s in 100 ns units
    const deltas = [_]NodeDelta{
        .{ .engine = 1, .running_100ns = 2_000_000 }, // 3D 20 %
        .{ .engine = 6, .running_100ns = 1_500_000 }, // copy 15 %
        .{ .engine = 6, .running_100ns = 2_000_000 }, // copy 20 %: copy is 35 %
        .{ .engine = 2, .running_100ns = 0 },
    };
    try std.testing.expectApproxEqAbs(@as(f64, 35), busiestEngine(&deltas, second), 1e-9);
    try std.testing.expectEqual(@as(f64, 0), busiestEngine(&.{}, second));
    try std.testing.expectEqual(@as(f64, 0), busiestEngine(&deltas, 0));
    // A counter that went back (a reset) counts as idle, and nothing
    // exceeds 100 %.
    try std.testing.expectEqual(@as(f64, 0), busiestEngine(&.{.{ .engine = 1, .running_100ns = -5 }}, second));
    try std.testing.expectEqual(@as(f64, 100), busiestEngine(&.{.{ .engine = 1, .running_100ns = 30_000_000 }}, second));
}

test "the kernel's graphics statistics answer for this process" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    if (W.underWine()) return error.SkipZigTest;
    // A machine without a WDDM adapter (some CI runners) has nothing to say.
    var g = Gpu.init() orelse return error.SkipZigTest;
    defer g.deinit(std.testing.allocator);
    try std.testing.expect(g.count > 0);
    g.beginSample();
    const me = W.GetCurrentProcess();
    _ = g.query(std.testing.allocator, me, W.GetCurrentProcessId());
    g.endSample();
    g.beginSample();
    _ = g.query(std.testing.allocator, me, W.GetCurrentProcessId());
    g.endSample();
}
