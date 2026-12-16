//! exepert-vitals: every metric of a running app's process tree, in a
//! small window or on the command line.

const std = @import("std");
const core = @import("core");
const gui = @import("gui.zig");

const cli = core.cli;
const sys = core.sys;

// Logs go straight to stderr (when there is one), so `std.Io.Threaded`
// stays out of the exe.
pub const std_options: std.Options = .{ .logFn = logToStderr };

// `std.debug` would otherwise bring its own `std.Io.Threaded` (about
// 500 KB) for panics and stack traces; ours only needs a clock.
pub const std_options_debug_threaded_io: ?*std.Io.Threaded = null;
pub const std_options_debug_io: std.Io = sys.io_value;

pub const panic = std.debug.FullPanic(panicToStderr);

extern "kernel32" fn ExitProcess(code: u32) callconv(.winapi) noreturn;

fn panicToStderr(msg: []const u8, _: ?usize) noreturn {
    @branchHint(.cold);
    var buf: [256]u8 = undefined;
    var w: sys.HandleWriter = .stderr(&buf);
    w.interface.print("exepert-vitals panicked: {s}\n", .{msg}) catch {};
    w.interface.flush() catch {};
    ExitProcess(70);
}

fn logToStderr(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    var w: sys.HandleWriter = .stderr(&buf);
    const prefix = "[" ++ comptime level.asText() ++ "] " ++ (if (scope == .default) "" else @tagName(scope) ++ ": ");
    w.interface.print(prefix ++ format ++ "\n", args) catch {};
    w.interface.flush() catch {};
}

pub fn main(init: std.process.Init.Minimal) !u8 {
    // The C heap: small, and returns memory to Windows.
    const gpa = std.heap.c_allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw = try init.args.toSlice(arena);
    const args = try arena.alloc([]const u8, raw.len -| 1);
    for (args, 0..) |*a, i| a.* = raw[i + 1];

    var why: []const u8 = "";
    const parsed = cli.parse(args, &why) catch {
        var buf: [1024]u8 = undefined;
        var w: sys.HandleWriter = .stderr(&buf);
        w.interface.print("exepert-vitals: {s}\n\n{s}", .{ why, cli.usage }) catch {};
        w.interface.flush() catch {};
        return 2;
    };
    if (parsed.command == .gui) return gui.run(gpa, parsed, sys.env(arena, "USERPROFILE"));
    return cli.run(gpa, parsed);
}
