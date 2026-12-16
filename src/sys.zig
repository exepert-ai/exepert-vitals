//! Process plumbing without `std.Io.Threaded`, which alone adds about
//! 500 KB to the exe: a tiny `std.Io` (clock and sleep, the rest failing)
//! for dvui, and a `std.Io.Writer` over a Win32 handle for stdout, stderr
//! and files.

const std = @import("std");
const W = @import("win.zig");

extern "kernel32" fn GetStdHandle(n: u32) callconv(.winapi) usize;
extern "kernel32" fn WriteFile(h: W.HANDLE, buf: [*]const u8, len: u32, written: ?*u32, overlapped: ?*anyopaque) callconv(.winapi) W.BOOL;
extern "kernel32" fn CreateDirectoryW(path: [*:0]const u16, sa: ?*anyopaque) callconv(.winapi) W.BOOL;
extern "kernel32" fn SleepEx(ms: u32, alertable: W.BOOL) callconv(.winapi) u32;

const GENERIC_WRITE: u32 = 0x40000000;
const CREATE_ALWAYS: u32 = 2;
const ERROR_ALREADY_EXISTS: u32 = 183;

// ------------------------------------------------------------ Io

const vtable: std.Io.VTable = blk: {
    var v = std.Io.failing.vtable.*;
    v.now = now;
    v.sleep = sleep;
    v.swapCancelProtection = swapCancelProtection;
    break :blk v;
};

/// Clock and sleep work; files, networking and threads fail. Enough for
/// dvui on one thread, and for `std.debug` (see main.zig).
pub const io_value: std.Io = .{ .userdata = null, .vtable = &vtable };

pub fn io() std.Io {
    return io_value;
}

fn swapCancelProtection(_: ?*anyopaque, new: std.Io.CancelProtection) std.Io.CancelProtection {
    return new;
}

fn now(_: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
    return switch (clock) {
        .real => .{ .nanoseconds = @as(i96, W.unixMs()) * std.time.ns_per_ms },
        else => .{ .nanoseconds = @intCast(W.nowNs()) },
    };
}

fn sleep(_: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
    const ns: i96 = switch (timeout) {
        .none => return,
        .duration => |d| d.raw.nanoseconds,
        .deadline => |d| d.raw.nanoseconds - now(null, d.clock).nanoseconds,
    };
    if (ns <= 0) {
        _ = SleepEx(0, 0);
        return;
    }
    const ms: u32 = @intCast(@min(@divFloor(ns + std.time.ns_per_ms - 1, std.time.ns_per_ms), std.math.maxInt(u32) - 1));
    _ = SleepEx(ms, 0);
}

// ------------------------------------------------------------ writers

pub const HandleWriter = struct {
    handle: ?W.HANDLE,
    owned: bool = false,
    interface: std.Io.Writer,

    pub fn init(handle: ?W.HANDLE, buffer: []u8) HandleWriter {
        return .{ .handle = handle, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
    }

    pub fn stdout(buffer: []u8) HandleWriter {
        return .init(stdHandle(@bitCast(@as(i32, -11))), buffer);
    }

    pub fn stderr(buffer: []u8) HandleWriter {
        return .init(stdHandle(@bitCast(@as(i32, -12))), buffer);
    }

    /// Create (or truncate) a file for writing.
    pub fn create(path: []const u8, buffer: []u8) error{CreateFailed}!HandleWriter {
        var p16: [1024]u16 = undefined;
        const z = W.utf8ToUtf16Z(&p16, path) orelse return error.CreateFailed;
        const h = W.CreateFileW(z, GENERIC_WRITE, W.FILE_SHARE_READ, null, CREATE_ALWAYS, W.FILE_ATTRIBUTE_NORMAL, null);
        if (h == W.INVALID_HANDLE_VALUE or h == 0) return error.CreateFailed;
        var w: HandleWriter = .init(@ptrFromInt(h), buffer);
        w.owned = true;
        return w;
    }

    pub fn close(self: *HandleWriter) void {
        if (self.owned) {
            if (self.handle) |h| _ = W.CloseHandle(h);
        }
        self.handle = null;
    }

    fn writeAllRaw(self: *HandleWriter, bytes: []const u8) std.Io.Writer.Error!void {
        const h = self.handle orelse return; // no console: drop the output
        var rest = bytes;
        while (rest.len > 0) {
            var n: u32 = 0;
            const chunk: u32 = @intCast(@min(rest.len, 1 << 30));
            if (WriteFile(h, rest.ptr, chunk, &n, null) == 0 or n == 0) return error.WriteFailed;
            rest = rest[n..];
        }
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *HandleWriter = @alignCast(@fieldParentPtr("interface", w));
        try self.writeAllRaw(w.buffer[0..w.end]);
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try self.writeAllRaw(d);
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            try self.writeAllRaw(last);
            n += last.len;
        }
        return n;
    }
};

