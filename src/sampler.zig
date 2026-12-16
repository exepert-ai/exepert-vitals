//! Takes one sample of the watched process tree, the system and the monitor
//! itself. Windows only.
//!
//! Sources:
//! - `NtQuerySystemInformation(SystemProcessInformation)`: every process
//!   and thread in one call (parent ids, CPU times, handles, page faults,
//!   I/O bytes and each thread's context switches).
//! - `K32GetProcessMemoryInfo` with `PROCESS_MEMORY_COUNTERS_EX2` for the
//!   tree's memory (private working set, working set, commit).
//! - PDH `\GPU Process Memory(pid_N*)\...` and
//!   `\GPU Engine(pid_N*)\Utilization Percentage` for GPU use per process.
//! - `K32GetPerformanceInfo`, `SystemPageFileInformation` and
//!   `GetDiskFreeSpaceExW` for the system.

const std = @import("std");
const win = @import("win.zig");
const stats = @import("stats.zig");
const tree = @import("tree.zig");
const gpu_parse = @import("gpu_parse.zig");
const frametrace = @import("frametrace.zig");
const model = @import("model.zig");

const Allocator = std.mem.Allocator;

pub const Target = union(enum) {
    none,
    pid: u32,
    name: model.ProcName,

    pub fn fromString(s: []const u8) Target {
        const t = std.mem.trim(u8, s, " \t\"");
        if (t.len == 0) return .none;
        if (std.fmt.parseInt(u32, t, 10)) |pid| return .{ .pid = pid } else |_| {}
        var n: model.ProcName = .{};
        n.set(t);
        return .{ .name = n };
    }

    pub fn describe(self: *const Target, buf: []u8) []const u8 {
        return switch (self.*) {
            .none => "nothing",
            .pid => |p| std.fmt.bufPrint(buf, "pid {d}", .{p}) catch "pid",
            .name => |*n| n.get(),
        };
    }
};

pub const Options = struct {
    gpu: bool = true,
    frame_trace_path: ?[]const u8 = null,
};

/// One process from the kernel's list.
const Info = struct {
    pid: u32,
    parent: u32,
    create_time: i64,
    name: model.ProcName,
    threads: u32,
    handles: u32,
    ws: u64,
    private_ws: u64,
    commit: u64,
    faults: u32,
    cpu: u64,
    io_r: u64,
    io_w: u64,
    io_o: u64,
    spi_off: usize,
};

const Prev = struct {
    create_time: i64,
    cpu: u64,
    faults: u64,
    io_r: u64,
    io_w: u64,
    io_o: u64,
    threads: []stats.ThreadCount,
    seen: bool,
};

const KindKey = struct { pid: u32, create_time: i64 };
const CmdType = struct {
    buf: [24]u8 = undefined,
    len: u8 = 0,
    has: bool = false,
    seen: bool = true,
};

