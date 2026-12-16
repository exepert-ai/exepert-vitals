//! Command line: `once` prints a snapshot, `record` writes a JSON report
//! made to be handed to an agent. With no command the window opens.

const std = @import("std");
const core = @import("core.zig");
const win = core.win;
const model = core.model;
const sampler = core.sampler;
const report = core.report;
const fmt = core.fmt;
const sys = core.sys;

pub const usage =
    \\exepert-vitals: every metric of a running app's process tree.
    \\
    \\Usage:
    \\  exepert-vitals [--name <exe> | --pid <n>] [options]   open the window
    \\  exepert-vitals once   (--name <exe> | --pid <n>) [--json] [options]
    \\  exepert-vitals record (--name <exe> | --pid <n>) --seconds <s> --out <file.json> [options]
    \\  exepert-vitals threads --pid <n> [--seconds <s>]   which threads wake up, and from where
    \\  exepert-vitals --help | --version
    \\
    \\Options:
    \\  --name <exe>          watch every process with this image name and its children
    \\                        (".exe" optional, any case)
    \\  --pid <n>             watch this process and its children
    \\  --interval-ms <n>     time between samples (default 1000)
    \\  --frame-trace <file>  follow an EXEPERT_FRAME_TRACE log (the GPUI build's stderr)
    \\  --no-gpu              skip the GPU statistics
    \\  --renderer <r>        (window) warp (default: software, no GPU driver loaded)
    \\                        or hardware (the GPU's Direct3D 11 driver)
    \\  --json                (once) print JSON instead of a table
    \\  --seconds <s>         (record) how long to record
    \\  --out <file>          (record) where to write the report; "-" for stdout
    \\
    \\Exit codes: 0 ok, 2 bad arguments, 3 target not running (the JSON is still written).
    \\
;

pub const Command = enum { gui, once, record, threads, help, version };

/// How the window is drawn. `warp` is Direct3D 11's software rasteriser
/// on the UI thread: no GPU driver in the process, so no driver threads or
/// driver memory, and the monitor does not touch the GPU it measures.
pub const Renderer = enum { warp, hardware };

pub const Args = struct {
    command: Command = .gui,
    target: sampler.Target = .none,
    target_text: []const u8 = "",
    interval_ms: u32 = 1000,
    frame_trace: ?[]const u8 = null,
    gpu: bool = true,
    json: bool = false,
    seconds: u32 = 0,
    out: ?[]const u8 = null,
    renderer: Renderer = .warp,
    /// Which of these were given on the command line: the window's saved
    /// settings give the rest.
    interval_set: bool = false,
    gpu_set: bool = false,
    renderer_set: bool = false,
};

pub const ParseError = error{ BadArgs, OutOfMemory };

/// Parse `argv[1..]`. Writes a reason to `why` on error.
pub fn parse(argv: []const []const u8, why: *[]const u8) ParseError!Args {
    var a: Args = .{};
    var i: usize = 0;
    if (argv.len > 0) {
        const c = argv[0];
        if (std.mem.eql(u8, c, "once")) {
            a.command = .once;
            i = 1;
        } else if (std.mem.eql(u8, c, "record")) {
            a.command = .record;
            i = 1;
        } else if (std.mem.eql(u8, c, "threads")) {
            a.command = .threads;
            i = 1;
        } else if (std.mem.eql(u8, c, "gui")) {
            i = 1;
        }
    }
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        const Value = struct {
            fn next(list: []const []const u8, at: *usize, w: *[]const u8, name: []const u8) ParseError![]const u8 {
                if (at.* + 1 >= list.len) {
                    w.* = name;
                    return error.BadArgs;
                }
                at.* += 1;
                return list[at.*];
            }
        };
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "help")) {
            a.command = .help;
            return a;
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) {
            a.command = .version;
            return a;
        } else if (std.mem.eql(u8, arg, "--name")) {
            const v = try Value.next(argv, &i, why, "--name needs an image name");
            var n: model.ProcName = .{};
            n.set(v);
            a.target = .{ .name = n };
            a.target_text = v;
        } else if (std.mem.eql(u8, arg, "--pid")) {
            const v = try Value.next(argv, &i, why, "--pid needs a number");
            const pid = std.fmt.parseInt(u32, v, 10) catch {
                why.* = "--pid needs a number";
                return error.BadArgs;
            };
            a.target = .{ .pid = pid };
            a.target_text = v;
        } else if (std.mem.eql(u8, arg, "--interval-ms")) {
            const v = try Value.next(argv, &i, why, "--interval-ms needs a number");
            a.interval_ms = std.fmt.parseInt(u32, v, 10) catch {
                why.* = "--interval-ms needs a number";
                return error.BadArgs;
            };
            if (a.interval_ms < 100) {
                why.* = "--interval-ms must be at least 100";
                return error.BadArgs;
            }
            a.interval_set = true;
        } else if (std.mem.eql(u8, arg, "--frame-trace")) {
            a.frame_trace = try Value.next(argv, &i, why, "--frame-trace needs a file");
        } else if (std.mem.eql(u8, arg, "--renderer")) {
            const v = try Value.next(argv, &i, why, "--renderer needs warp or hardware");
            a.renderer = std.meta.stringToEnum(Renderer, v) orelse {
                why.* = "--renderer needs warp or hardware";
                return error.BadArgs;
            };
            a.renderer_set = true;
        } else if (std.mem.eql(u8, arg, "--no-gpu")) {
            a.gpu = false;
            a.gpu_set = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            a.json = true;
        } else if (std.mem.eql(u8, arg, "--seconds")) {
            const v = try Value.next(argv, &i, why, "--seconds needs a number");
            a.seconds = std.fmt.parseInt(u32, v, 10) catch {
                why.* = "--seconds needs a number";
                return error.BadArgs;
            };
        } else if (std.mem.eql(u8, arg, "--out")) {
            a.out = try Value.next(argv, &i, why, "--out needs a file");
        } else {
            why.* = arg;
            return error.BadArgs;
        }
    }
    switch (a.command) {
        .threads => if (a.target != .pid) {
            why.* = "threads needs --pid <n>";
            return error.BadArgs;
        },
        .once, .record => if (a.target == .none) {
            why.* = "give --name <exe> or --pid <n>";
            return error.BadArgs;
        },
        else => {},
    }
    if (a.command == .record) {
        if (a.seconds == 0) {
            why.* = "record needs --seconds";
            return error.BadArgs;
        }
        if (a.out == null) {
            why.* = "record needs --out <file.json> (or - for stdout)";
            return error.BadArgs;
        }
    }
    return a;
}

