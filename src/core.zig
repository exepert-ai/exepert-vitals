//! Everything except the window: sampling, maths, history and the JSON
//! export. The CLI and the GUI both use it, and `zig build test` tests it.

const std = @import("std");

pub const win = @import("win.zig");
pub const stats = @import("stats.zig");
pub const tree = @import("tree.zig");
pub const kmt = @import("kmt.zig");
pub const frametrace = @import("frametrace.zig");
pub const model = @import("model.zig");
pub const history = @import("history.zig");
pub const report = @import("report.zig");
pub const sampler = @import("sampler.zig");
pub const rune_pipe = @import("rune_pipe.zig");
pub const fmt = @import("fmt.zig");
pub const cli = @import("cli.zig");
pub const sys = @import("sys.zig");
pub const threads = @import("threads.zig");
pub const palette = @import("palette.zig");
pub const settings = @import("settings.zig");

pub const version = @import("build_options").version;

/// Size of this program's exe on disk, or 0 when it cannot be read.
pub fn selfExeBytes() u64 {
    var path: [1024]u16 = undefined;
    const n = win.GetModuleFileNameW(null, &path, path.len - 1);
    if (n == 0 or n >= path.len - 1) return 0;
    path[n] = 0;
    const h = win.CreateFileW(path[0..n :0], 0, win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE, null, win.OPEN_EXISTING, win.FILE_ATTRIBUTE_NORMAL, null);
    if (h == win.INVALID_HANDLE_VALUE or h == 0) return 0;
    const handle: win.HANDLE = @ptrFromInt(h);
    defer _ = win.CloseHandle(handle);
    var size: i64 = 0;
    if (win.GetFileSizeEx(handle, &size) == 0) return 0;
    return @intCast(@max(size, 0));
}

test {
    _ = stats;
    _ = tree;
    _ = kmt;
    _ = frametrace;
    _ = model;
    _ = history;
    _ = report;
    _ = sampler;
    _ = rune_pipe;
    _ = fmt;
    _ = cli;
    _ = sys;
    _ = threads;
    _ = palette;
    _ = settings;
}