pub const Sampler = struct {
    gpa: Allocator,
    cpus: u32,
    self_pid: u32,
    started_ns: u64,
    last_ns: u64 = 0,
    spi: []align(8) u8 = &.{},
    spi_hint: usize = 512 * 1024,
    infos: std.ArrayList(Info) = .empty,
    nodes: std.ArrayList(tree.Node) = .empty,
    members: std.ArrayList(tree.Member) = .empty,
    roots: std.ArrayList(u32) = .empty,
    prev: std.AutoHashMapUnmanaged(u32, Prev) = .empty,
    cmd_types: std.AutoHashMapUnmanaged(KindKey, CmdType) = .empty,
    thread_scratch: std.ArrayList(stats.ThreadCount) = .empty,
    target: Target = .none,
    gpu: ?Gpu = null,
    gpu_enabled: bool,
    gpu_unavailable: bool = false,
    explorer: ExplorerWatch = .{},
    drives_at_ns: u64 = 0,
    drives: [26]model.Drive = undefined,
    drive_count: u8 = 0,
    tail: ?Tail = null,
    tail_path: ?[]u8 = null,
    last_frames: ?frametrace.Report = null,

    pub fn init(gpa: Allocator, opts: Options) !Sampler {
        _ = win.SetErrorMode(win.SEM_FAILCRITICALERRORS);
        var s: Sampler = .{
            .gpa = gpa,
            .cpus = win.logicalCpus(),
            .self_pid = win.GetCurrentProcessId(),
            .started_ns = win.nowNs(),
            .gpu_enabled = opts.gpu,
        };
        try s.setFrameTracePath(opts.frame_trace_path);
        return s;
    }

    pub fn deinit(self: *Sampler) void {
        const gpa = self.gpa;
        if (self.spi.len > 0) gpa.free(self.spi);
        self.infos.deinit(gpa);
        self.nodes.deinit(gpa);
        self.members.deinit(gpa);
        self.roots.deinit(gpa);
        var it = self.prev.valueIterator();
        while (it.next()) |p| gpa.free(p.threads);
        self.prev.deinit(gpa);
        self.cmd_types.deinit(gpa);
        self.thread_scratch.deinit(gpa);
        if (self.gpu) |*g| g.deinit(gpa);
        if (self.tail) |*t| t.close();
        if (self.tail_path) |p| gpa.free(p);
    }

    pub fn setTarget(self: *Sampler, t: Target) void {
        self.target = t;
    }

    /// Follow an `EXEPERT_FRAME_TRACE` log (stderr of the GPUI build
    /// redirected to a file). Null stops following.
    pub fn setFrameTracePath(self: *Sampler, path: ?[]const u8) !void {
        if (self.tail) |*t| t.close();
        self.tail = null;
        self.last_frames = null;
        if (self.tail_path) |p| self.gpa.free(p);
        self.tail_path = null;
        if (path) |p| {
            if (p.len > 0) self.tail_path = try self.gpa.dupe(u8, p);
        }
    }

    pub fn setGpu(self: *Sampler, on: bool) void {
        self.gpu_enabled = on;
        if (!on) {
            if (self.gpu) |*g| g.deinit(self.gpa);
            self.gpu = null;
        }
    }

    /// Take one sample into `snap` (its row list is reused).
    pub fn sample(self: *Sampler, snap: *model.Snapshot) !void {
        const gpa = self.gpa;
        const t0 = win.nowNs();
        const dt_s: f64 = if (self.last_ns == 0) 0 else @as(f64, @floatFromInt(t0 - self.last_ns)) / 1e9;
        self.last_ns = t0;

        snap.t_ms = (t0 - self.started_ns) / std.time.ns_per_ms;
        snap.unix_ms = win.unixMs();
        snap.dt_s = dt_s;
        snap.rows.clearRetainingCapacity();
        snap.totals = .{};

        try self.readProcesses();

        // Every previous entry is unseen until this sample touches it.
        var pit = self.prev.valueIterator();
        while (pit.next()) |p| p.seen = false;
        var cit = self.cmd_types.valueIterator();
        while (cit.next()) |c| c.seen = false;

        // The tree.
        self.roots.clearRetainingCapacity();
        switch (self.target) {
            .none => {},
            .pid => |pid| for (self.nodes.items, 0..) |n, i| {
                if (n.pid == pid) {
                    try self.roots.append(gpa, @intCast(i));
                    break;
                }
            },
            .name => |*name| {
                var buf: [16]u32 = undefined;
                const found = tree.rootsByName(self.nodes.items, name.get(), &buf);
                try self.roots.appendSlice(gpa, found);
            },
        }
        snap.target_found = self.roots.items.len > 0;
        try tree.collect(gpa, self.nodes.items, self.roots.items, &self.members);

        // GPU counters follow the tree and the monitor. Without a target
        // PDH is not loaded at all (it costs about 4.5 MB once loaded).
        if (self.gpu_enabled and self.members.items.len > 0) {
            // No GPU counters on this machine (a VM, a server): ask once.
            if (self.gpu == null and !self.gpu_unavailable) {
                self.gpu = Gpu.init();
                self.gpu_unavailable = self.gpu == null;
            }
            if (self.gpu) |*g| {
                try g.sync(gpa, self.infos.items, self.members.items, self.self_pid);
                g.collect(gpa);
            }
        }

        var root_name: []const u8 = "";
        if (self.members.items.len > 0) root_name = self.infos.items[self.members.items[0].index].name.get();

        for (self.members.items) |m| {
            const info = &self.infos.items[m.index];
            var row: model.Row = .{};
            try self.fillRow(info, &row, dt_s);
            row.depth = m.depth;
            row.kind = self.kindOf(info, m.depth, root_name);
            try snap.rows.append(gpa, row);
            snap.totals.add(&row);
        }

        // The monitor's own row.
        snap.self_row = .{};
        for (self.infos.items) |*info| {
            if (info.pid == self.self_pid) {
                try self.fillRow(info, &snap.self_row, dt_s);
                break;
            }
        }

        self.readSystem(&snap.system);
        self.readTop(snap);
        self.watchExplorer(snap);
        if (t0 -% self.drives_at_ns >= 10 * std.time.ns_per_s or self.drives_at_ns == 0) {
            self.readDrives();
            self.drives_at_ns = t0;
        }
        @memcpy(snap.drives[0..self.drive_count], self.drives[0..self.drive_count]);
        snap.drive_count = self.drive_count;
        self.pollFrames();
        snap.frames = self.last_frames;

        self.sweep();
        self.releaseSpi();
        snap.sample_ms = @as(f64, @floatFromInt(win.nowNs() - t0)) / 1e6;
    }

    fn releaseSpi(self: *Sampler) void {
        if (self.spi.len > 0) self.gpa.free(self.spi);
        self.spi = &.{};
    }

    fn readProcesses(self: *Sampler) !void {
        const gpa = self.gpa;
        // The kernel's list is only needed during the sample (`releaseSpi`
        // frees it): about 1.5 MB on a busy machine.
        if (self.spi.len == 0) self.spi = try gpa.alignedAlloc(u8, .@"8", self.spi_hint + 128 * 1024);
        while (true) {
            var needed: u32 = 0;
            const st = win.NtQuerySystemInformation(win.SystemProcessInformation, self.spi.ptr, @intCast(self.spi.len), &needed);
            if (st == win.STATUS_INFO_LENGTH_MISMATCH or st == win.STATUS_BUFFER_TOO_SMALL) {
                const want = @max(needed + 128 * 1024, self.spi.len + self.spi.len / 2);
                gpa.free(self.spi);
                self.spi = &.{};
                self.spi = try gpa.alignedAlloc(u8, .@"8", want);
                continue;
            }
            if (st >= 0 and needed > 0) self.spi_hint = needed;
            if (st < 0) return error.NtQuerySystemInformation;
            break;
        }
        self.infos.clearRetainingCapacity();
        self.nodes.clearRetainingCapacity();
        var off: usize = 0;
        while (true) {
            const p: *const win.SYSTEM_PROCESS_INFORMATION = @ptrCast(@alignCast(self.spi.ptr + off));
            var info: Info = .{
                .pid = @truncate(p.unique_process_id),
                .parent = @truncate(p.inherited_from_unique_process_id),
                .create_time = p.create_time,
                .name = .{},
                .threads = p.number_of_threads,
                .handles = p.handle_count,
                .ws = p.working_set_size,
                .private_ws = @intCast(@max(p.working_set_private_size, 0)),
                .commit = p.pagefile_usage,
                .faults = p.page_fault_count,
                .cpu = @intCast(@max(p.kernel_time + p.user_time, 0)),
                .io_r = @intCast(@max(p.read_transfer_count, 0)),
                .io_w = @intCast(@max(p.write_transfer_count, 0)),
                .io_o = @intCast(@max(p.other_transfer_count, 0)),
                .spi_off = off,
            };
            if (info.pid == 0) {
                info.name.set("Idle");
            } else {
                var tmp: [model.name_cap]u8 = undefined;
                info.name.set(win.utf16ToUtf8(&tmp, p.image_name.slice()));
            }
            try self.infos.append(self.gpa, info);
            if (p.next_entry_offset == 0) break;
            off += p.next_entry_offset;
        }
        // Node names point into `infos`, which no longer grows this sample.
        try self.nodes.ensureTotalCapacity(self.gpa, self.infos.items.len);
        for (self.infos.items) |*info| {
            self.nodes.appendAssumeCapacity(.{
                .pid = info.pid,
                .parent = info.parent,
                .create_time = info.create_time,
                .name = info.name.get(),
            });
        }
    }

    fn threadsOf(self: *Sampler, info: *const Info) ![]stats.ThreadCount {
        self.thread_scratch.clearRetainingCapacity();
        const base = self.spi.ptr + info.spi_off + @sizeOf(win.SYSTEM_PROCESS_INFORMATION);
        const threads: [*]const win.SYSTEM_THREAD_INFORMATION = @ptrCast(@alignCast(base));
        try self.thread_scratch.ensureTotalCapacity(self.gpa, info.threads);
        for (threads[0..info.threads]) |t| {
            self.thread_scratch.appendAssumeCapacity(.{ .tid = @truncate(t.unique_thread), .switches = t.context_switches });
        }
        stats.sortThreads(self.thread_scratch.items);
        return self.thread_scratch.items;
    }

    fn fillRow(self: *Sampler, info: *const Info, row: *model.Row, dt_s: f64) !void {
        const gpa = self.gpa;
        row.pid = info.pid;
        row.parent = info.parent;
        row.name = info.name;
        row.threads = info.threads;
        row.handles = info.handles;
        row.page_faults = info.faults;
        row.io_read_total = info.io_r;
        row.io_write_total = info.io_w;
        // Memory from the process itself where we may open it.
        row.ws = info.ws;
        row.private_ws = info.private_ws;
        row.commit = info.commit;
        if (memInfo(info.pid)) |mi| {
            row.opened = true;
            row.ws = mi.counters.working_set_size;
            row.commit = mi.counters.private_usage;
            if (mi.ex2) row.private_ws = mi.counters.private_working_set_size;
        }

        const threads = try self.threadsOf(info);
        const gop = try self.prev.getOrPut(gpa, info.pid);
        if (gop.found_existing and gop.value_ptr.create_time == info.create_time and dt_s > 0) {
            const p = gop.value_ptr;
            row.cpu_pct = stats.cpuPercent(p.cpu, info.cpu, dt_s, self.cpus);
            row.faults_per_s = stats.rate(p.faults, info.faults, dt_s);
            row.io_read_bps = stats.rate(p.io_r, info.io_r, dt_s);
            row.io_write_bps = stats.rate(p.io_w, info.io_w, dt_s);
            row.io_other_bps = stats.rate(p.io_o, info.io_o, dt_s);
            row.wakeups_per_s = @as(f64, @floatFromInt(stats.wakeups(p.threads, threads))) / dt_s;
        }
        if (gop.found_existing) {
            if (gop.value_ptr.threads.len != threads.len) {
                gpa.free(gop.value_ptr.threads);
                gop.value_ptr.threads = &.{};
                gop.value_ptr.threads = try gpa.alloc(stats.ThreadCount, threads.len);
            }
        } else {
            gop.value_ptr.threads = &.{};
            gop.value_ptr.threads = gpa.alloc(stats.ThreadCount, threads.len) catch |e| {
                _ = self.prev.remove(info.pid);
                return e;
            };
        }
        @memcpy(gop.value_ptr.threads, threads);
        gop.value_ptr.create_time = info.create_time;
        gop.value_ptr.cpu = info.cpu;
        gop.value_ptr.faults = info.faults;
        gop.value_ptr.io_r = info.io_r;
        gop.value_ptr.io_w = info.io_w;
        gop.value_ptr.io_o = info.io_o;
        gop.value_ptr.seen = true;

        if (self.gpu) |*g| {
            if (g.forPid(info.pid)) |v| {
                row.gpu_dedicated = v.dedicated;
                row.gpu_shared = v.shared;
                row.gpu_pct = v.pct;
            }
        }
    }

    fn kindOf(self: *Sampler, info: *const Info, depth: u8, root_name: []const u8) tree.Kind {
        const key: KindKey = .{ .pid = info.pid, .create_time = info.create_time };
        const gop = self.cmd_types.getOrPut(self.gpa, key) catch return tree.classify(info.name.get(), "", depth, root_name);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{};
            readCmdType(self.gpa, info.pid, gop.value_ptr);
        }
        gop.value_ptr.seen = true;
        var cmd_buf: [40]u8 = undefined;
        const cmd: []const u8 = if (gop.value_ptr.has)
            std.fmt.bufPrint(&cmd_buf, "--type={s}", .{gop.value_ptr.buf[0..gop.value_ptr.len]}) catch ""
        else
            "";
        return tree.classify(info.name.get(), cmd, depth, root_name);
    }

    fn sweep(self: *Sampler) void {
        while (true) {
            var it = self.prev.iterator();
            const gone = while (it.next()) |e| {
                if (!e.value_ptr.seen) break e.key_ptr.*;
            } else break;
            if (self.prev.fetchRemove(gone)) |kv| self.gpa.free(kv.value.threads);
        }
        while (true) {
            var it = self.cmd_types.iterator();
            const gone = while (it.next()) |e| {
                if (!e.value_ptr.seen) break e.key_ptr.*;
            } else break;
            _ = self.cmd_types.remove(gone);
        }
    }

    fn readSystem(self: *Sampler, sys: *model.System) void {
        sys.* = .{ .cpus = self.cpus };
        var pi: win.PERFORMANCE_INFORMATION = std.mem.zeroes(win.PERFORMANCE_INFORMATION);
        pi.cb = @sizeOf(win.PERFORMANCE_INFORMATION);
        if (win.K32GetPerformanceInfo(&pi, pi.cb) != 0) {
            const ps: u64 = pi.page_size;
            sys.commit_total = pi.commit_total * ps;
            sys.commit_limit = pi.commit_limit * ps;
            sys.commit_peak = pi.commit_peak * ps;
            sys.phys_total = pi.physical_total * ps;
            sys.phys_available = pi.physical_available * ps;
            sys.process_count = pi.process_count;
            sys.thread_count = pi.thread_count;
            sys.handle_count = pi.handle_count;
        }
        var buf: [4096]u8 align(8) = undefined;
        var ret: u32 = 0;
        if (win.NtQuerySystemInformation(win.SystemPageFileInformation, &buf, buf.len, &ret) >= 0 and ret > 0) {
            var off: usize = 0;
            while (off + @sizeOf(win.SYSTEM_PAGEFILE_INFORMATION) <= buf.len) {
                const p: *const win.SYSTEM_PAGEFILE_INFORMATION = @ptrCast(@alignCast(&buf[off]));
                sys.pagefile_total += @as(u64, p.total_size) * 4096;
                sys.pagefile_in_use += @as(u64, p.total_in_use) * 4096;
                sys.pagefile_count += 1;
                if (p.next_entry_offset == 0) break;
                off += p.next_entry_offset;
            }
        }
    }

    fn readTop(self: *Sampler, snap: *model.Snapshot) void {
        snap.top_count = 0;
        for (self.infos.items) |*info| {
            if (info.pid == 0) continue;
            // Insert into the sorted top 10.
            var at: usize = snap.top_count;
            while (at > 0 and snap.top[at - 1].commit < info.commit) at -= 1;
            if (at >= snap.top.len) continue;
            const last = @min(@as(usize, snap.top_count), snap.top.len - 1);
            var j: usize = last;
            while (j > at) : (j -= 1) snap.top[j] = snap.top[j - 1];
            snap.top[at] = .{ .pid = info.pid, .name = info.name, .commit = info.commit };
            if (snap.top_count < snap.top.len) snap.top_count += 1;
        }
    }

    fn watchExplorer(self: *Sampler, snap: *model.Snapshot) void {
        var pid: u32 = 0;
        if (win.GetShellWindow()) |hwnd| _ = win.GetWindowThreadProcessId(hwnd, &pid);
        var found: ?*const Info = null;
        for (self.infos.items) |*info| {
            if (pid != 0 and info.pid == pid) {
                found = info;
                break;
            }
            // No shell window (a session without Explorer's desktop): the
            // biggest explorer.exe.
            if (pid == 0 and tree.nameMatches(info.name.get(), "explorer")) {
                if (found == null or info.commit > found.?.commit) found = info;
            }
        }
        const info = found orelse {
            snap.explorer = .{};
            return;
        };
        const t_s = @as(f64, @floatFromInt(snap.t_ms)) / 1000.0;
        self.explorer.push(info.pid, info.create_time, t_s, @as(f64, @floatFromInt(info.commit)) / (1024.0 * 1024.0));
        snap.explorer = .{ .pid = info.pid, .commit = info.commit };
        if (self.explorer.slope()) |s| {
            snap.explorer.mb_per_min = s.mb_per_min;
            snap.explorer.window_s = s.window_s;
            snap.explorer.flagged = s.mb_per_min > model.leak_threshold_mb_per_min;
        }
    }

    fn readDrives(self: *Sampler) void {
        self.drive_count = 0;
        const mask = win.GetLogicalDrives();
        var letter: u8 = 'A';
        while (letter <= 'Z') : (letter += 1) {
            const bit: u32 = @as(u32, 1) << @intCast(letter - 'A');
            if (mask & bit == 0) continue;
            const root = [_:0]u16{ letter, ':', '\\' };
            if (win.GetDriveTypeW(&root) != win.DRIVE_FIXED) continue;
            var free: u64 = 0;
            var total: u64 = 0;
            if (win.GetDiskFreeSpaceExW(&root, null, &total, &free) == 0) continue;
            self.drives[self.drive_count] = .{ .letter = letter, .free = free, .total = total };
            self.drive_count += 1;
        }
    }

    fn pollFrames(self: *Sampler) void {
        const path = self.tail_path orelse return;
        if (self.tail == null) self.tail = Tail.open(path);
        if (self.tail) |*t| {
            if (!t.poll(&self.last_frames)) {
                t.close();
                self.tail = null;
            }
        }
    }
};

