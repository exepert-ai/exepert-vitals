//! The JSON exports: a recording (time series plus p50/p95/max per metric),
//! made to be handed to an agent, and a one-shot snapshot.
//!
//! Units are in the key names: `_bytes`, `_per_s`, `_pct`, `_ms`. CPU is a
//! share of all logical processors (Task Manager's way); GPU is the busiest
//! engine type's share. A value that was not available is `null`.

const std = @import("std");
const model = @import("model.zig");
const history = @import("history.zig");
const stats = @import("stats.zig");

pub const report_schema = "exepert-vitals/report/1";
pub const snapshot_schema = "exepert-vitals/snapshot/1";

pub const Budgets = struct {
    pub const exe_bytes: u64 = 2 * 1024 * 1024;
    pub const idle_private_bytes: u64 = 15 * 1024 * 1024;
    pub const interval_ms: u64 = 1000;
    pub const minimised_wakeups: u64 = 0;
};

pub const Info = struct {
    version: []const u8,
    /// `record`, `export` or `once`.
    mode: []const u8,
    target: []const u8,
    interval_ms: u64,
    exe_bytes: u64 = 0,
    gpu: bool = true,
    frame_trace: ?[]const u8 = null,
    drives: []const model.Drive = &.{},
    top: []const model.Top = &.{},
};

/// A small streaming JSON writer: keys on their own indented lines, arrays
/// of numbers on one line.
pub const Json = struct {
    w: *std.Io.Writer,
    depth: u8 = 0,
    first: [32]bool = @splat(true),
    /// Whether each open container is an object (keys on new lines).
    object: [32]bool = @splat(false),
    after_key: bool = false,

    fn sep(self: *Json) !void {
        if (self.after_key) {
            self.after_key = false;
            return;
        }
        if (self.depth == 0) return;
        if (!self.first[self.depth]) try self.w.writeByte(',');
        self.first[self.depth] = false;
        if (self.object[self.depth]) try self.newline();
    }

    fn newline(self: *Json) !void {
        try self.w.writeByte('\n');
        try self.w.splatByteAll(' ', @as(usize, self.depth) * 2);
    }

    fn open(self: *Json, c: u8, is_object: bool) !void {
        try self.sep();
        try self.w.writeByte(c);
        self.depth += 1;
        self.first[self.depth] = true;
        self.object[self.depth] = is_object;
    }

    fn close(self: *Json, c: u8) !void {
        const had = !self.first[self.depth];
        const was_object = self.object[self.depth];
        self.depth -= 1;
        if (had and was_object) try self.newline();
        try self.w.writeByte(c);
    }

    pub fn beginObject(self: *Json) !void {
        try self.open('{', true);
    }
    pub fn endObject(self: *Json) !void {
        try self.close('}');
    }
    pub fn beginArray(self: *Json) !void {
        try self.open('[', false);
    }
    /// An array whose elements are objects, one per line.
    pub fn beginArrayLines(self: *Json) !void {
        try self.open('[', true);
    }
    pub fn endArray(self: *Json) !void {
        try self.close(']');
    }

    pub fn key(self: *Json, k: []const u8) !void {
        try self.sep();
        try self.writeString(k);
        try self.w.writeAll(": ");
        self.after_key = true;
    }

    pub fn string(self: *Json, s: []const u8) !void {
        try self.sep();
        try self.writeString(s);
    }

    fn writeString(self: *Json, s: []const u8) !void {
        try self.w.writeByte('"');
        for (s) |c| switch (c) {
            '"' => try self.w.writeAll("\\\""),
            '\\' => try self.w.writeAll("\\\\"),
            '\n' => try self.w.writeAll("\\n"),
            '\r' => try self.w.writeAll("\\r"),
            '\t' => try self.w.writeAll("\\t"),
            0...8, 11, 12, 14...0x1f => try self.w.print("\\u{x:0>4}", .{c}),
            else => try self.w.writeByte(c),
        };
        try self.w.writeByte('"');
    }

    pub fn int(self: *Json, v: anytype) !void {
        try self.sep();
        try self.w.print("{d}", .{v});
    }

    /// A number with at most three decimals; NaN and infinities are null.
    pub fn num(self: *Json, v: f64) !void {
        try self.sep();
        try writeNum(self.w, v);
    }

    pub fn boolean(self: *Json, v: bool) !void {
        try self.sep();
        try self.w.writeAll(if (v) "true" else "false");
    }

    pub fn nul(self: *Json) !void {
        try self.sep();
        try self.w.writeAll("null");
    }

    pub fn optNum(self: *Json, v: ?f64) !void {
        if (v) |x| try self.num(x) else try self.nul();
    }

    pub fn optInt(self: *Json, v: ?u64) !void {
        if (v) |x| try self.int(x) else try self.nul();
    }
};