var stop_requested = std.atomic.Value(bool).init(false);

fn onCtrl(kind: u32) callconv(.winapi) i32 {
    _ = kind;
    stop_requested.store(true, .release);
    return 1;
}
extern "kernel32" fn SetConsoleCtrlHandler(handler: ?*const fn (u32) callconv(.winapi) i32, add: i32) callconv(.winapi) i32;

/// Sleep until `deadline_ns` (monotonic), waking early on Ctrl+C.
fn sleepUntil(deadline_ns: u64) void {
    while (!stop_requested.load(.acquire)) {
        const now = win.nowNs();
        if (now >= deadline_ns) return;
        const left_ms: u32 = @intCast(@min((deadline_ns - now) / std.time.ns_per_ms + 1, 200));
        win.Sleep(left_ms);
    }
}

pub fn run(gpa: std.mem.Allocator, a: Args) !u8 {
    var out_buf: [8192]u8 = undefined;
    var stdout_w: sys.HandleWriter = .stdout(&out_buf);
    const out = &stdout_w.interface;
    var err_buf: [1024]u8 = undefined;
    var stderr_w: sys.HandleWriter = .stderr(&err_buf);
    const err = &stderr_w.interface;
    defer out.flush() catch {};
    defer err.flush() catch {};

    switch (a.command) {
        .help => {
            try out.writeAll(usage);
            return 0;
        },
        .version => {
            try out.print("exepert-vitals {s}\n", .{core.version});
            return 0;
        },
        .gui => unreachable,
        .once => return once(gpa, out, a),
        .threads => return threadsCmd(gpa, out, a),
        .record => return record(gpa, out, err, a),
    }
}

fn threadsCmd(gpa: std.mem.Allocator, out: *std.Io.Writer, a: Args) !u8 {
    const seconds = if (a.seconds == 0) 5 else a.seconds;
    var list: std.ArrayList(core.threads.Thread) = .empty;
    defer list.deinit(gpa);
    if (!try core.threads.measure(gpa, a.target.pid, seconds * 1000, &list)) {
        try out.print("pid {d} is not running\n", .{a.target.pid});
        return 3;
    }
    var total: f64 = 0;
    for (list.items) |t| total += t.switches_per_s;
    try out.print("pid {d}: {d} threads, {d:.1} wake-ups/s over {d} s\n", .{ a.target.pid, list.items.len, total, seconds });
    try out.print("  {s:>7} {s:>9} {s:>8}  {s:<14} {s:<28} {s}\n", .{ "TID", "WAKE/s", "CPU ms/s", "WAITING ON", "START MODULE", "NAME" });
    for (list.items) |*t| {
        try out.print("  {d:>7} {d:>9.1} {d:>8.2}  {s:<14} {s:<28} {s}\n", .{ t.tid, t.switches_per_s, t.cpu_ms_per_s, core.threads.waitReason(t.wait_reason), if (t.module_len > 0) t.moduleName() else "?", t.description() });
    }
    return 0;
}

