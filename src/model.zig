//! What one sample holds. Shared by the sampler, the GUI, the history and
//! the JSON report.

const std = @import("std");
const tree = @import("tree.zig");
const frametrace = @import("frametrace.zig");

pub const name_cap = 64;

pub fn Name() type {
    return struct {
        buf: [name_cap]u8 = undefined,
        len: u8 = 0,

        pub fn set(self: *@This(), s: []const u8) void {
            self.len = @intCast(@min(s.len, name_cap));
            @memcpy(self.buf[0..self.len], s[0..self.len]);
        }
        pub fn get(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }
    };
}
pub const ProcName = Name();

/// One process of the watched tree (or the monitor itself) at one sample.
pub const Row = struct {
    pid: u32 = 0,
    parent: u32 = 0,
    depth: u8 = 0,
    kind: tree.Kind = .child,
    name: ProcName = .{},
    cpu_pct: f64 = 0,
    private_ws: u64 = 0,
    ws: u64 = 0,
    /// Private bytes (`PrivateUsage`): what the process has committed.
    commit: u64 = 0,
    threads: u32 = 0,
    handles: u32 = 0,
    page_faults: u64 = 0,
    faults_per_s: f64 = 0,
    io_read_bps: f64 = 0,
    io_write_bps: f64 = 0,
    io_other_bps: f64 = 0,
    io_read_total: u64 = 0,
    io_write_total: u64 = 0,
    /// Context switches of all its threads per second.
    wakeups_per_s: f64 = 0,
    gpu_dedicated: ?u64 = null,
    gpu_shared: ?u64 = null,
    gpu_pct: ?f64 = null,
    /// True when memory came from K32GetProcessMemoryInfo (false: the
    /// process could not be opened and the kernel's process list was used).
    opened: bool = false,
};

pub const Totals = struct {
    procs: u32 = 0,
    cpu_pct: f64 = 0,
    private_ws: u64 = 0,
    ws: u64 = 0,
    commit: u64 = 0,
    threads: u32 = 0,
    handles: u32 = 0,
    faults_per_s: f64 = 0,
    io_read_bps: f64 = 0,
    io_write_bps: f64 = 0,
    wakeups_per_s: f64 = 0,
    gpu_dedicated: u64 = 0,
    gpu_shared: u64 = 0,
    /// The busiest process's GPU share (shares of different processes on
    /// one engine do add up, but Task Manager shows them per process).
    gpu_pct: f64 = 0,
    gpu_available: bool = false,

    pub fn add(self: *Totals, r: *const Row) void {
        self.procs += 1;
        self.cpu_pct += r.cpu_pct;
        self.private_ws += r.private_ws;
        self.ws += r.ws;
        self.commit += r.commit;
        self.threads += r.threads;
        self.handles += r.handles;
        self.faults_per_s += r.faults_per_s;
        self.io_read_bps += r.io_read_bps;
        self.io_write_bps += r.io_write_bps;
        self.wakeups_per_s += r.wakeups_per_s;
        if (r.gpu_dedicated) |v| {
            self.gpu_available = true;
            self.gpu_dedicated += v;
        }
        if (r.gpu_shared) |v| self.gpu_shared += v;
        if (r.gpu_pct) |v| self.gpu_pct += v;
    }
};

pub const System = struct {
    commit_total: u64 = 0,
    commit_limit: u64 = 0,
    commit_peak: u64 = 0,
    phys_total: u64 = 0,
    phys_available: u64 = 0,
    pagefile_total: u64 = 0,
    pagefile_in_use: u64 = 0,
    pagefile_count: u32 = 0,
    process_count: u32 = 0,
    thread_count: u32 = 0,
    handle_count: u32 = 0,
    cpus: u32 = 0,
};

pub const Drive = struct {
    letter: u8,
    free: u64,
    total: u64,
};

pub const Top = struct {
    pid: u32,
    name: ProcName,
    commit: u64,
};

pub const Explorer = struct {
    pid: u32 = 0,
    commit: u64 = 0,
    /// Least-squares slope of its private bytes over the watch window.
    mb_per_min: ?f64 = null,
    window_s: f64 = 0,
    flagged: bool = false,
};

pub const leak_threshold_mb_per_min: f64 = 5.0;

pub const Snapshot = struct {
    /// Milliseconds since sampling started.
    t_ms: u64 = 0,
    unix_ms: i64 = 0,
    dt_s: f64 = 0,
    target_found: bool = false,
    rows: std.ArrayList(Row) = .empty,
    totals: Totals = .{},
    system: System = .{},
    drives: [26]Drive = undefined,
    drive_count: u8 = 0,
    top: [10]Top = undefined,
    top_count: u8 = 0,
    explorer: Explorer = .{},
    self_row: Row = .{},
    frames: ?frametrace.Report = null,
    /// Time the sample took, for the monitor's own row.
    sample_ms: f64 = 0,

    pub fn deinit(self: *Snapshot, gpa: std.mem.Allocator) void {
        self.rows.deinit(gpa);
    }

    pub fn driveSlice(self: *const Snapshot) []const Drive {
        return self.drives[0..self.drive_count];
    }

    pub fn topSlice(self: *const Snapshot) []const Top {
        return self.top[0..self.top_count];
    }
};