fn writeNum(w: *std.Io.Writer, v: f64) !void {
    if (std.math.isNan(v) or std.math.isInf(v)) return w.writeAll("null");
    const r = @round(v);
    if (@abs(v - r) < 0.0005 and @abs(r) < 9.0e15) {
        const i: i64 = @intFromFloat(r);
        return w.print("{d}", .{i});
    }
    var buf: [64]u8 = undefined;
    var s = std.fmt.bufPrint(&buf, "{d:.3}", .{v}) catch return w.writeAll("null");
    while (s.len > 0 and s[s.len - 1] == '0') s = s[0 .. s.len - 1];
    if (s.len > 0 and s[s.len - 1] == '.') s = s[0 .. s.len - 1];
    try w.writeAll(s);
}

fn summaryObject(j: *Json, s: stats.Summary) !void {
    try j.beginObject();
    if (s.n == 0) {
        try j.key("n");
        try j.int(0);
        try j.endObject();
        return;
    }
    try j.key("p50");
    try j.num(s.p50);
    try j.key("p95");
    try j.num(s.p95);
    try j.key("max");
    try j.num(s.max);
    try j.key("min");
    try j.num(s.min);
    try j.key("mean");
    try j.num(s.mean);
    try j.key("last");
    try j.num(s.last);
    try j.key("n");
    try j.int(s.n);
    try j.endObject();
}

const Getter = *const fn (*const history.Point) f64;

const tree_metrics = [_]struct { name: []const u8, get: Getter }{
    .{ .name = "procs", .get = struct {
        fn f(p: *const history.Point) f64 {
            return @floatFromInt(p.totals.procs);
        }
    }.f },
    .{ .name = "cpu_pct", .get = struct {
        fn f(p: *const history.Point) f64 {
            return p.totals.cpu_pct;
        }
    }.f },
    .{ .name = "private_ws_bytes", .get = struct {
        fn f(p: *const history.Point) f64 {
            return @floatFromInt(p.totals.private_ws);
        }
    }.f },
    .{ .name = "ws_bytes", .get = struct {
        fn f(p: *const history.Point) f64 {
            return @floatFromInt(p.totals.ws);
        }
    }.f },
    .{ .name = "commit_bytes", .get = struct {
        fn f(p: *const history.Point) f64 {
            return @floatFromInt(p.totals.commit);
        }
    }.f },
    .{ .name = "threads", .get = struct {
        fn f(p: *const history.Point) f64 {
            return @floatFromInt(p.totals.threads);
        }
    }.f },
    .{ .name = "handles", .get = struct {
        fn f(p: *const history.Point) f64 {
            return @floatFromInt(p.totals.handles);
        }
    }.f },
    .{ .name = "page_faults_per_s", .get = struct {
        fn f(p: *const history.Point) f64 {
            return p.totals.faults_per_s;
        }
    }.f },
    .{ .name = "io_read_bytes_per_s", .get = struct {
        fn f(p: *const history.Point) f64 {
            return p.totals.io_read_bps;
        }
    }.f },
    .{ .name = "io_write_bytes_per_s", .get = struct {
        fn f(p: *const history.Point) f64 {
            return p.totals.io_write_bps;
        }
    }.f },
    .{ .name = "wakeups_per_s", .get = struct {
        fn f(p: *const history.Point) f64 {
            return p.totals.wakeups_per_s;
        }
    }.f },
    .{ .name = "gpu_dedicated_bytes", .get = struct {
        fn f(p: *const history.Point) f64 {
            return if (p.totals.gpu_available) @floatFromInt(p.totals.gpu_dedicated) else std.math.nan(f64);
        }
    }.f },
    .{ .name = "gpu_shared_bytes", .get = struct {
        fn f(p: *const history.Point) f64 {
            return if (p.totals.gpu_available) @floatFromInt(p.totals.gpu_shared) else std.math.nan(f64);
        }
    }.f },
    .{ .name = "gpu_pct", .get = struct {
        fn f(p: *const history.Point) f64 {
            return if (p.totals.gpu_available) p.totals.gpu_pct else std.math.nan(f64);
        }
    }.f },
};