fn stdHandle(which: u32) ?W.HANDLE {
    const h = GetStdHandle(which);
    if (h == 0 or h == W.INVALID_HANDLE_VALUE) return null;
    return @ptrFromInt(h);
}

/// Create a directory and its parents; fine if it exists.
pub fn makePath(path: []const u8) bool {
    var p16: [1024]u16 = undefined;
    var i: usize = 0;
    while (i <= path.len) : (i += 1) {
        if (i == path.len or path[i] == '\\' or path[i] == '/') {
            if (i == 0 or (i == 2 and path[1] == ':')) continue;
            const z = W.utf8ToUtf16Z(&p16, path[0..i]) orelse return false;
            if (CreateDirectoryW(z, null) == 0 and W.GetLastError() != ERROR_ALREADY_EXISTS) {
                if (i == path.len) return false;
            }
        }
    }
    return true;
}

/// An environment variable as UTF-8, or null.
pub fn env(gpa: std.mem.Allocator, name: []const u8) ?[]u8 {
    var n16: [64]u16 = undefined;
    const z = W.utf8ToUtf16Z(&n16, name) orelse return null;
    var v16: [1024]u16 = undefined;
    const len = W.GetEnvironmentVariableW(z, &v16, v16.len);
    if (len == 0 or len >= v16.len) return null;
    const out = gpa.alloc(u8, len * 3) catch return null;
    return out[0..W.utf16ToUtf8(out, v16[0..len]).len];
}

extern "kernel32" fn MoveFileExW(from: [*:0]const u16, to: [*:0]const u16, flags: u32) callconv(.winapi) W.BOOL;
const MOVEFILE_REPLACE_EXISTING: u32 = 0x1;
const MOVEFILE_WRITE_THROUGH: u32 = 0x8;

/// A whole file, up to `max` bytes, or null when it is missing, larger or
/// unreadable.
pub fn readFileAlloc(gpa: std.mem.Allocator, path: []const u8, max: usize) ?[]u8 {
    var p16: [1024]u16 = undefined;
    const z = W.utf8ToUtf16Z(&p16, path) orelse return null;
    const h = W.CreateFileW(z, W.GENERIC_READ, W.FILE_SHARE_READ | W.FILE_SHARE_WRITE, null, W.OPEN_EXISTING, W.FILE_ATTRIBUTE_NORMAL, null);
    if (h == W.INVALID_HANDLE_VALUE or h == 0) return null;
    const handle: W.HANDLE = @ptrFromInt(h);
    defer _ = W.CloseHandle(handle);
    var size: i64 = 0;
    if (W.GetFileSizeEx(handle, &size) == 0 or size < 0 or @as(u64, @intCast(size)) > max) return null;
    const out = gpa.alloc(u8, @intCast(size)) catch return null;
    var done: usize = 0;
    while (done < out.len) {
        var n: u32 = 0;
        if (W.ReadFile(handle, out.ptr + done, @intCast(@min(out.len - done, 1 << 30)), &n, null) == 0 or n == 0) {
            gpa.free(out);
            return null;
        }
        done += n;
    }
    return out;
}

/// Move `from` over `to` in one step (a written temp file becomes the real one).
pub fn replaceFile(from: []const u8, to: []const u8) bool {
    var from16: [1024]u16 = undefined;
    var t16: [1024]u16 = undefined;
    const fz = W.utf8ToUtf16Z(&from16, from) orelse return false;
    const tz = W.utf8ToUtf16Z(&t16, to) orelse return false;
    return MoveFileExW(fz, tz, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) != 0;
}

test "the small Io tells time and sleeps" {
    const i = io();
    const a = std.Io.Clock.awake.now(i);
    try i.sleep(.fromMilliseconds(5), .awake);
    const b = std.Io.Clock.awake.now(i);
    try std.testing.expect(b.nanoseconds - a.nanoseconds >= 4 * std.time.ns_per_ms);
    const real = std.Io.Clock.real.now(i);
    try std.testing.expect(real.nanoseconds > 1_700_000_000 * std.time.ns_per_s);
}

test "a handle writer with no handle drops output" {
    var buf: [8]u8 = undefined;
    var w: HandleWriter = .init(null, &buf);
    try w.interface.print("{s}", .{"more than eight bytes"});
    try w.interface.flush();
}
