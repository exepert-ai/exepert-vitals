//! The few Win32 and NT declarations exepert-vitals needs, declared here so
//! the sampler and the CLI do not depend on the GUI's bindings.

const std = @import("std");

pub const BOOL = i32;
pub const DWORD = u32;
pub const HANDLE = *anyopaque;
pub const HWND = *opaque {};
pub const NTSTATUS = i32;
pub const LARGE_INTEGER = i64;
pub const FILETIME = extern struct { low: u32, high: u32 };

pub const INVALID_HANDLE_VALUE: usize = std.math.maxInt(usize);

// ---------------------------------------------------------------- ntdll

pub const SystemProcessInformation: u32 = 5;
pub const SystemPageFileInformation: u32 = 18;
pub const ProcessCommandLineInformation: u32 = 60;
pub const STATUS_INFO_LENGTH_MISMATCH: NTSTATUS = @bitCast(@as(u32, 0xC0000004));
pub const STATUS_BUFFER_TOO_SMALL: NTSTATUS = @bitCast(@as(u32, 0xC0000023));

pub const UNICODE_STRING = extern struct {
    length: u16,
    max_length: u16,
    buffer: ?[*]u16,

    pub fn slice(self: UNICODE_STRING) []const u16 {
        const b = self.buffer orelse return &.{};
        return b[0 .. self.length / 2];
    }
};

/// SYSTEM_PROCESS_INFORMATION as the kernel fills it in on 64-bit Windows
/// (Vista and later field names).
pub const SYSTEM_PROCESS_INFORMATION = extern struct {
    next_entry_offset: u32,
    number_of_threads: u32,
    working_set_private_size: i64,
    hard_fault_count: u32,
    number_of_threads_high_watermark: u32,
    cycle_time: u64,
    create_time: i64,
    user_time: i64,
    kernel_time: i64,
    image_name: UNICODE_STRING,
    base_priority: i32,
    unique_process_id: usize,
    inherited_from_unique_process_id: usize,
    handle_count: u32,
    session_id: u32,
    unique_process_key: usize,
    peak_virtual_size: usize,
    virtual_size: usize,
    page_fault_count: u32,
    peak_working_set_size: usize,
    working_set_size: usize,
    quota_peak_paged_pool_usage: usize,
    quota_paged_pool_usage: usize,
    quota_peak_non_paged_pool_usage: usize,
    quota_non_paged_pool_usage: usize,
    pagefile_usage: usize,
    peak_pagefile_usage: usize,
    private_page_count: usize,
    read_operation_count: i64,
    write_operation_count: i64,
    other_operation_count: i64,
    read_transfer_count: i64,
    write_transfer_count: i64,
    other_transfer_count: i64,
};

pub const SYSTEM_THREAD_INFORMATION = extern struct {
    kernel_time: i64,
    user_time: i64,
    create_time: i64,
    wait_time: u32,
    start_address: usize,
    unique_process: usize,
    unique_thread: usize,
    priority: i32,
    base_priority: i32,
    context_switches: u32,
    thread_state: u32,
    wait_reason: u32,
};

pub const SYSTEM_PAGEFILE_INFORMATION = extern struct {
    next_entry_offset: u32,
    total_size: u32, // pages
    total_in_use: u32, // pages
    peak_usage: u32, // pages
    page_file_name: UNICODE_STRING,
};

comptime {
    if (@import("builtin").cpu.arch == .x86_64 or @import("builtin").cpu.arch == .aarch64) {
        std.debug.assert(@sizeOf(SYSTEM_PROCESS_INFORMATION) == 0x100);
        std.debug.assert(@offsetOf(SYSTEM_PROCESS_INFORMATION, "unique_process_id") == 0x50);
        std.debug.assert(@offsetOf(SYSTEM_PROCESS_INFORMATION, "page_fault_count") == 0x80);
        std.debug.assert(@offsetOf(SYSTEM_PROCESS_INFORMATION, "private_page_count") == 0xC8);
        std.debug.assert(@sizeOf(SYSTEM_THREAD_INFORMATION) == 0x50);
        std.debug.assert(@offsetOf(SYSTEM_THREAD_INFORMATION, "context_switches") == 0x40);
    }
}

pub extern "ntdll" fn NtQuerySystemInformation(
    class: u32,
    info: ?*anyopaque,
    len: u32,
    ret_len: ?*u32,
) callconv(.winapi) NTSTATUS;

pub extern "ntdll" fn NtQueryInformationProcess(
    process: HANDLE,
    class: u32,
    info: ?*anyopaque,
    len: u32,
    ret_len: ?*u32,
) callconv(.winapi) NTSTATUS;

// ---------------------------------------------------------------- kernel32

pub const PROCESS_QUERY_LIMITED_INFORMATION: DWORD = 0x1000;