const ProcGetter = *const fn (*const history.ProcPoint) f64;
const proc_metrics = [_]struct { name: []const u8, get: ProcGetter }{
    .{ .name = "cpu_pct", .get = struct {
        fn f(p: *const history.ProcPoint) f64 {
            return p.cpu_pct;
        }
    }.f },
    .{ .name = "private_ws_bytes", .get = struct {
        fn f(p: *const history.ProcPoint) f64 {
            return @floatFromInt(p.private_ws);
        }
    }.f },
    .{ .name = "ws_bytes", .get = struct {
        fn f(p: *const history.ProcPoint) f64 {
            return @floatFromInt(p.ws);
        }
    }.f },
    .{ .name = "commit_bytes", .get = struct {
        fn f(p: *const history.ProcPoint) f64 {
            return @floatFromInt(p.commit);
        }
    }.f },
    .{ .name = "threads", .get = struct {
        fn f(p: *const history.ProcPoint) f64 {
            return @floatFromInt(p.threads);
        }
    }.f },
    .{ .name = "handles", .get = struct {
        fn f(p: *const history.ProcPoint) f64 {
            return @floatFromInt(p.handles);
        }
    }.f },
    .{ .name = "page_faults_per_s", .get = struct {
        fn f(p: *const history.ProcPoint) f64 {
            return p.faults_per_s;
        }
    }.f },
    .{ .name = "io_read_bytes_per_s", .get = struct {
        fn f(p: *const history.ProcPoint) f64 {
            return p.io_read_bps;
        }
    }.f },
    .{ .name = "io_write_bytes_per_s", .get = struct {
        fn f(p: *const history.ProcPoint) f64 {
            return p.io_write_bps;
        }
    }.f },
    .{ .name = "wakeups_per_s", .get = struct {
        fn f(p: *const history.ProcPoint) f64 {
            return p.wakeups_per_s;
        }
    }.f },
    .{ .name = "gpu_dedicated_bytes", .get = struct {
        fn f(p: *const history.ProcPoint) f64 {
            return if (p.gpu_dedicated == std.math.maxInt(u64)) std.math.nan(f64) else @floatFromInt(p.gpu_dedicated);
        }
    }.f },
    .{ .name = "gpu_shared_bytes", .get = struct {
        fn f(p: *const history.ProcPoint) f64 {
            return if (p.gpu_shared == std.math.maxInt(u64)) std.math.nan(f64) else @floatFromInt(p.gpu_shared);
        }
    }.f },
    .{ .name = "gpu_pct", .get = struct {
        fn f(p: *const history.ProcPoint) f64 {
            return p.gpu_pct;
        }
    }.f },
};

fn selfGet(comptime g: ProcGetter) Getter {
    return struct {
        fn f(p: *const history.Point) f64 {
            return g(&p.self);
        }
    }.f;
}

const system_metrics = [_]struct { name: []const u8, get: Getter }{
    .{ .name = "commit_bytes", .get = struct {
        fn f(p: *const history.Point) f64 {
            return @floatFromInt(p.commit_total);
        }
    }.f },
    .{ .name = "commit_limit_bytes", .get = struct {
        fn f(p: *const history.Point) f64 {
            return @floatFromInt(p.commit_limit);
        }
    }.f },
    .{ .name = "pagefile_bytes", .get = struct {
        fn f(p: *const history.Point) f64 {
            return @floatFromInt(p.pagefile_total);
        }
    }.f },
    .{ .name = "pagefile_in_use_bytes", .get = struct {
        fn f(p: *const history.Point) f64 {
            return @floatFromInt(p.pagefile_in_use);
        }
    }.f },
    .{ .name = "phys_available_bytes", .get = struct {
        fn f(p: *const history.Point) f64 {
            return @floatFromInt(p.phys_available);
        }
    }.f },
};