const MemInfo = struct { counters: win.PROCESS_MEMORY_COUNTERS_EX2, ex2: bool };

fn memInfo(pid: u32) ?MemInfo {
    const h = win.openLimited(pid) orelse return null;
    defer _ = win.CloseHandle(h);
    var c = std.mem.zeroes(win.PROCESS_MEMORY_COUNTERS_EX2);
    c.cb = @sizeOf(win.PROCESS_MEMORY_COUNTERS_EX2);
    if (win.K32GetProcessMemoryInfo(h, &c, c.cb) != 0) return .{ .counters = c, .ex2 = true };
    // Before Windows 10 1809 only PROCESS_MEMORY_COUNTERS_EX exists.
    c.cb = @offsetOf(win.PROCESS_MEMORY_COUNTERS_EX2, "private_working_set_size");
    if (win.K32GetProcessMemoryInfo(h, &c, c.cb) != 0) return .{ .counters = c, .ex2 = false };
    return null;
}

/// The `--type=` of a process's command line, for labelling WebView2 and
/// CEF helpers. Leaves `out.has` false when it cannot be read.
fn readCmdType(gpa: Allocator, pid: u32, out: *CmdType) void {
    const h = win.openLimited(pid) orelse return;
    defer _ = win.CloseHandle(h);
    var stack: [8192]u8 align(8) = undefined;
    var buf: []align(8) u8 = &stack;
    var heap: ?[]align(8) u8 = null;
    defer if (heap) |hb| gpa.free(hb);
    var ret: u32 = 0;
    var st = win.NtQueryInformationProcess(h, win.ProcessCommandLineInformation, buf.ptr, @intCast(buf.len), &ret);
    if (st == win.STATUS_INFO_LENGTH_MISMATCH and ret > buf.len and ret < 1 << 20) {
        heap = gpa.alignedAlloc(u8, .@"8", ret) catch return;
        buf = heap.?;
        st = win.NtQueryInformationProcess(h, win.ProcessCommandLineInformation, buf.ptr, @intCast(buf.len), &ret);
    }
    if (st < 0) return;
    const us: *const win.UNICODE_STRING = @ptrCast(@alignCast(buf.ptr));
    const cmd16 = us.slice();
    // Find "--type=" in UTF-16 without converting the whole line.
    const key = [_]u16{ '-', '-', 't', 'y', 'p', 'e', '=' };
    const at = std.mem.indexOf(u16, cmd16, &key) orelse return;
    var i = at + key.len;
    while (i < cmd16.len and out.len < out.buf.len) : (i += 1) {
        const c = cmd16[i];
        if (c == ' ' or c == '"' or c == '\t' or c > 0x7f) break;
        out.buf[out.len] = @intCast(c);
        out.len += 1;
    }
    out.has = true;
}