pub const PROCESS_MEMORY_COUNTERS_EX2 = extern struct {
    cb: DWORD,
    page_fault_count: DWORD,
    peak_working_set_size: usize,
    working_set_size: usize,
    quota_peak_paged_pool_usage: usize,
    quota_paged_pool_usage: usize,
    quota_peak_non_paged_pool_usage: usize,
    quota_non_paged_pool_usage: usize,
    pagefile_usage: usize,
    peak_pagefile_usage: usize,
    private_usage: usize,
    private_working_set_size: usize,
    shared_commit_usage: u64,
};

pub const PERFORMANCE_INFORMATION = extern struct {
    cb: DWORD,
    commit_total: usize,
    commit_limit: usize,
    commit_peak: usize,
    physical_total: usize,
    physical_available: usize,
    system_cache: usize,
    kernel_total: usize,
    kernel_paged: usize,
    kernel_nonpaged: usize,
    page_size: usize,
    handle_count: DWORD,
    process_count: DWORD,
    thread_count: DWORD,
};

pub const SYSTEM_INFO = extern struct {
    processor_architecture: u16,
    reserved: u16,
    page_size: DWORD,
    minimum_application_address: ?*anyopaque,
    maximum_application_address: ?*anyopaque,
    active_processor_mask: usize,
    number_of_processors: DWORD,
    processor_type: DWORD,
    allocation_granularity: DWORD,
    processor_level: u16,
    processor_revision: u16,
};

pub const SYSTEMTIME = extern struct {
    year: u16,
    month: u16,
    day_of_week: u16,
    day: u16,
    hour: u16,
    minute: u16,
    second: u16,
    milliseconds: u16,
};