const frame_metrics = [_]struct { name: []const u8, get: Getter }{
    .{ .name = "ui_thread_pct", .get = struct {
        fn f(p: *const history.Point) f64 {
            return p.ui_thread_pct;
        }
    }.f },
    .{ .name = "worst_window_p95_ms", .get = struct {
        fn f(p: *const history.Point) f64 {
            return p.frame_p95_ms;
        }
    }.f },
    .{ .name = "worst_window_max_ms", .get = struct {
        fn f(p: *const history.Point) f64 {
            return p.frame_max_ms;
        }
    }.f },
    .{ .name = "worst_window_draws_per_s", .get = struct {
        fn f(p: *const history.Point) f64 {
            return p.draws_per_s;
        }
    }.f },
};

const explorer_commit: Getter = struct {
    fn f(p: *const history.Point) f64 {
        return @floatFromInt(p.explorer_commit);
    }
}.f;
const sample_ms: Getter = struct {
    fn f(p: *const history.Point) f64 {
        return p.sample_ms;
    }
}.f;

/// Values of one metric across the history. Rates at the first sample are
/// not known yet (no interval before it), so that sample is skipped for
/// rates by the caller passing `skip_first`.
fn column(h: *const history.History, buf: []f64, get: Getter) []f64 {
    for (0..h.count()) |i| buf[i] = get(h.at(i));
    return buf[0..h.count()];
}

fn procColumn(h: *const history.History, buf: []f64, pid: u32, get: ProcGetter) []f64 {
    for (0..h.count()) |i| {
        buf[i] = if (h.procAt(i, pid)) |p| get(p) else std.math.nan(f64);
    }
    return buf[0..h.count()];
}

fn isRate(name: []const u8) bool {
    return std.mem.endsWith(u8, name, "_per_s") or std.mem.eql(u8, name, "cpu_pct") or std.mem.eql(u8, name, "gpu_pct");
}

/// Skip the first sample of a rate column: nothing came before it.
fn rateView(name: []const u8, col: []f64) []const f64 {
    if (isRate(name) and col.len > 1) return col[1..];
    return col;
}

fn numArray(j: *Json, values: []const f64) !void {
    try j.beginArray();
    for (values) |v| try j.num(v);
    try j.endArray();
}

