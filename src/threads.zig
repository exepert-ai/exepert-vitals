//! `exepert-vitals threads --pid <n>`: which threads of a process wake up,
//! with each thread's start module and name. For finding what keeps an
//! idle app busy.

const std = @import("std");
const W = @import("win.zig");

const THREAD_QUERY_LIMITED_INFORMATION: u32 = 0x0800;
const THREAD_QUERY_INFORMATION: u32 = 0x0040;
const PROCESS_QUERY_INFORMATION: u32 = 0x0400;
const PROCESS_VM_READ: u32 = 0x0010;
const ThreadQuerySetWin32StartAddress: u32 = 9;
const LIST_MODULES_ALL: u32 = 3;

extern "kernel32" fn OpenThread(access: u32, inherit: W.BOOL, tid: u32) callconv(.winapi) ?W.HANDLE;
extern "kernel32" fn GetThreadDescription(thread: W.HANDLE, desc: *?[*:0]u16) callconv(.winapi) i32;
extern "kernel32" fn LocalFree(mem: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "ntdll" fn NtQueryInformationThread(thread: W.HANDLE, class: u32, info: *anyopaque, len: u32, ret: ?*u32) callconv(.winapi) W.NTSTATUS;
extern "kernel32" fn K32EnumProcessModulesEx(process: W.HANDLE, modules: [*]?*anyopaque, cb: u32, needed: *u32, filter: u32) callconv(.winapi) W.BOOL;
extern "kernel32" fn K32GetModuleBaseNameW(process: W.HANDLE, module: ?*anyopaque, name: [*]u16, size: u32) callconv(.winapi) u32;
const MODULEINFO = extern struct { base: usize, size: u32, entry: usize };
extern "kernel32" fn K32GetModuleInformation(process: W.HANDLE, module: ?*anyopaque, info: *MODULEINFO, cb: u32) callconv(.winapi) W.BOOL;

pub const Thread = struct {
    tid: u32,
    switches_per_s: f64,
    cpu_ms_per_s: f64,
    state: u32,
    wait_reason: u32,
    start: usize,
    module: [48]u8 = undefined,
    module_len: u8 = 0,
    desc: [64]u8 = undefined,
    desc_len: u8 = 0,

    pub fn moduleName(t: *const Thread) []const u8 {
        return t.module[0..t.module_len];
    }
    pub fn description(t: *const Thread) []const u8 {
        return t.desc[0..t.desc_len];
    }
};

const Raw = struct { tid: u32, switches: u32, cpu: i64, state: u32, wait_reason: u32 };

fn snapshot(gpa: std.mem.Allocator, pid: u32, out: *std.ArrayList(Raw)) !bool {
    var len: u32 = 0;
    _ = W.NtQuerySystemInformation(W.SystemProcessInformation, null, 0, &len);
    const buf = try gpa.alignedAlloc(u8, .@"8", len + 512 * 1024);
    defer gpa.free(buf);
    if (W.NtQuerySystemInformation(W.SystemProcessInformation, buf.ptr, @intCast(buf.len), null) < 0) return error.NtQuerySystemInformation;
    out.clearRetainingCapacity();
    var off: usize = 0;
    while (true) {
        const p: *const W.SYSTEM_PROCESS_INFORMATION = @ptrCast(@alignCast(buf.ptr + off));
        if (p.unique_process_id == pid) {
            const ts: [*]const W.SYSTEM_THREAD_INFORMATION = @ptrCast(@alignCast(buf.ptr + off + @sizeOf(W.SYSTEM_PROCESS_INFORMATION)));
            for (ts[0..p.number_of_threads]) |t| {
                try out.append(gpa, .{ .tid = @truncate(t.unique_thread), .switches = t.context_switches, .cpu = t.kernel_time + t.user_time, .state = t.thread_state, .wait_reason = t.wait_reason });
            }
            return true;
        }
        if (p.next_entry_offset == 0) return false;
        off += p.next_entry_offset;
    }
}

/// Measure every thread of `pid` over `ms` milliseconds.
pub fn measure(gpa: std.mem.Allocator, pid: u32, ms: u32, out: *std.ArrayList(Thread)) !bool {
    var a: std.ArrayList(Raw) = .empty;
    defer a.deinit(gpa);
    var b: std.ArrayList(Raw) = .empty;
    defer b.deinit(gpa);
    if (!try snapshot(gpa, pid, &a)) return false;
    const t0 = W.nowNs();
    W.Sleep(ms);
    if (!try snapshot(gpa, pid, &b)) return false;
    const dt = @as(f64, @floatFromInt(W.nowNs() - t0)) / 1e9;

    // Modules of the process, to name each thread's start address.
    var mods: [512]?*anyopaque = undefined;
    var mod_count: usize = 0;
    const proc = W.OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_VM_READ, 0, pid);
    defer if (proc) |h| {
        _ = W.CloseHandle(h);
    };
    if (proc) |h| {
        var needed: u32 = 0;
        if (K32EnumProcessModulesEx(h, &mods, @sizeOf(@TypeOf(mods)), &needed, LIST_MODULES_ALL) != 0) {
            mod_count = @min(needed / @sizeOf(?*anyopaque), mods.len);
        }
    }

    out.clearRetainingCapacity();
    for (b.items) |t| {
        var before: ?Raw = null;
        for (a.items) |x| {
            if (x.tid == t.tid) before = x;
        }
        const sw: u32 = if (before) |x| t.switches -% x.switches else t.switches;
        const cpu: i64 = if (before) |x| t.cpu - x.cpu else t.cpu;
        var th: Thread = .{
            .tid = t.tid,
            .switches_per_s = @as(f64, @floatFromInt(sw)) / dt,
            .cpu_ms_per_s = @as(f64, @floatFromInt(@max(cpu, 0))) / 10_000.0 / dt,
            .state = t.state,
            .wait_reason = t.wait_reason,
            .start = 0,
        };
        if (OpenThread(THREAD_QUERY_INFORMATION, 0, t.tid) orelse OpenThread(THREAD_QUERY_LIMITED_INFORMATION, 0, t.tid)) |h| {
            defer _ = W.CloseHandle(h);
            var start: usize = 0;
            if (NtQueryInformationThread(h, ThreadQuerySetWin32StartAddress, &start, @sizeOf(usize), null) >= 0) th.start = start;
            var d: ?[*:0]u16 = null;
            if (GetThreadDescription(h, &d) >= 0) {
                if (d) |s| {
                    th.desc_len = @intCast(W.utf16ToUtf8(&th.desc, std.mem.span(s)).len);
                    _ = LocalFree(@ptrCast(s));
                }
            }
        }
        if (proc) |h| {
            for (mods[0..mod_count]) |m| {
                var mi: MODULEINFO = undefined;
                if (K32GetModuleInformation(h, m, &mi, @sizeOf(MODULEINFO)) == 0) continue;
                if (th.start >= mi.base and th.start < mi.base + mi.size) {
                    var n16: [64]u16 = undefined;
                    const n = K32GetModuleBaseNameW(h, m, &n16, n16.len);
                    th.module_len = @intCast(W.utf16ToUtf8(&th.module, n16[0..n]).len);
                    break;
                }
            }
        }
        try out.append(gpa, th);
    }
    std.mem.sort(Thread, out.items, {}, struct {
        fn more(_: void, x: Thread, y: Thread) bool {
            return x.switches_per_s > y.switches_per_s;
        }
    }.more);
    return true;
}

/// KWAIT_REASON names for the common ones.
pub fn waitReason(r: u32) []const u8 {
    return switch (r) {
        0 => "Executive",
        5 => "Suspended",
        6 => "UserRequest",
        13 => "WrUserRequest",
        15 => "WrQueue",
        31 => "WrAlertByThreadId",
        else => "other",
    };
}