/// Ten minutes of Explorer's private bytes, for its leak rate.
const ExplorerWatch = struct {
    const cap = 600;
    pid: u32 = 0,
    create_time: i64 = 0,
    t: [cap]f64 = undefined,
    v: [cap]f64 = undefined,
    n: usize = 0,
    head: usize = 0,

    fn push(self: *ExplorerWatch, pid: u32, create_time: i64, t_s: f64, mb: f64) void {
        if (pid != self.pid or create_time != self.create_time) {
            self.* = .{ .pid = pid, .create_time = create_time };
        }
        self.t[self.head] = t_s;
        self.v[self.head] = mb;
        self.head = (self.head + 1) % cap;
        if (self.n < cap) self.n += 1;
    }

    const Slope = struct { mb_per_min: f64, window_s: f64 };

    /// The slope once a minute of samples exists.
    fn slope(self: *const ExplorerWatch) ?Slope {
        if (self.n < 2) return null;
        const first = (self.head + cap - self.n) % cap;
        const last = (self.head + cap - 1) % cap;
        const window = self.t[last] - self.t[first];
        if (window < 60) return null;
        // The ring is in time order from `first`; rotate into scratch.
        var ts: [cap]f64 = undefined;
        var vs: [cap]f64 = undefined;
        for (0..self.n) |k| {
            const idx = (first + k) % cap;
            ts[k] = self.t[idx];
            vs[k] = self.v[idx];
        }
        const s = stats.slopePerMinute(ts[0..self.n], vs[0..self.n]) orelse return null;
        return .{ .mb_per_min = s, .window_s = window };
    }
};

