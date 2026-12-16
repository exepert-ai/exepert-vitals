//! Parsing and summing the PDH `GPU Engine` and `GPU Process Memory`
//! instance names. Pure, so it is unit-tested without Windows.
//!
//! Instance names look like
//!   pid_1234_luid_0x00000000_0x0000D1B5_phys_0_eng_3_engtype_3D
//!   pid_1234_luid_0x00000000_0x0000D1B5_phys_0

const std = @import("std");

pub const Instance = struct {
    pid: u32,
    /// `luid_0x..._0x..._phys_N`: which adapter.
    adapter: []const u8,
    /// `3D`, `Copy`, `VideoDecode`, ... (empty for memory instances).
    engtype: []const u8,
};

pub fn parseInstance(name: []const u8) ?Instance {
    if (!std.mem.startsWith(u8, name, "pid_")) return null;
    var i: usize = 4;
    while (i < name.len and std.ascii.isDigit(name[i])) i += 1;
    const pid = std.fmt.parseInt(u32, name[4..i], 10) catch return null;
    if (i >= name.len or name[i] != '_') return null;
    const rest = name[i + 1 ..];
    const eng_at = std.mem.indexOf(u8, rest, "_eng_");
    const adapter = if (eng_at) |e| rest[0..e] else rest;
    var engtype: []const u8 = "";
    if (std.mem.indexOf(u8, rest, "_engtype_")) |t| engtype = rest[t + "_engtype_".len ..];
    return .{ .pid = pid, .adapter = adapter, .engtype = engtype };
}

/// Per-process GPU utilisation the way Task Manager adds it up: engines of
/// one type on one adapter are summed, and the process shows the busiest
/// of those sums.
pub const EngineAccumulator = struct {
    const Key = struct { pid: u32, hash: u64 };
    sums: std.AutoHashMapUnmanaged(Key, f64) = .empty,

    pub fn deinit(self: *EngineAccumulator, gpa: std.mem.Allocator) void {
        self.sums.deinit(gpa);
    }

    pub fn clear(self: *EngineAccumulator) void {
        self.sums.clearRetainingCapacity();
    }

    pub fn add(self: *EngineAccumulator, gpa: std.mem.Allocator, inst: Instance, value: f64) !void {
        var h = std.hash.Wyhash.init(0);
        h.update(inst.adapter);
        h.update("|");
        h.update(inst.engtype);
        const gop = try self.sums.getOrPut(gpa, .{ .pid = inst.pid, .hash = h.final() });
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += value;
    }

    /// The busiest engine type of `pid`, in percent (0 when it has none).
    pub fn busiest(self: *const EngineAccumulator, pid: u32) f64 {
        var best: f64 = 0;
        var it = self.sums.iterator();
        while (it.next()) |e| {
            if (e.key_ptr.pid == pid) best = @max(best, e.value_ptr.*);
        }
        return @min(best, 100);
    }
};

test "engine and memory instance names give the pid, adapter and engine type" {
    const e = parseInstance("pid_1234_luid_0x00000000_0x0000D1B5_phys_0_eng_3_engtype_3D").?;
    try std.testing.expectEqual(@as(u32, 1234), e.pid);
    try std.testing.expectEqualStrings("luid_0x00000000_0x0000D1B5_phys_0", e.adapter);
    try std.testing.expectEqualStrings("3D", e.engtype);
    const m = parseInstance("pid_77_luid_0x00000000_0x0000D1B5_phys_0").?;
    try std.testing.expectEqual(@as(u32, 77), m.pid);
    try std.testing.expectEqualStrings("luid_0x00000000_0x0000D1B5_phys_0", m.adapter);
    try std.testing.expectEqualStrings("", m.engtype);
    try std.testing.expectEqual(@as(?Instance, null), parseInstance("_Total"));
    try std.testing.expectEqual(@as(?Instance, null), parseInstance("pid_x_luid"));
}

test "utilisation sums engines of one type and shows the busiest type" {
    var acc: EngineAccumulator = .{};
    defer acc.deinit(std.testing.allocator);
    const names = [_][]const u8{
        "pid_10_luid_0x0_0x1_phys_0_eng_0_engtype_3D",
        "pid_10_luid_0x0_0x1_phys_0_eng_1_engtype_3D",
        "pid_10_luid_0x0_0x1_phys_0_eng_2_engtype_Copy",
        "pid_11_luid_0x0_0x1_phys_0_eng_0_engtype_3D",
    };
    const values = [_]f64{ 20, 15, 30, 4 };
    for (names, values) |n, v| try acc.add(std.testing.allocator, parseInstance(n).?, v);
    try std.testing.expectApproxEqAbs(@as(f64, 35), acc.busiest(10), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 4), acc.busiest(11), 1e-9);
    try std.testing.expectEqual(@as(f64, 0), acc.busiest(12));
}