pub extern "kernel32" fn OpenProcess(access: DWORD, inherit: BOOL, pid: DWORD) callconv(.winapi) ?HANDLE;
pub extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn K32GetProcessMemoryInfo(process: HANDLE, counters: *PROCESS_MEMORY_COUNTERS_EX2, cb: DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn K32GetPerformanceInfo(info: *PERFORMANCE_INFORMATION, cb: DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) DWORD;
pub extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
pub extern "kernel32" fn GetSystemInfo(info: *SYSTEM_INFO) callconv(.winapi) void;
pub extern "kernel32" fn GetActiveProcessorCount(group: u16) callconv(.winapi) DWORD;
pub extern "kernel32" fn QueryPerformanceCounter(count: *i64) callconv(.winapi) BOOL;
pub extern "kernel32" fn QueryPerformanceFrequency(freq: *i64) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetSystemTimeAsFileTime(ft: *FILETIME) callconv(.winapi) void;
pub extern "kernel32" fn GetSystemTime(st: *SYSTEMTIME) callconv(.winapi) void;
pub extern "kernel32" fn GetLocalTime(st: *SYSTEMTIME) callconv(.winapi) void;
pub extern "kernel32" fn Sleep(ms: DWORD) callconv(.winapi) void;
pub extern "kernel32" fn GetLogicalDrives() callconv(.winapi) DWORD;
pub extern "kernel32" fn GetDriveTypeW(root: [*:0]const u16) callconv(.winapi) u32;
pub extern "kernel32" fn GetDiskFreeSpaceExW(root: [*:0]const u16, free_to_caller: ?*u64, total: ?*u64, free_total: ?*u64) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetErrorMode(mode: u32) callconv(.winapi) u32;
pub extern "kernel32" fn GetModuleFileNameW(module: ?*anyopaque, name: [*]u16, size: DWORD) callconv(.winapi) DWORD;
pub extern "kernel32" fn GetConsoleWindow() callconv(.winapi) ?HWND;
pub extern "kernel32" fn GetConsoleProcessList(list: [*]DWORD, count: DWORD) callconv(.winapi) DWORD;
pub extern "kernel32" fn FreeConsole() callconv(.winapi) BOOL;
pub extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: DWORD, share: DWORD, sa: ?*anyopaque, disposition: DWORD, flags: DWORD, template: ?HANDLE) callconv(.winapi) usize;
pub extern "kernel32" fn ReadFile(h: HANDLE, buf: [*]u8, len: DWORD, read: ?*DWORD, overlapped: ?*anyopaque) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetFileSizeEx(h: HANDLE, size: *i64) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetFilePointerEx(h: HANDLE, distance: i64, new_pos: ?*i64, method: DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;
pub extern "kernel32" fn GetEnvironmentVariableW(name: [*:0]const u16, buf: ?[*]u16, size: DWORD) callconv(.winapi) DWORD;
pub extern "kernel32" fn SetProcessWorkingSetSizeEx(process: HANDLE, min: usize, max: usize, flags: DWORD) callconv(.winapi) BOOL;

pub const DRIVE_FIXED: u32 = 3;
pub const SEM_FAILCRITICALERRORS: u32 = 0x0001;
pub const GENERIC_READ: DWORD = 0x80000000;
pub const FILE_SHARE_READ: DWORD = 1;
pub const FILE_SHARE_WRITE: DWORD = 2;
pub const FILE_SHARE_DELETE: DWORD = 4;
pub const OPEN_EXISTING: DWORD = 3;
pub const FILE_ATTRIBUTE_NORMAL: DWORD = 0x80;

// ---------------------------------------------------------------- pdh

pub const PDH_HQUERY = *opaque {};
pub const PDH_HCOUNTER = *opaque {};
pub const PDH_FMT_DOUBLE: DWORD = 0x00000200;
pub const PDH_FMT_LARGE: DWORD = 0x00000400;
pub const PDH_FMT_NOCAP100: DWORD = 0x00008000;
pub const PDH_MORE_DATA: i32 = @bitCast(@as(u32, 0x800007D2));
pub const PDH_CSTATUS_VALID_DATA: DWORD = 0;
pub const PDH_CSTATUS_NEW_DATA: DWORD = 1;

pub const PDH_FMT_COUNTERVALUE = extern struct {
    status: DWORD,
    value: extern union {
        long_value: i32,
        double_value: f64,
        large_value: i64,
        ansi: ?[*:0]const u8,
        wide: ?[*:0]const u16,
    },
};

pub const PDH_FMT_COUNTERVALUE_ITEM_W = extern struct {
    name: [*:0]const u16,
    value: PDH_FMT_COUNTERVALUE,
};

pub extern "pdh" fn PdhOpenQueryW(source: ?[*:0]const u16, user: usize, query: *?PDH_HQUERY) callconv(.winapi) i32;
pub extern "pdh" fn PdhAddEnglishCounterW(query: PDH_HQUERY, path: [*:0]const u16, user: usize, counter: *?PDH_HCOUNTER) callconv(.winapi) i32;
pub extern "pdh" fn PdhCollectQueryData(query: PDH_HQUERY) callconv(.winapi) i32;
pub extern "pdh" fn PdhGetFormattedCounterArrayW(counter: PDH_HCOUNTER, format: DWORD, size: *DWORD, count: *DWORD, items: ?[*]PDH_FMT_COUNTERVALUE_ITEM_W) callconv(.winapi) i32;
pub extern "pdh" fn PdhCloseQuery(query: PDH_HQUERY) callconv(.winapi) i32;
pub extern "pdh" fn PdhRemoveCounter(counter: PDH_HCOUNTER) callconv(.winapi) i32;

// ---------------------------------------------------------------- user32

pub const POINT = extern struct { x: i32, y: i32 };
pub extern "user32" fn GetShellWindow() callconv(.winapi) ?HWND;
pub extern "user32" fn GetWindowThreadProcessId(hwnd: HWND, pid: ?*DWORD) callconv(.winapi) DWORD;
pub extern "user32" fn WindowFromPoint(pt: POINT) callconv(.winapi) ?HWND;
pub extern "user32" fn GetAncestor(hwnd: HWND, flags: u32) callconv(.winapi) ?HWND;
pub const GA_ROOT: u32 = 2;

// ---------------------------------------------------------------- helpers

/// A query-limited process handle, or null when the process is protected,
/// elevated above us or gone.
pub fn openLimited(pid: u32) ?HANDLE {
    return OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
}

pub fn qpcNow() i64 {
    var c: i64 = 0;
    _ = QueryPerformanceCounter(&c);
    return c;
}

var qpc_freq: i64 = 0;
pub fn qpcFreq() i64 {
    if (qpc_freq == 0) _ = QueryPerformanceFrequency(&qpc_freq);
    return qpc_freq;
}

/// Monotonic nanoseconds.
pub fn nowNs() u64 {
    const c: u128 = @intCast(qpcNow());
    return @intCast(c * std.time.ns_per_s / @as(u128, @intCast(qpcFreq())));
}

/// Milliseconds since the Unix epoch, from the system clock.
pub fn unixMs() i64 {
    var ft: FILETIME = undefined;
    GetSystemTimeAsFileTime(&ft);
    const t: i64 = @bitCast((@as(u64, ft.high) << 32) | ft.low);
    return @divFloor(t - 116444736000000000, 10_000);
}

pub fn logicalCpus() u32 {
    const n = GetActiveProcessorCount(0xFFFF); // ALL_PROCESSOR_GROUPS
    if (n > 0) return n;
    var si: SYSTEM_INFO = undefined;
    GetSystemInfo(&si);
    return @max(1, si.number_of_processors);
}

/// UTF-16 to UTF-8 into a fixed buffer, lossy on bad surrogates, truncated
/// at the buffer's end.
pub fn utf16ToUtf8(dst: []u8, src: []const u16) []u8 {
    var n: usize = 0;
    var it = std.unicode.Utf16LeIterator.init(src);
    while (true) {
        const cp = it.nextCodepoint() catch 0xFFFD orelse break;
        var tmp: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &tmp) catch 0;
        if (n + len > dst.len) break;
        @memcpy(dst[n .. n + len], tmp[0..len]);
        n += len;
    }
    return dst[0..n];
}

/// ASCII-only UTF-8 to UTF-16 for paths and counter names we build ourselves.
pub fn utf8ToUtf16Z(dst: []u16, src: []const u8) ?[:0]const u16 {
    const n = std.unicode.utf8ToUtf16Le(dst[0 .. dst.len - 1], src) catch return null;
    dst[n] = 0;
    return dst[0..n :0];
}