/// A recording of the history: summary first (what an agent should read),
/// series after.
pub fn writeReport(w: *std.Io.Writer, gpa: std.mem.Allocator, h: *const history.History, info: Info) !void {
    const n = h.count();
    const col = try gpa.alloc(f64, @max(n, 1));
    defer gpa.free(col);
    const scratch = try gpa.alloc(f64, @max(n, 1));
    defer gpa.free(scratch);

    var j: Json = .{ .w = w };
    try j.beginObject();
    try j.key("schema");
    try j.string(report_schema);
    try j.key("tool");
    try j.beginObject();
    try j.key("name");
    try j.string("exepert-vitals");
    try j.key("version");
    try j.string(info.version);
    try j.endObject();
    try j.key("mode");
    try j.string(info.mode);
    try j.key("target");
    try j.beginObject();
    try j.key("query");
    try j.string(info.target);
    var found_any = false;
    for (0..n) |i| found_any = found_any or h.at(i).target_found;
    try j.key("found");
    try j.boolean(found_any);
    try j.endObject();
    try j.key("samples");
    try j.int(n);
    try j.key("interval_ms");
    try j.int(info.interval_ms);
    if (n > 0) {
        try j.key("started_unix_ms");
        try j.int(h.at(0).unix_ms);
        try j.key("ended_unix_ms");
        try j.int(h.at(n - 1).unix_ms);
        try j.key("duration_ms");
        try j.int(h.at(n - 1).t_ms - h.at(0).t_ms);
    }
    try j.key("units");
    try j.beginObject();
    try j.key("cpu_pct");
    try j.string("percent of all logical processors (Task Manager)");
    try j.key("gpu_pct");
    try j.string("percent of the busiest GPU engine type");
    try j.key("wakeups_per_s");
    try j.string("context switches of all threads per second");
    try j.key("commit_bytes");
    try j.string("private bytes (PrivateUsage)");
    try j.key("private_ws_bytes");
    try j.string("private working set (Task Manager's Memory column)");
    try j.endObject();

    // ------------------------------------------------------------ summary
    try j.key("summary");
    try j.beginObject();
    try j.key("tree");
    try j.beginObject();
    for (tree_metrics) |m| {
        try j.key(m.name);
        try summaryObject(&j, stats.summarize(scratch, rateView(m.name, column(h, col, m.get))));
    }
    try j.endObject();

    try j.key("processes");
    try j.beginArrayLines();
    var it = h.meta.iterator();
    while (it.next()) |e| {
        const pid = e.key_ptr.*;
        const meta = e.value_ptr;
        try j.beginObject();
        try j.key("pid");
        try j.int(pid);
        try j.key("parent");
        try j.int(meta.parent);
        try j.key("name");
        try j.string(meta.name.get());
        try j.key("kind");
        try j.string(meta.kind.label());
        try j.key("depth");
        try j.int(meta.depth);
        var present: usize = 0;
        for (0..n) |i| {
            if (h.procAt(i, pid) != null) present += 1;
        }
        try j.key("samples");
        try j.int(present);
        for (proc_metrics) |m| {
            try j.key(m.name);
            try summaryObject(&j, stats.summarize(scratch, rateView(m.name, procColumn(h, col, pid, m.get))));
        }
        try j.endObject();
    }
    try j.endArray();

    try j.key("system");
    try j.beginObject();
    for (system_metrics) |m| {
        try j.key(m.name);
        try summaryObject(&j, stats.summarize(scratch, column(h, col, m.get)));
    }
    try j.endObject();

    try j.key("explorer");
    try j.beginObject();
    const last = h.last();
    try j.key("pid");
    try j.int(if (last) |l| l.explorer_pid else 0);
    try j.key("commit_bytes");
    try summaryObject(&j, stats.summarize(scratch, column(h, col, explorer_commit)));
    const rate: ?f64 = if (last) |l| (if (std.math.isNan(l.explorer_rate)) null else @as(f64, l.explorer_rate)) else null;
    try j.key("leak_mb_per_min");
    try j.optNum(rate);
    try j.key("threshold_mb_per_min");
    try j.num(model.leak_threshold_mb_per_min);
    try j.key("flagged");
    try j.boolean(if (rate) |r| r > model.leak_threshold_mb_per_min else false);
    try j.endObject();

    try j.key("monitor");
    try j.beginObject();
    try j.key("pid");
    try j.int(if (last) |l| l.self.pid else 0);
    inline for (proc_metrics) |m| {
        try j.key(m.name);
        try summaryObject(&j, stats.summarize(scratch, rateView(m.name, column(h, col, selfGet(m.get)))));
    }
    try j.key("sample_ms");
    try summaryObject(&j, stats.summarize(scratch, column(h, col, sample_ms)));
    try j.endObject();

    try j.key("frames");
    if (info.frame_trace) |path| {
        try j.beginObject();
        try j.key("source");
        try j.string(path);
        for (frame_metrics) |m| {
            try j.key(m.name);
            try summaryObject(&j, stats.summarize(scratch, column(h, col, m.get)));
        }
        try j.endObject();
    } else try j.nul();

    try j.key("budgets");
    try j.beginObject();
    try j.key("exe_bytes");
    try j.int(info.exe_bytes);
    try j.key("exe_budget_bytes");
    try j.int(Budgets.exe_bytes);
    try j.key("idle_private_budget_bytes");
    try j.int(Budgets.idle_private_bytes);
    try j.key("interval_budget_ms");
    try j.int(Budgets.interval_ms);
    try j.endObject();
    try j.endObject(); // summary

    // ------------------------------------------------------------ series
    try j.key("series");
    try j.beginObject();
    try j.key("t_ms");
    try j.beginArray();
    for (0..n) |i| try j.int(h.at(i).t_ms - h.at(0).t_ms);
    try j.endArray();
    try j.key("tree");
    try j.beginObject();
    for (tree_metrics) |m| {
        try j.key(m.name);
        try numArray(&j, column(h, col, m.get));
    }
    try j.endObject();
    try j.key("processes");
    try j.beginArrayLines();
    it = h.meta.iterator();
    while (it.next()) |e| {
        const pid = e.key_ptr.*;
        try j.beginObject();
        try j.key("pid");
        try j.int(pid);
        try j.key("name");
        try j.string(e.value_ptr.name.get());
        for (proc_metrics) |m| {
            try j.key(m.name);
            try numArray(&j, procColumn(h, col, pid, m.get));
        }
        try j.endObject();
    }
    try j.endArray();
    try j.key("system");
    try j.beginObject();
    for (system_metrics) |m| {
        try j.key(m.name);
        try numArray(&j, column(h, col, m.get));
    }
    try j.endObject();
    try j.key("explorer_commit_bytes");
    try numArray(&j, column(h, col, explorer_commit));
    try j.key("monitor");
    try j.beginObject();
    inline for (proc_metrics) |m| {
        try j.key(m.name);
        try numArray(&j, column(h, col, selfGet(m.get)));
    }
    try j.endObject();
    if (info.frame_trace != null) {
        try j.key("frames");
        try j.beginObject();
        for (frame_metrics) |m| {
            try j.key(m.name);
            try numArray(&j, column(h, col, m.get));
        }
        try j.endObject();
    }
    try j.endObject(); // series

    try writeDrivesTop(&j, info);
    try j.key("notes");
    try j.beginArrayLines();
    try j.string("Rates (cpu_pct, *_per_s, gpu_pct) start at the second sample: the first has no interval before it.");
    try j.string("A process that joined or left the tree has null where it was absent.");
    if (!info.gpu) try j.string("GPU counters were off (--no-gpu).");
    try j.endArray();
    try j.endObject();
    try w.writeByte('\n');
}