fn once(gpa: std.mem.Allocator, out: *std.Io.Writer, a: Args) !u8 {
    var s = try sampler.Sampler.init(gpa, .{ .gpu = a.gpu, .frame_trace_path = a.frame_trace });
    defer s.deinit();
    s.setTarget(a.target);
    var snap: model.Snapshot = .{};
    defer snap.deinit(gpa);
    // Two samples: rates (CPU, wake-ups, I/O, GPU engines) need an interval.
    try s.sample(&snap);
    win.Sleep(a.interval_ms);
    try s.sample(&snap);
    const info: report.Info = .{
        .version = core.version,
        .mode = "once",
        .target = a.target_text,
        .interval_ms = a.interval_ms,
        .exe_bytes = core.selfExeBytes(),
        .gpu = a.gpu,
        .frame_trace = a.frame_trace,
        .drives = snap.driveSlice(),
        .top = snap.topSlice(),
    };
    if (a.json) {
        try report.writeSnapshot(out, &snap, info);
    } else {
        try printTable(out, &snap, a);
    }
    return if (snap.target_found) 0 else 3;
}

fn record(gpa: std.mem.Allocator, out: *std.Io.Writer, err: *std.Io.Writer, a: Args) !u8 {
    var s = try sampler.Sampler.init(gpa, .{ .gpu = a.gpu, .frame_trace_path = a.frame_trace });
    defer s.deinit();
    s.setTarget(a.target);
    const interval_ns: u64 = @as(u64, a.interval_ms) * std.time.ns_per_ms;
    const total_ns: u64 = @as(u64, a.seconds) * std.time.ns_per_s;
    const samples: usize = @intCast(total_ns / interval_ns + 1);
    var h = try core.history.History.init(gpa, samples + 1);
    defer h.deinit();
    var snap: model.Snapshot = .{};
    defer snap.deinit(gpa);
    _ = SetConsoleCtrlHandler(onCtrl, 1);

    try err.print("recording {s} for {d} s every {d} ms (Ctrl+C stops early)\n", .{ a.target_text, a.seconds, a.interval_ms });
    try err.flush();
    const start = win.nowNs();
    var k: u64 = 0;
    var last_note: u64 = 0;
    while (true) {
        try s.sample(&snap);
        try h.push(&snap);
        k += 1;
        const elapsed = win.nowNs() - start;
        if (k >= samples or stop_requested.load(.acquire)) break;
        if (elapsed / (10 * std.time.ns_per_s) != last_note) {
            last_note = elapsed / (10 * std.time.ns_per_s);
            var b: [32]u8 = undefined;
            try err.print("  {d:>4} s  {d} processes  commit {s}\n", .{ elapsed / std.time.ns_per_s, snap.totals.procs, fmt.bytes(&b, snap.totals.commit) });
            try err.flush();
        }
        sleepUntil(start + k * interval_ns);
    }
    const info: report.Info = .{
        .version = core.version,
        .mode = "record",
        .target = a.target_text,
        .interval_ms = a.interval_ms,
        .exe_bytes = core.selfExeBytes(),
        .gpu = a.gpu,
        .frame_trace = a.frame_trace,
        .drives = snap.driveSlice(),
        .top = snap.topSlice(),
    };
    const path = a.out.?;
    if (std.mem.eql(u8, path, "-")) {
        try report.writeReport(out, gpa, &h, info);
    } else {
        var fbuf: [16 * 1024]u8 = undefined;
        var fw = sys.HandleWriter.create(path, &fbuf) catch {
            try err.print("could not create {s}\n", .{path});
            return 2;
        };
        defer fw.close();
        try report.writeReport(&fw.interface, gpa, &h, info);
        try fw.interface.flush();
        try err.print("wrote {s} ({d} samples)\n", .{ path, h.count() });
    }
    var found = false;
    for (0..h.count()) |i| found = found or h.at(i).target_found;
    if (!found) try err.print("{s} was not running\n", .{a.target_text});
    return if (found) 0 else 3;
}