/// GPU use per process through PDH: three wildcard counters,
/// `\GPU Engine(*)\Utilization Percentage` and
/// `\GPU Process Memory(*)\Dedicated Usage` / `Shared Usage`, whose
/// instances are named `pid_N_...`; only the watched pids are kept. (One
/// `pid_N*` counter set per process costs PDH an instance walk per counter
/// on every collect: 3 instead of 3 per process.)
const Gpu = struct {
    pub const Values = struct { dedicated: ?u64, shared: ?u64, pct: ?f64 };
    const Mem = struct { dedicated: u64 = 0, shared: u64 = 0, seen_d: bool = false, seen_s: bool = false };

    query: win.PDH_HQUERY,
    engine: win.PDH_HCOUNTER,
    dedicated: win.PDH_HCOUNTER,
    shared: win.PDH_HCOUNTER,
    wanted: std.AutoHashMapUnmanaged(u32, Mem) = .empty,
    buf: []align(8) u8 = &.{},
    acc: gpu_parse.EngineAccumulator = .{},
    engine_ok: bool = false,

    fn init() ?Gpu {
        var q: ?win.PDH_HQUERY = null;
        if (win.PdhOpenQueryW(null, 0, &q) != 0) return null;
        var e: ?win.PDH_HCOUNTER = null;
        var d: ?win.PDH_HCOUNTER = null;
        var sh: ?win.PDH_HCOUNTER = null;
        var p16: [96]u16 = undefined;
        const ok = win.PdhAddEnglishCounterW(q.?, win.utf8ToUtf16Z(&p16, "\\GPU Engine(*)\\Utilization Percentage").?, 0, &e) == 0 and
            win.PdhAddEnglishCounterW(q.?, win.utf8ToUtf16Z(&p16, "\\GPU Process Memory(*)\\Dedicated Usage").?, 0, &d) == 0 and
            win.PdhAddEnglishCounterW(q.?, win.utf8ToUtf16Z(&p16, "\\GPU Process Memory(*)\\Shared Usage").?, 0, &sh) == 0;
        if (!ok) {
            _ = win.PdhCloseQuery(q.?);
            return null;
        }
        return .{ .query = q.?, .engine = e.?, .dedicated = d.?, .shared = sh.? };
    }

    fn deinit(self: *Gpu, gpa: Allocator) void {
        _ = win.PdhCloseQuery(self.query);
        self.wanted.deinit(gpa);
        if (self.buf.len > 0) gpa.free(self.buf);
        self.buf = &.{};
        self.acc.deinit(gpa);
    }

    fn sync(self: *Gpu, gpa: Allocator, infos: []const Info, members: []const tree.Member, self_pid: u32) !void {
        self.wanted.clearRetainingCapacity();
        for (members) |m| try self.wanted.put(gpa, infos[m.index].pid, .{});
        try self.wanted.put(gpa, self_pid, .{});
    }

    fn collect(self: *Gpu, gpa: Allocator) void {
        self.acc.clear();
        self.engine_ok = false;
        if (win.PdhCollectQueryData(self.query) != 0) return;
        defer {
            // The formatted arrays are only needed during the sample.
            if (self.buf.len > 0) gpa.free(self.buf);
            self.buf = &.{};
        }
        if (self.readArray(gpa, self.dedicated, win.PDH_FMT_LARGE)) |items| {
            for (items) |it| self.addMem(it, true);
        }
        if (self.readArray(gpa, self.shared, win.PDH_FMT_LARGE)) |items| {
            for (items) |it| self.addMem(it, false);
        }
        if (self.readArray(gpa, self.engine, win.PDH_FMT_DOUBLE | win.PDH_FMT_NOCAP100)) |items| {
            self.engine_ok = true;
            for (items) |it| {
                if (it.value.status > win.PDH_CSTATUS_NEW_DATA) continue;
                const inst = instanceOf(it) orelse continue;
                if (!self.wanted.contains(inst.pid)) continue;
                self.acc.add(gpa, inst, it.value.value.double_value) catch continue;
            }
        }
    }

    fn instanceOf(it: win.PDH_FMT_COUNTERVALUE_ITEM_W) ?gpu_parse.Instance {
        // Names are ASCII; `adapter` and `engtype` point into this buffer,
        // which is only read inside `collect`.
        const S = struct {
            var name8: [160]u8 = undefined;
        };
        const n = win.utf16ToUtf8(&S.name8, std.mem.span(it.name));
        return gpu_parse.parseInstance(n);
    }

    fn addMem(self: *Gpu, it: win.PDH_FMT_COUNTERVALUE_ITEM_W, dedicated: bool) void {
        if (it.value.status > win.PDH_CSTATUS_NEW_DATA) return;
        const inst = instanceOf(it) orelse return;
        const m = self.wanted.getPtr(inst.pid) orelse return;
        const v: u64 = @intCast(@max(it.value.value.large_value, 0));
        if (dedicated) {
            m.dedicated += v;
            m.seen_d = true;
        } else {
            m.shared += v;
            m.seen_s = true;
        }
    }

    fn readArray(self: *Gpu, gpa: Allocator, counter: win.PDH_HCOUNTER, format: u32) ?[]const win.PDH_FMT_COUNTERVALUE_ITEM_W {
        var size: u32 = 0;
        var count: u32 = 0;
        var st = win.PdhGetFormattedCounterArrayW(counter, format, &size, &count, null);
        if (st != win.PDH_MORE_DATA) return if (st == 0) &.{} else null;
        if (size > self.buf.len) {
            if (self.buf.len > 0) gpa.free(self.buf);
            self.buf = &.{};
            self.buf = gpa.alignedAlloc(u8, .@"8", size + 4096) catch return null;
        }
        size = @intCast(self.buf.len);
        st = win.PdhGetFormattedCounterArrayW(counter, format, &size, &count, @ptrCast(self.buf.ptr));
        if (st != 0) return null;
        const items: [*]const win.PDH_FMT_COUNTERVALUE_ITEM_W = @ptrCast(self.buf.ptr);
        return items[0..count];
    }

    fn forPid(self: *const Gpu, pid: u32) ?Values {
        const m = self.wanted.get(pid) orelse return null;
        // A process with no GPU allocations has no instance: it uses none.
        return .{
            .dedicated = m.dedicated,
            .shared = m.shared,
            .pct = if (self.engine_ok) self.acc.busiest(pid) else null,
        };
    }
};