fn writeDrivesTop(j: *Json, info: Info) !void {
    try j.key("drives");
    try j.beginArrayLines();
    for (info.drives) |d| {
        try j.beginObject();
        var name: [2]u8 = .{ d.letter, ':' };
        try j.key("drive");
        try j.string(&name);
        try j.key("free_bytes");
        try j.int(d.free);
        try j.key("total_bytes");
        try j.int(d.total);
        try j.endObject();
    }
    try j.endArray();
    try j.key("top_private");
    try j.beginArrayLines();
    for (info.top) |t| {
        try j.beginObject();
        try j.key("pid");
        try j.int(t.pid);
        try j.key("name");
        try j.string(t.name.get());
        try j.key("commit_bytes");
        try j.int(t.commit);
        try j.endObject();
    }
    try j.endArray();
}

fn rowObject(j: *Json, r: *const model.Row, with_tree: bool) !void {
    try j.beginObject();
    try j.key("pid");
    try j.int(r.pid);
    if (with_tree) {
        try j.key("parent");
        try j.int(r.parent);
        try j.key("depth");
        try j.int(r.depth);
        try j.key("kind");
        try j.string(r.kind.label());
    }
    try j.key("name");
    try j.string(r.name.get());
    try j.key("cpu_pct");
    try j.num(r.cpu_pct);
    try j.key("private_ws_bytes");
    try j.int(r.private_ws);
    try j.key("ws_bytes");
    try j.int(r.ws);
    try j.key("commit_bytes");
    try j.int(r.commit);
    try j.key("threads");
    try j.int(r.threads);
    try j.key("handles");
    try j.int(r.handles);
    try j.key("page_faults");
    try j.int(r.page_faults);
    try j.key("page_faults_per_s");
    try j.num(r.faults_per_s);
    try j.key("io_read_bytes_per_s");
    try j.num(r.io_read_bps);
    try j.key("io_write_bytes_per_s");
    try j.num(r.io_write_bps);
    try j.key("io_read_bytes");
    try j.int(r.io_read_total);
    try j.key("io_write_bytes");
    try j.int(r.io_write_total);
    try j.key("wakeups_per_s");
    try j.num(r.wakeups_per_s);
    try j.key("gpu_dedicated_bytes");
    try j.optInt(r.gpu_dedicated);
    try j.key("gpu_shared_bytes");
    try j.optInt(r.gpu_shared);
    try j.key("gpu_pct");
    try j.optNum(r.gpu_pct);
    try j.key("memory_source");
    try j.string(if (r.opened) "K32GetProcessMemoryInfo" else "SystemProcessInformation");
    try j.endObject();
}