fn printTable(w: *std.Io.Writer, snap: *const model.Snapshot, a: Args) !void {
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    var b3: [32]u8 = undefined;
    var b4: [32]u8 = undefined;
    var b5: [32]u8 = undefined;
    var b6: [32]u8 = undefined;
    var b7: [32]u8 = undefined;
    var nb: [96]u8 = undefined;
    if (!snap.target_found) {
        try w.print("{s} is not running\n\n", .{a.target_text});
    } else {
        try w.print("{s}: {d} processes\n", .{ a.target_text, snap.totals.procs });
        try w.print("  {s:<7} {s:<18} {s:<26} {s:>6} {s:>9} {s:>9} {s:>9} {s:>4} {s:>6} {s:>7} {s:>9} {s:>5}\n", .{ "PID", "KIND", "NAME", "CPU", "PRIV WS", "COMMIT", "WS", "THR", "HANDLE", "WAKE/s", "GPU MEM", "GPU" });
        for (snap.rows.items) |*r| {
            var indent: [32]u8 = undefined;
            const depth = @min(r.depth, 8);
            @memset(indent[0 .. depth * 2], ' ');
            const name = std.fmt.bufPrint(&nb, "{s}{s}", .{ indent[0 .. depth * 2], r.name.get() }) catch r.name.get();
            try w.print("  {d:<7} {s:<18} {s:<26} {s:>6} {s:>9} {s:>9} {s:>9} {d:>4} {d:>6} {s:>7} {s:>9} {s:>5}\n", .{
                r.pid,                          r.kind.label(),                     name,
                fmt.pct(&b1, r.cpu_pct),        fmt.bytes(&b2, r.private_ws),       fmt.bytes(&b3, r.commit),
                fmt.bytes(&b4, r.ws),           r.threads,                          r.handles,
                fmt.rate(&b5, r.wakeups_per_s), fmt.optBytes(&b6, r.gpu_dedicated), fmt.optPct(&b7, r.gpu_pct),
            });
        }
        const t = &snap.totals;
        try w.print("  {s:<7} {s:<18} {s:<26} {s:>6} {s:>9} {s:>9} {s:>9} {d:>4} {d:>6} {s:>7} {s:>9} {s:>5}\n\n", .{
            "total",                        "",                                                            "",
            fmt.pct(&b1, t.cpu_pct),        fmt.bytes(&b2, t.private_ws),                                  fmt.bytes(&b3, t.commit),
            fmt.bytes(&b4, t.ws),           t.threads,                                                     t.handles,
            fmt.rate(&b5, t.wakeups_per_s), if (t.gpu_available) fmt.bytes(&b6, t.gpu_dedicated) else "-", if (t.gpu_available) fmt.pct(&b7, t.gpu_pct) else "-",
        });
    }
    const s = &snap.system;
    try w.print("system    commit {s} of {s}   page file {s} ({s} in use)   RAM free {s} of {s}\n", .{
        fmt.bytes(&b1, s.commit_total),   fmt.bytes(&b2, s.commit_limit),
        fmt.bytes(&b3, s.pagefile_total), fmt.bytes(&b4, s.pagefile_in_use),
        fmt.bytes(&b5, s.phys_available), fmt.bytes(&b6, s.phys_total),
    });
    try w.writeAll("drives   ");
    for (snap.driveSlice()) |d| try w.print(" {c}: {s} free", .{ d.letter, fmt.bytes(&b1, d.free) });
    try w.writeAll("\n");
    const e = &snap.explorer;
    try w.print("explorer  pid {d}  private {s}  leak rate needs a minute of samples (use record or the window)\n", .{ e.pid, fmt.bytes(&b1, e.commit) });
    const m = &snap.self_row;
    try w.print("monitor   pid {d}  commit {s}  private WS {s}  sample {d:.1} ms\n", .{ m.pid, fmt.bytes(&b1, m.commit), fmt.bytes(&b2, m.private_ws), snap.sample_ms });
    try w.writeAll("top private memory\n");
    for (snap.topSlice(), 1..) |t, i| try w.print("  {d:>2}. {s:<32} {d:>7}  {s}\n", .{ i, t.name.get(), t.pid, fmt.bytes(&b1, t.commit) });
}

test "arguments for record and once" {
    var why: []const u8 = "";
    const r = try parse(&.{ "record", "--name", "exepert-desktop", "--seconds", "60", "--out", "r.json" }, &why);
    try std.testing.expectEqual(Command.record, r.command);
    try std.testing.expectEqualStrings("exepert-desktop", r.target.name.get());
    try std.testing.expectEqual(@as(u32, 60), r.seconds);
    const o = try parse(&.{ "once", "--pid", "42", "--json", "--no-gpu" }, &why);
    try std.testing.expectEqual(@as(u32, 42), o.target.pid);
    try std.testing.expect(o.json and !o.gpu);
    try std.testing.expectError(error.BadArgs, parse(&.{ "record", "--name", "x" }, &why));
    try std.testing.expectError(error.BadArgs, parse(&.{"once"}, &why));
    try std.testing.expectError(error.BadArgs, parse(&.{"--bogus"}, &why));
    try std.testing.expectEqual(Command.gui, (try parse(&.{}, &why)).command);
    try std.testing.expectEqual(Command.help, (try parse(&.{ "once", "--help" }, &why)).command);
}