/// Follows a growing log file from where it ended when first opened, and
/// keeps the last `frame-trace` line seen.
const Tail = struct {
    handle: win.HANDLE,
    pos: u64,
    partial: [4096]u8 = undefined,
    partial_len: usize = 0,

    fn open(path: []const u8) ?Tail {
        var p16: [1024]u16 = undefined;
        const z = win.utf8ToUtf16Z(&p16, path) orelse return null;
        const h = win.CreateFileW(z, win.GENERIC_READ, win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE, null, win.OPEN_EXISTING, win.FILE_ATTRIBUTE_NORMAL, null);
        if (h == win.INVALID_HANDLE_VALUE or h == 0) return null;
        const handle: win.HANDLE = @ptrFromInt(h);
        var size: i64 = 0;
        _ = win.GetFileSizeEx(handle, &size);
        // Start a little before the end so the last report shows at once.
        const start: u64 = @intCast(@max(size - 8192, 0));
        return .{ .handle = handle, .pos = start };
    }

    fn close(self: *Tail) void {
        _ = win.CloseHandle(self.handle);
    }

    /// Read what was appended. False when the file is gone.
    fn poll(self: *Tail, last: *?frametrace.Report) bool {
        var size: i64 = 0;
        if (win.GetFileSizeEx(self.handle, &size) == 0) return false;
        const usize_size: u64 = @intCast(@max(size, 0));
        if (usize_size < self.pos) {
            // Truncated or rewritten: start over.
            self.pos = 0;
            self.partial_len = 0;
        }
        var budget: usize = 256 * 1024; // at most this much per sample
        while (self.pos < usize_size and budget > 0) {
            var chunk: [8192]u8 = undefined;
            if (win.SetFilePointerEx(self.handle, @intCast(self.pos), null, 0) == 0) return false;
            var got: u32 = 0;
            if (win.ReadFile(self.handle, &chunk, chunk.len, &got, null) == 0) return false;
            if (got == 0) break;
            self.pos += got;
            budget -|= got;
            self.feed(chunk[0..got], last);
        }
        return true;
    }

    fn feed(self: *Tail, data: []const u8, last: *?frametrace.Report) void {
        var rest = data;
        while (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
            const piece = rest[0..nl];
            if (self.partial_len > 0) {
                const room = self.partial.len - self.partial_len;
                const n = @min(room, piece.len);
                @memcpy(self.partial[self.partial_len..][0..n], piece[0..n]);
                if (frametrace.parseLine(self.partial[0 .. self.partial_len + n])) |r| last.* = r;
                self.partial_len = 0;
            } else if (frametrace.parseLine(piece)) |r| {
                last.* = r;
            }
            rest = rest[nl + 1 ..];
        }
        const room = self.partial.len - self.partial_len;
        const n = @min(room, rest.len);
        @memcpy(self.partial[self.partial_len..][0..n], rest[0..n]);
        self.partial_len += n;
    }
};