/// One sample (taken after a first one, so rates are over that interval).
pub fn writeSnapshot(w: *std.Io.Writer, snap: *const model.Snapshot, info: Info) !void {
    var j: Json = .{ .w = w };
    try j.beginObject();
    try j.key("schema");
    try j.string(snapshot_schema);
    try j.key("tool");
    try j.beginObject();
    try j.key("name");
    try j.string("exepert-vitals");
    try j.key("version");
    try j.string(info.version);
    try j.endObject();
    try j.key("target");
    try j.beginObject();
    try j.key("query");
    try j.string(info.target);
    try j.key("found");
    try j.boolean(snap.target_found);
    try j.endObject();
    try j.key("unix_ms");
    try j.int(snap.unix_ms);
    try j.key("interval_ms");
    try j.int(@as(u64, @intFromFloat(@round(snap.dt_s * 1000))));
    const t = &snap.totals;
    try j.key("tree");
    try j.beginObject();
    try j.key("procs");
    try j.int(t.procs);
    try j.key("cpu_pct");
    try j.num(t.cpu_pct);
    try j.key("private_ws_bytes");
    try j.int(t.private_ws);
    try j.key("ws_bytes");
    try j.int(t.ws);
    try j.key("commit_bytes");
    try j.int(t.commit);
    try j.key("threads");
    try j.int(t.threads);
    try j.key("handles");
    try j.int(t.handles);
    try j.key("page_faults_per_s");
    try j.num(t.faults_per_s);
    try j.key("io_read_bytes_per_s");
    try j.num(t.io_read_bps);
    try j.key("io_write_bytes_per_s");
    try j.num(t.io_write_bps);
    try j.key("wakeups_per_s");
    try j.num(t.wakeups_per_s);
    try j.key("gpu_dedicated_bytes");
    try j.optInt(if (t.gpu_available) t.gpu_dedicated else null);
    try j.key("gpu_shared_bytes");
    try j.optInt(if (t.gpu_available) t.gpu_shared else null);
    try j.key("gpu_pct");
    try j.optNum(if (t.gpu_available) t.gpu_pct else null);
    try j.endObject();
    try j.key("processes");
    try j.beginArrayLines();
    for (snap.rows.items) |*r| try rowObject(&j, r, true);
    try j.endArray();
    const s = &snap.system;
    try j.key("system");
    try j.beginObject();
    try j.key("logical_cpus");
    try j.int(s.cpus);
    try j.key("commit_bytes");
    try j.int(s.commit_total);
    try j.key("commit_limit_bytes");
    try j.int(s.commit_limit);
    try j.key("commit_peak_bytes");
    try j.int(s.commit_peak);
    try j.key("phys_total_bytes");
    try j.int(s.phys_total);
    try j.key("phys_available_bytes");
    try j.int(s.phys_available);
    try j.key("pagefile_bytes");
    try j.int(s.pagefile_total);
    try j.key("pagefile_in_use_bytes");
    try j.int(s.pagefile_in_use);
    try j.key("processes");
    try j.int(s.process_count);
    try j.key("threads");
    try j.int(s.thread_count);
    try j.key("handles");
    try j.int(s.handle_count);
    try j.endObject();
    const e = &snap.explorer;
    try j.key("explorer");
    try j.beginObject();
    try j.key("pid");
    try j.int(e.pid);
    try j.key("commit_bytes");
    try j.int(e.commit);
    try j.key("leak_mb_per_min");
    try j.optNum(e.mb_per_min);
    try j.key("threshold_mb_per_min");
    try j.num(model.leak_threshold_mb_per_min);
    try j.key("flagged");
    try j.boolean(e.flagged);
    try j.endObject();
    try j.key("monitor");
    try rowObject(&j, &snap.self_row, false);
    try j.key("frames");
    if (snap.frames) |*f| {
        try j.beginObject();
        try j.key("ui_thread_pct");
        try j.optNum(f.ui_thread_pct);
        try j.key("windows");
        try j.beginArrayLines();
        for (f.slice()) |*win| {
            try j.beginObject();
            try j.key("label");
            try j.string(win.label());
            try j.key("draws_per_s");
            try j.num(win.draws_per_s);
            try j.key("mean_ms");
            try j.num(win.mean_ms);
            try j.key("p95_ms");
            try j.num(win.p95_ms);
            try j.key("max_ms");
            try j.num(win.max_ms);
            try j.key("gap_ms");
            try j.optNum(win.gap_ms);
            try j.endObject();
        }
        try j.endArray();
        try j.endObject();
    } else try j.nul();
    try writeDrivesTop(&j, info);
    try j.endObject();
    try w.writeByte('\n');
}