test "a target is a pid when it is a number, else an image name" {
    try std.testing.expectEqual(@as(u32, 1234), (Target.fromString(" 1234 ")).pid);
    const t = Target.fromString("exepert-desktop.exe");
    try std.testing.expectEqualStrings("exepert-desktop.exe", t.name.get());
    try std.testing.expect(Target.fromString("  ") == .none);
}

test "the sampler finds its own process and fills the system" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var s = try Sampler.init(std.testing.allocator, .{ .gpu = false });
    defer s.deinit();
    s.setTarget(.{ .pid = win.GetCurrentProcessId() });
    var snap: model.Snapshot = .{};
    defer snap.deinit(std.testing.allocator);
    try s.sample(&snap);
    win.Sleep(50);
    try s.sample(&snap);
    try std.testing.expect(snap.target_found);
    try std.testing.expectEqual(win.GetCurrentProcessId(), snap.rows.items[0].pid);
    try std.testing.expect(snap.self_row.commit > 0);
    try std.testing.expect(snap.self_row.threads >= 1);
    try std.testing.expect(snap.system.commit_limit >= snap.system.commit_total);
    try std.testing.expect(snap.system.commit_total > 0);
    try std.testing.expect(snap.top_count > 0);
    try std.testing.expect(snap.drive_count > 0);
}