test "numbers: integers stay integers, fractions keep three decimals, NaN is null" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    const w = &aw.writer;
    for ([_]f64{ 12, 12.5, 0.1234, -3.0001, std.math.nan(f64), std.math.inf(f64), 1.5e9 }) |v| {
        try writeNum(w, v);
        try w.writeByte(' ');
    }
    try std.testing.expectEqualStrings("12 12.5 0.123 -3 null null 1500000000 ", aw.written());
}

test "a recording exports valid JSON with p50/p95/max and per-process series" {
    const gpa = std.testing.allocator;
    var h = try history.History.init(gpa, 8);
    defer h.deinit();
    var snap: model.Snapshot = .{};
    defer snap.deinit(gpa);
    snap.target_found = true;
    for (0..5) |i| {
        snap.rows.clearRetainingCapacity();
        snap.totals = .{};
        var app: model.Row = .{ .pid = 10, .commit = 100 + i, .cpu_pct = @floatFromInt(i), .gpu_pct = 2.5, .gpu_dedicated = 4096, .gpu_shared = 0 };
        app.name.set("app \"quoted\".exe");
        try snap.rows.append(gpa, app);
        snap.totals.add(&app);
        if (i >= 2) {
            var child: model.Row = .{ .pid = 11, .parent = 10, .depth = 1, .kind = .webview2_renderer, .commit = 50 };
            child.name.set("msedgewebview2.exe");
            try snap.rows.append(gpa, child);
            snap.totals.add(&child);
        }
        snap.t_ms = i * 1000;
        snap.unix_ms = 1_800_000_000_000 + @as(i64, @intCast(i)) * 1000;
        snap.self_row = .{ .pid = 99, .commit = 9_000_000 };
        try h.push(&snap);
    }
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeReport(&aw.writer, gpa, &h, .{ .version = "0.1.0", .mode = "record", .target = "app", .interval_ms = 1000, .exe_bytes = 1234 });
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, aw.written(), .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings(report_schema, root.get("schema").?.string);
    try std.testing.expectEqual(@as(i64, 5), root.get("samples").?.integer);
    const tree_cpu = root.get("summary").?.object.get("tree").?.object.get("cpu_pct").?.object;
    // Rates skip the first sample: 1,2,3,4.
    try std.testing.expectEqual(@as(i64, 4), tree_cpu.get("max").?.integer);
    try std.testing.expectEqual(@as(i64, 4), tree_cpu.get("n").?.integer);
    const procs = root.get("summary").?.object.get("processes").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), procs.len);
    try std.testing.expectEqualStrings("app \"quoted\".exe", procs[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("WebView2 renderer", procs[1].object.get("kind").?.string);
    try std.testing.expectEqual(@as(i64, 3), procs[1].object.get("samples").?.integer);
    const series = root.get("series").?.object.get("processes").?.array.items;
    const child_commit = series[1].object.get("commit_bytes").?.array.items;
    try std.testing.expect(child_commit[0] == .null);
    try std.testing.expectEqual(@as(i64, 50), child_commit[4].integer);
    try std.testing.expect(root.get("summary").?.object.get("frames").? == .null);
}

test "a snapshot exports valid JSON" {
    const gpa = std.testing.allocator;
    var snap: model.Snapshot = .{};
    defer snap.deinit(gpa);
    var r: model.Row = .{ .pid = 1, .commit = 5, .gpu_pct = null };
    r.name.set("x\\y\n.exe");
    try snap.rows.append(gpa, r);
    snap.frames = @import("frametrace.zig").parseLine("frame-trace 2.0s ui-thread 12% | IDE 60/s mean 3.00 p95 6.00 max 9.00 ms gap 20.0");
    const drives = [_]model.Drive{.{ .letter = 'C', .free = 1, .total = 2 }};
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeSnapshot(&aw.writer, &snap, .{ .version = "0.1.0", .mode = "once", .target = "x", .interval_ms = 1000, .drives = &drives });
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, aw.written(), .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("x\\y\n.exe", root.get("processes").?.array.items[0].object.get("name").?.string);
    try std.testing.expect(root.get("processes").?.array.items[0].object.get("gpu_pct").? == .null);
    try std.testing.expectEqualStrings("C:", root.get("drives").?.array.items[0].object.get("drive").?.string);
    try std.testing.expectEqual(@as(i64, 12), root.get("frames").?.object.get("ui_thread_pct").?.integer);
}
