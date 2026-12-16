//! The window: dvui on its native DX11 backend, drawn only when something
//! changed (input, a new sample, an animation), and asleep while minimised.

const std = @import("std");
const dvui = @import("dvui");
const Backend = @import("backend");
const win32 = Backend.win32;
const core = @import("core");
const th = @import("theme.zig");

const W = core.win;
const model = core.model;
const hist = core.history;
const fmtx = core.fmt;
const cli = core.cli;

// ------------------------------------------------------------ user32 bits
// Declared here with plain types; dvui's backend does not use these.
const QS_ALLINPUT: u32 = 0x04FF;
const MWMO_INPUTAVAILABLE: u32 = 0x0004;
const INFINITE: u32 = 0xFFFFFFFF;
const WH_MOUSE_LL: i32 = 14;
const HC_ACTION: i32 = 0;
const SIZE_MINIMIZED: usize = 1;
const LowLevelMouseProc = *const fn (i32, usize, isize) callconv(.winapi) isize;
const MSLLHOOKSTRUCT = extern struct { pt: W.POINT, mouse_data: u32, flags: u32, time: u32, extra: usize };
extern "user32" fn MsgWaitForMultipleObjectsEx(n: u32, handles: ?*const anyopaque, ms: u32, wake_mask: u32, flags: u32) callconv(.winapi) u32;
extern "user32" fn WaitMessage() callconv(.winapi) i32;
extern "user32" fn SetWindowsHookExW(id: i32, proc: LowLevelMouseProc, hmod: ?*anyopaque, tid: u32) callconv(.winapi) ?*anyopaque;
extern "user32" fn UnhookWindowsHookEx(h: *anyopaque) callconv(.winapi) i32;
extern "user32" fn CallNextHookEx(h: ?*anyopaque, code: i32, w: usize, l: isize) callconv(.winapi) isize;
extern "user32" fn IsIconic(hwnd: *anyopaque) callconv(.winapi) i32;
extern "user32" fn SetWindowTextW(hwnd: *anyopaque, text: [*:0]const u16) callconv(.winapi) i32;
extern "user32" fn LoadIconW(inst: ?*anyopaque, name: usize) callconv(.winapi) ?*anyopaque;
extern "user32" fn GetDpiForWindow(hwnd: *anyopaque) callconv(.winapi) u32;
const State = struct {
    gpa: std.mem.Allocator,
    hwnd: win32.HWND = undefined,
    win_state: Backend.WindowState = undefined,
    backend: Backend.Context = undefined,
    sampler: core.sampler.Sampler,
    history: hist.History,
    snap: model.Snapshot = .{},
    has_snap: bool = false,
    interval_ns: u64,
    next_sample_ns: u64 = 0,
    anim_deadline_ns: u64 = std.math.maxInt(u64),
    dirty: bool = true,
    quit: bool = false,
    paused: bool = false,
    gpu: bool,
    minimized: bool = false,
    min_since_ns: u64 = 0,
    min_switches: u64 = 0,
    min_report: ?struct { switches: u64, seconds: f64 } = null,
    target_text: [128]u8 = undefined,
    target_len: usize = 0,
    set_entry_text: bool = true,
    trace_text: [260]u8 = undefined,
    trace_len: usize = 0,
    set_trace_text: bool = true,
    message: [320]u8 = undefined,
    message_len: usize = 0,
    message_ok: bool = true,
    export_requested: bool = false,
    last_export: [300]u8 = undefined,
    last_export_len: usize = 0,
    picking: bool = false,
    pick_hook: ?*anyopaque = null,
    pick_point: ?W.POINT = null,
    pick_ready: bool = false,
    pick_cancel: bool = false,
    pick_started_ns: u64 = 0,
    swallow_up: bool = false,
    exe_bytes: u64 = 0,
    draws: u64 = 0,
    draw_times: [16]u64 = @splat(0),
    last_frame_ms: f64 = 0,
    trimmed: bool = true,
    renderer: cli.Renderer = .warp,
    group_helpers: bool = true,
    userprofile: ?[]const u8 = null,

    fn setMessage(self: *State, ok: bool, comptime f: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&self.message, f, args) catch self.message[0..0];
        self.message_len = s.len;
        self.message_ok = ok;
        self.dirty = true;
    }

    fn targetString(self: *const State) []const u8 {
        return self.target_text[0..self.target_len];
    }

    fn setTargetString(self: *State, s: []const u8) void {
        self.target_len = @min(s.len, self.target_text.len);
        @memcpy(self.target_text[0..self.target_len], s[0..self.target_len]);
        self.set_entry_text = true;
    }
};

var st: State = undefined;
var attached = false;

pub fn run(gpa: std.mem.Allocator, a: cli.Args, userprofile: ?[]const u8) !u8 {
    dvui.io = core.sys.io();
    detachOwnConsole();

    st = .{
        .gpa = gpa,
        .sampler = try core.sampler.Sampler.init(gpa, .{ .gpu = a.gpu, .frame_trace_path = a.frame_trace }),
        .history = try hist.History.init(gpa, 600),
        .interval_ns = @as(u64, a.interval_ms) * std.time.ns_per_ms,
        .gpu = a.gpu,
        .exe_bytes = core.selfExeBytes(),
        .userprofile = userprofile,
    };
    defer st.sampler.deinit();
    defer st.history.deinit();
    defer st.snap.deinit(gpa);
    st.sampler.setTarget(a.target);
    st.setTargetString(a.target_text);
    st.renderer = a.renderer;
    if (a.frame_trace) |p| {
        st.trace_len = @min(p.len, st.trace_text.len);
        @memcpy(st.trace_text[0..st.trace_len], p[0..st.trace_len]);
    }

    try createWindow(a.renderer);
    updateTitle();

    loop();
    if (st.pick_hook) |h| _ = UnhookWindowsHookEx(h);
    if (attached) st.backend.deinit();
    return 0;
}

/// A console the exe opened only for itself (Windows before 11 24H2
/// ignores the manifest's `detached` policy) is closed.
fn detachOwnConsole() void {
    if (W.GetConsoleWindow() == null) return;
    var pids: [4]u32 = undefined;
    if (W.GetConsoleProcessList(&pids, pids.len) == 1) _ = W.FreeConsole();
}

// ------------------------------------------------------------ window

const class_name = win32.L("ExepertVitals");

fn createWindow(renderer: cli.Renderer) !void {
    const hinst = win32.GetModuleHandleW(null);
    const wc: win32.WNDCLASSEXW = .{
        .cbSize = @sizeOf(win32.WNDCLASSEXW),
        .style = .{ .DBLCLKS = 1 },
        .lpfnWndProc = wndProc,
        .cbClsExtra = 0,
        .cbWndExtra = @sizeOf(usize),
        .hInstance = hinst,
        .hIcon = @ptrCast(LoadIconW(@ptrCast(hinst), 1)),
        .hCursor = win32.LoadCursorW(null, win32.IDC_ARROW),
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = class_name,
        .hIconSm = @ptrCast(LoadIconW(@ptrCast(hinst), 1)),
    };
    if (win32.RegisterClassExW(&wc) == 0) return error.RegisterClass;

    const style = win32.WS_OVERLAPPEDWINDOW;
    const style_ex: win32.WINDOW_EX_STYLE = .{ .APPWINDOW = 1, .WINDOWEDGE = 1 };
    const hwnd = win32.CreateWindowExW(style_ex, class_name, win32.L("exepert-vitals"), style, win32.CW_USEDEFAULT, win32.CW_USEDEFAULT, 0, 0, null, null, hinst, null) orelse return error.CreateWindow;
    st.hwnd = hwnd;

    // Dark title bar in the theme's colours.
    const dark: i32 = 1;
    _ = win32.DwmSetWindowAttribute(hwnd, .USE_IMMERSIVE_DARK_MODE, &dark, 4);
    const caption: u32 = 0x00070907; // COLORREF of #070907
    const border: u32 = 0x0000856f; // #6f8500
    const title_text: u32 = 0x0000f0c8; // #c8f000
    _ = win32.DwmSetWindowAttribute(hwnd, .CAPTION_COLOR, &caption, 4);
    _ = win32.DwmSetWindowAttribute(hwnd, .BORDER_COLOR, &border, 4);
    _ = win32.DwmSetWindowAttribute(hwnd, .TEXT_COLOR, &title_text, 4);

    const dpi = GetDpiForWindow(@ptrCast(hwnd));
    const sw = win32.GetSystemMetricsForDpi(@backingInt(win32.SM_CXSCREEN), dpi);
    const sh = win32.GetSystemMetricsForDpi(@backingInt(win32.SM_CYSCREEN), dpi);
    var rect: win32.RECT = .{ .left = 0, .top = 0, .right = @min(sw - 40, win32.scaleDpi(i32, 1360, dpi)), .bottom = @min(sh - 80, win32.scaleDpi(i32, 880, dpi)) };
    _ = win32.AdjustWindowRectEx(&rect, style, 0, style_ex);
    const ww = rect.right - rect.left;
    const wh = rect.bottom - rect.top;
    _ = win32.SetWindowPos(hwnd, null, @divFloor(sw - ww, 2), @divFloor(sh - wh, 2), ww, wh, win32.SWP_NOCOPYBITS);

    const dx = createDevice(hwnd, renderer) orelse return error.D3D11;
    st.backend = try Backend.attach(hwnd, &st.win_state, st.gpa, dx, .{
        .vsync = true,
        .window_init_opts = .{ .theme = th.theme },
    });
    attached = true;
    _ = win32.ShowWindow(hwnd, .{ .SHOWNORMAL = 1 });
    _ = win32.UpdateWindow(hwnd);
}

/// A D3D11 device with a two-buffer flip-model swap chain. Both renderers
/// ask Direct3D not to start worker threads: drawing happens on the UI
/// thread, once per change. WARP is the fallback when hardware fails.
fn createDevice(hwnd: win32.HWND, renderer: cli.Renderer) ?Backend.Directx11Options {
    const client = win32.getClientSize(hwnd);
    var sd = std.mem.zeroes(win32.DXGI_SWAP_CHAIN_DESC);
    sd.BufferCount = 2;
    sd.BufferDesc.Width = @intCast(@max(client.cx, 1));
    sd.BufferDesc.Height = @intCast(@max(client.cy, 1));
    sd.BufferDesc.Format = win32.DXGI_FORMAT_R8G8B8A8_UNORM;
    sd.BufferUsage = win32.DXGI_USAGE_RENDER_TARGET_OUTPUT;
    @setRuntimeSafety(false);
    sd.OutputWindow = hwnd;
    @setRuntimeSafety(true);
    sd.SampleDesc.Count = 1;
    sd.SampleDesc.Quality = 0;
    sd.Windowed = 1;
    sd.SwapEffect = win32.DXGI_SWAP_EFFECT_FLIP_DISCARD;

    const flags: win32.D3D11_CREATE_DEVICE_FLAG = .{ .SINGLETHREADED = 1, .PREVENT_INTERNAL_THREADING_OPTIMIZATIONS = 1 };
    var level: win32.D3D_FEATURE_LEVEL = undefined;
    const levels = &[_]win32.D3D_FEATURE_LEVEL{ win32.D3D_FEATURE_LEVEL_11_0, win32.D3D_FEATURE_LEVEL_10_0 };
    var device: *win32.ID3D11Device = undefined;
    var context: *win32.ID3D11DeviceContext = undefined;
    var swap: *win32.IDXGISwapChain = undefined;
    const order: []const win32.D3D_DRIVER_TYPE = switch (renderer) {
        .warp => &.{win32.D3D_DRIVER_TYPE_WARP},
        .hardware => &.{ win32.D3D_DRIVER_TYPE_HARDWARE, win32.D3D_DRIVER_TYPE_WARP },
    };
    for (order) |driver| {
        const res = win32.D3D11CreateDeviceAndSwapChain(null, driver, null, flags, levels, 2, win32.D3D11_SDK_VERSION, &sd, &swap, &device, &level, &context);
        if (res == win32.S_OK) return .{ .device = device, .device_context = context, .swap_chain = swap };
    }
    return null;
}

fn wndProc(hwnd: win32.HWND, msg: u32, wparam: win32.WPARAM, lparam: win32.LPARAM) callconv(.winapi) win32.LRESULT {
    switch (msg) {
        win32.WM_SIZE => {
            if (wparam == SIZE_MINIMIZED) {
                enterMinimized();
                // No zero-sized swap chain: nothing is drawn until restored.
                return 0;
            }
            if (st.minimized) leaveMinimized();
            st.dirty = true;
        },
        win32.WM_GETMINMAXINFO => {
            const mmi: *win32.MINMAXINFO = @ptrFromInt(@as(usize, @bitCast(lparam)));
            const dpi = GetDpiForWindow(@ptrCast(hwnd));
            const scale: f32 = if (dpi == 0) 1 else @as(f32, @floatFromInt(dpi)) / 96.0;
            mmi.ptMinTrackSize = .{ .x = @intFromFloat(640 * scale), .y = @intFromFloat(420 * scale) };
            return 0;
        },
        win32.WM_ERASEBKGND => return 1,
        win32.WM_MOUSEMOVE, win32.WM_LBUTTONDOWN, win32.WM_LBUTTONUP, win32.WM_LBUTTONDBLCLK, win32.WM_RBUTTONDOWN, win32.WM_RBUTTONUP, win32.WM_MBUTTONDOWN, win32.WM_MBUTTONUP, win32.WM_MOUSEWHEEL, win32.WM_MOUSEHWHEEL, win32.WM_KEYDOWN, win32.WM_KEYUP, win32.WM_SYSKEYDOWN, win32.WM_SYSKEYUP, win32.WM_CHAR, win32.WM_SETFOCUS, win32.WM_KILLFOCUS, win32.WM_CLOSE, win32.WM_DPICHANGED, win32.WM_ACTIVATE, win32.WM_PAINT => st.dirty = true,
        else => {},
    }
    if (attached) return Backend.wndProc(hwnd, msg, wparam, lparam);
    return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
}

fn selfSwitches() u64 {
    // One kernel process list read; only on minimise and restore.
    var buf_len: u32 = 0;
    _ = W.NtQuerySystemInformation(W.SystemProcessInformation, null, 0, &buf_len);
    const buf = st.gpa.alignedAlloc(u8, .@"8", buf_len + 256 * 1024) catch return 0;
    defer st.gpa.free(buf);
    if (W.NtQuerySystemInformation(W.SystemProcessInformation, buf.ptr, @intCast(buf.len), null) < 0) return 0;
    const me = W.GetCurrentProcessId();
    var off: usize = 0;
    while (true) {
        const p: *const W.SYSTEM_PROCESS_INFORMATION = @ptrCast(@alignCast(buf.ptr + off));
        if (p.unique_process_id == me) {
            const threads: [*]const W.SYSTEM_THREAD_INFORMATION = @ptrCast(@alignCast(buf.ptr + off + @sizeOf(W.SYSTEM_PROCESS_INFORMATION)));
            var sum: u64 = 0;
            for (threads[0..p.number_of_threads]) |t| sum += t.context_switches;
            return sum;
        }
        if (p.next_entry_offset == 0) return 0;
        off += p.next_entry_offset;
    }
}

fn enterMinimized() void {
    if (st.minimized) return;
    st.minimized = true;
    // Nothing is drawn until restored: hand Direct3D's pools back now.
    if (attached) trimGpu();
    st.trimmed = true;
    st.min_switches = selfSwitches();
    st.min_since_ns = W.nowNs();
}

fn leaveMinimized() void {
    st.minimized = false;
    const now = W.nowNs();
    const sw = selfSwitches();
    st.min_report = .{
        .switches = sw -| st.min_switches,
        .seconds = @as(f64, @floatFromInt(now - st.min_since_ns)) / 1e9,
    };
    // Sample at once on restore: the last one is stale.
    st.next_sample_ns = 0;
    st.dirty = true;
}

// ------------------------------------------------------------ loop

fn loop() void {
    var msg: win32.MSG = undefined;
    outer: while (!st.quit) {
        while (win32.PeekMessageW(&msg, null, 0, 0, win32.PM_REMOVE) != 0) {
            if (msg.message == win32.WM_QUIT) break :outer;
            _ = win32.TranslateMessage(&msg);
            _ = win32.DispatchMessageW(&msg);
        }
        if (st.quit) break;

        if (st.minimized or IsIconic(@ptrCast(st.hwnd)) != 0) {
            // Asleep: no sampling, no drawing, no timers, until a message.
            if (!st.minimized) enterMinimized();
            _ = WaitMessage();
            continue;
        }

        if (st.pick_ready) finishPick();
        if (st.picking and W.nowNs() - st.pick_started_ns > 15 * std.time.ns_per_s) {
            stopPick();
            st.setMessage(false, "Pick cancelled after 15 s.", .{});
        }

        var now = W.nowNs();
        if (!st.paused and now >= st.next_sample_ns) {
            sampleNow();
            st.next_sample_ns = if (st.next_sample_ns == 0 or now - st.next_sample_ns > st.interval_ns) now + st.interval_ns else st.next_sample_ns + st.interval_ns;
            now = W.nowNs();
        }

        if (st.dirty or now >= st.anim_deadline_ns) {
            st.dirty = false;
            const wait_us = drawFrame() catch |e| blk: {
                std.log.err("frame failed: {t}", .{e});
                break :blk null;
            };
            const after = W.nowNs();
            st.anim_deadline_ns = if (wait_us) |us| after + @as(u64, us) * 1000 else std.math.maxInt(u64);
            if (st.export_requested) {
                st.export_requested = false;
                exportReport();
            }
            if (st.quit) break;
        }

        // Wait for input, the next sample or the next animation frame.
        now = W.nowNs();
        var deadline = st.anim_deadline_ns;
        if (!st.paused) deadline = @min(deadline, st.next_sample_ns);
        if (st.picking) deadline = @min(deadline, st.pick_started_ns + 15 * std.time.ns_per_s);
        const timeout: u32 = if (deadline == std.math.maxInt(u64)) INFINITE else if (deadline <= now) 0 else @intCast(@min((deadline - now + std.time.ns_per_ms - 1) / std.time.ns_per_ms, INFINITE - 1));
        // Going quiet for a while: hand Direct3D's buffer pools back first.
        if (timeout >= 200 and !st.trimmed) {
            trimGpu();
            st.trimmed = true;
        }
        if (timeout > 0) _ = MsgWaitForMultipleObjectsEx(0, null, timeout, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
    }
}

fn sampleNow() void {
    st.sampler.sample(&st.snap) catch |e| {
        st.setMessage(false, "Sample failed: {t}", .{e});
        return;
    };
    st.has_snap = true;
    st.history.push(&st.snap) catch {};
    st.dirty = true;
}

fn drawFrame() !?u32 {
    const t0 = W.nowNs();
    const win = st.backend.getWindow();
    const nstime = win.beginWait(false);
    try win.begin(nstime);
    ui();
    for (dvui.events()) |*e| {
        if (!dvui.eventMatchSimple(e, win.data())) continue;
        if ((e.evt == .window and e.evt.window.action == .close) or (e.evt == .app and e.evt.app.action == .quit)) {
            e.handle(@src(), win.data());
            st.quit = true;
        }
    }
    const wait = try win.end(.{});
    st.backend.setCursor(win.cursorRequested());
    st.trimmed = false;
    st.draw_times[st.draws % st.draw_times.len] = t0;
    st.draws += 1;
    st.last_frame_ms = @as(f64, @floatFromInt(W.nowNs() - t0)) / 1e6;
    return wait;
}

/// Give Direct3D's buffer pools back after a frame when nothing is
/// animating: the backend makes new buffers for every draw call, and WARP
/// would otherwise keep about 10 MB of them between frames.
fn trimGpu() void {
    var dxgi: ?*win32.IDXGIDevice3 = null;
    if (st.win_state.device.IUnknown.QueryInterface(win32.IID_IDXGIDevice3, @ptrCast(&dxgi)) != win32.S_OK) return;
    const d = dxgi orelse return;
    d.Trim();
    _ = d.IUnknown.Release();
}

fn updateTitle() void {
    var buf8: [200]u8 = undefined;
    const t = if (st.target_len > 0)
        std.fmt.bufPrint(&buf8, "exepert-vitals - {s}", .{st.targetString()}) catch "exepert-vitals"
    else
        "exepert-vitals";
    var buf16: [200]u16 = undefined;
    if (W.utf8ToUtf16Z(&buf16, t)) |z| _ = SetWindowTextW(@ptrCast(st.hwnd), z.ptr);
}

// ------------------------------------------------------------ pick window

fn llMouse(code: i32, wparam: usize, lparam: isize) callconv(.winapi) isize {
    if (code == HC_ACTION) {
        const info: *const MSLLHOOKSTRUCT = @ptrFromInt(@as(usize, @bitCast(lparam)));
        if (st.picking and (wparam == win32.WM_LBUTTONDOWN or wparam == win32.WM_RBUTTONDOWN)) {
            // The click picks (or, right button, cancels); it does not reach
            // the window under it, and neither does its release.
            st.pick_cancel = wparam == win32.WM_RBUTTONDOWN;
            st.pick_point = info.pt;
            st.picking = false;
            st.swallow_up = true;
            return 1;
        }
        if (st.swallow_up and (wparam == win32.WM_LBUTTONUP or wparam == win32.WM_RBUTTONUP)) {
            st.swallow_up = false;
            st.pick_ready = true;
            return 1;
        }
    }
    return CallNextHookEx(null, code, wparam, lparam);
}

fn startPick() void {
    if (st.pick_hook != null) return;
    st.pick_hook = SetWindowsHookExW(WH_MOUSE_LL, llMouse, @ptrCast(win32.GetModuleHandleW(null)), 0);
    if (st.pick_hook == null) {
        st.setMessage(false, "Could not start picking (SetWindowsHookEx failed).", .{});
        return;
    }
    st.picking = true;
    st.pick_ready = false;
    st.swallow_up = false;
    st.pick_started_ns = W.nowNs();
    st.setMessage(true, "Click any window to watch its app. Right-click cancels.", .{});
}

fn stopPick() void {
    st.picking = false;
    st.swallow_up = false;
    if (st.pick_hook) |h| _ = UnhookWindowsHookEx(h);
    st.pick_hook = null;
}

fn finishPick() void {
    st.pick_ready = false;
    stopPick();
    const pt = st.pick_point orelse return;
    st.pick_point = null;
    if (st.pick_cancel) return st.setMessage(false, "Pick cancelled.", .{});
    const hwnd = W.WindowFromPoint(pt) orelse return st.setMessage(false, "No window there.", .{});
    const root = W.GetAncestor(hwnd, W.GA_ROOT) orelse hwnd;
    var pid: u32 = 0;
    _ = W.GetWindowThreadProcessId(root, &pid);
    if (pid == 0) return st.setMessage(false, "That window has no process id.", .{});
    if (pid == W.GetCurrentProcessId()) return st.setMessage(false, "That is this monitor; pick another window.", .{});
    var buf: [16]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{pid}) catch return;
    watch(s);
}

fn watch(text_in: []const u8) void {
    const t = std.mem.trim(u8, text_in, " \t\"");
    st.setTargetString(t);
    st.sampler.setTarget(core.sampler.Target.fromString(t));
    st.history.clear();
    st.next_sample_ns = 0;
    st.has_snap = false;
    updateTitle();
    st.setMessage(true, "Watching {s}.", .{t});
}

// ------------------------------------------------------------ export

fn exportReport() void {
    if (st.history.count() == 0) return st.setMessage(false, "Nothing recorded yet.", .{});
    var dir_buf: [400]u8 = undefined;
    const base = st.userprofile orelse ".";
    const dir = std.fmt.bufPrint(&dir_buf, "{s}\\Documents\\exepert-vitals", .{base}) catch return;
    if (!core.sys.makePath(dir)) return st.setMessage(false, "Could not create {s}", .{dir});
    var t: W.SYSTEMTIME = undefined;
    W.GetLocalTime(&t);
    var safe: [64]u8 = undefined;
    var n: usize = 0;
    for (st.targetString()) |c| {
        if (n == safe.len) break;
        safe[n] = if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.') c else '_';
        n += 1;
    }
    if (n == 0) {
        @memcpy(safe[0..4], "none");
        n = 4;
    }
    const path = std.fmt.bufPrint(&st.last_export, "{s}\\vitals-{s}-{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}.json", .{ dir, safe[0..n], t.year, t.month, t.day, t.hour, t.minute, t.second }) catch return;
    st.last_export_len = path.len;
    var fbuf: [16 * 1024]u8 = undefined;
    var fw = core.sys.HandleWriter.create(path, &fbuf) catch return st.setMessage(false, "Could not write {s}", .{path});
    defer fw.close();
    core.report.writeReport(&fw.interface, st.gpa, &st.history, .{
        .version = core.version,
        .mode = "export",
        .target = st.targetString(),
        .interval_ms = st.interval_ns / std.time.ns_per_ms,
        .exe_bytes = st.exe_bytes,
        .gpu = st.gpu,
        .frame_trace = if (st.trace_len > 0) st.trace_text[0..st.trace_len] else null,
        .drives = st.snap.driveSlice(),
        .top = st.snap.topSlice(),
    }) catch |e| return st.setMessage(false, "Export failed: {t}", .{e});
    fw.interface.flush() catch |e| return st.setMessage(false, "Export failed: {t}", .{e});
    st.setMessage(true, "Exported {d} samples to {s}", .{ st.history.count(), path });
}

// ------------------------------------------------------------ drawing helpers

fn arena() std.mem.Allocator {
    return dvui.currentWindow().arena();
}

fn print(comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(arena(), f, args) catch "?";
}

fn bytes(v: u64) []const u8 {
    const b = arena().alloc(u8, 24) catch return "?";
    return fmtx.bytes(b, v);
}

fn optBytes(v: ?u64) []const u8 {
    return if (v) |x| bytes(x) else "-";
}

fn pct(v: f64) []const u8 {
    const b = arena().alloc(u8, 16) catch return "?";
    return fmtx.pct(b, v);
}

fn optPct(v: ?f64) []const u8 {
    return if (v) |x| pct(x) else "-";
}

fn rate(v: f64) []const u8 {
    const b = arena().alloc(u8, 16) catch return "?";
    return fmtx.rate(b, v);
}

fn bps(v: f64) []const u8 {
    const b = arena().alloc(u8, 32) catch return "?";
    return fmtx.bytesPerSec(b, v);
}

const mono: dvui.Font = .find(.{ .family = "Vera Sans Mono" });
const big_mono: dvui.Font = .find(.{ .family = "Vera Sans Mono", .weight = .bold, .size = dvui.Font.DefaultSize + 7 });
const brand_font: dvui.Font = .find(.{ .family = "Vera Sans", .weight = .bold, .size = dvui.Font.DefaultSize + 5 });
const heading_font: dvui.Font = .find(.{ .family = "Vera Sans", .weight = .bold, .size = dvui.Font.DefaultSize + 1 });

fn text(src: std.builtin.SourceLocation, id: usize, s: []const u8, color: dvui.Color, opts: dvui.Options) void {
    var o = opts;
    o.id_extra = id;
    o.color_text = .{ .color = color };
    o.padding = o.padding orelse .{ .x = 0, .y = 1, .w = 0, .h = 1 };
    dvui.labelNoFmt(src, s, .{}, o);
}

/// A fixed-width table cell; numbers right-aligned in the mono font.
fn cell(src: std.builtin.SourceLocation, id: usize, s: []const u8, w: f32, right: bool, color: dvui.Color) void {
    dvui.labelNoFmt(src, s, .{ .align_x = if (right) 1 else 0, .align_y = 0.5 }, .{
        .id_extra = id,
        .min_size_content = .{ .w = w },
        .max_size_content = .{ .w = w, .h = 1000 },
        .color_text = .{ .color = color },
        .font = if (right) mono else null,
        .padding = .{ .x = 4, .y = 3, .w = 4, .h = 3 },
        .gravity_y = 0.5,
    });
}

/// A line of `values` (oldest first) scaled from zero to its peak, the
/// newest point at the right edge, over a faint area. Area and line are one
/// triangle mesh, drawn in one call: the backend makes new buffers for
/// every draw call, and a path stroke's tessellated joins made WARP hold
/// about 10 MB more once the line had a minute of points.
fn sparkline(src: std.builtin.SourceLocation, id: usize, values: []const f32, slots: usize, color: dvui.Color, height: f32) void {
    var box = dvui.box(src, .{}, .{ .id_extra = id, .expand = .horizontal, .min_size_content = .{ .w = 60, .h = height } });
    defer box.deinit();
    const rs = box.data().contentRectScale();
    const r = rs.r;
    if (values.len < 2 or r.w < 4 or r.h < 4) return;
    var peak: f32 = 0;
    for (values) |v| {
        if (!std.math.isNan(v)) peak = @max(peak, v);
    }
    if (peak <= 0) peak = 1;
    peak *= 1.12;
    const step = r.w / @as(f32, @floatFromInt(@max(slots, 2) - 1));
    const x0 = r.x + r.w - step * @as(f32, @floatFromInt(values.len - 1));
    const base = r.y + r.h;
    const n: usize = values.len;
    // Per point: two area vertices (top, baseline) and two line vertices
    // (above and below the top); per segment: two area and two line
    // triangles.
    var tb = dvui.Triangles.Builder.init(arena(), n * 4, (n - 1) * 12) catch return;
    const fill: dvui.Color.PMA = .fromColor(color.opacity(0.14));
    const ink: dvui.Color.PMA = .fromColor(color);
    const half = 0.8 * rs.s;
    for (values, 0..) |v, i| {
        const x = x0 + step * @as(f32, @floatFromInt(i));
        const vv = if (std.math.isNan(v)) 0 else v;
        const y = base - r.h * (vv / peak);
        tb.appendVertex(.{ .pos = .{ .x = x, .y = y }, .col = fill });
        tb.appendVertex(.{ .pos = .{ .x = x, .y = base }, .col = fill });
        tb.appendVertex(.{ .pos = .{ .x = x, .y = y - half }, .col = ink });
        tb.appendVertex(.{ .pos = .{ .x = x, .y = y + half }, .col = ink });
    }
    for (0..n - 1) |i| {
        const a: dvui.Vertex.Index = @intCast(i * 4);
        tb.appendTriangles(&.{ a, a + 1, a + 4, a + 1, a + 5, a + 4 });
        tb.appendTriangles(&.{ a + 2, a + 3, a + 6, a + 3, a + 7, a + 6 });
    }
    dvui.renderTriangles(tb.build_unowned(), null) catch {};
}

/// A horizontal fill bar for a fraction 0..1.
fn meter(src: std.builtin.SourceLocation, id: usize, frac: f64, color: dvui.Color, in_row: bool) void {
    var box = dvui.box(src, .{}, .{ .id_extra = id, .expand = .horizontal, .min_size_content = .{ .w = 40, .h = 6 }, .margin = .{ .x = 0, .y = 3, .w = 0, .h = 3 }, .gravity_y = if (in_row) 0.5 else null });
    defer box.deinit();
    const rs = box.data().contentRectScale();
    const r = rs.r;
    const corner: dvui.CornerRect.Physical = .all(3 * rs.s);
    r.fill(corner, .{ .color = .{ .color = th.line } });
    const f: f32 = @floatCast(std.math.clamp(frac, 0, 1));
    if (f > 0) {
        const done: dvui.Rect.Physical = .{ .x = r.x, .y = r.y, .w = @max(r.w * f, 3 * rs.s), .h = r.h };
        done.fill(corner, .{ .color = .{ .color = color } });
    }
}

fn panel(src: std.builtin.SourceLocation, id: usize, opts: dvui.Options) *dvui.BoxWidget {
    var o = opts;
    o.id_extra = id;
    o.background = true;
    o.color_fill = .{ .color = th.card };
    o.color_border = .{ .color = th.line };
    o.border = o.border orelse .all(1);
    o.corners = o.corners orelse .all(8);
    o.padding = o.padding orelse .all(10);
    o.margin = o.margin orelse .all(5);
    return dvui.box(src, .{}, o);
}

fn heading(src: std.builtin.SourceLocation, id: usize, s: []const u8) void {
    dvui.labelNoFmt(src, s, .{}, .{
        .id_extra = id,
        .color_text = .{ .color = th.lime },
        .font = heading_font,
        .padding = .{ .x = 0, .y = 0, .w = 0, .h = 6 },
    });
}

// ------------------------------------------------------------ the UI

fn ui() void {
    var root = dvui.box(@src(), .{}, .{ .expand = .both, .background = true, .color_fill = .{ .color = th.bg } });
    defer root.deinit();
    header();
    var scroll = dvui.scrollArea(@src(), .{ .horizontal = .auto }, .{ .expand = .both, .background = false });
    defer scroll.deinit();
    var col = dvui.box(@src(), .{}, .{ .expand = .horizontal, .padding = .{ .x = 8, .y = 2, .w = 8, .h = 8 } });
    defer col.deinit();
    statusLine();
    cards();
    processTable();
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        defer row.deinit();
        systemPanel();
        explorerPanel();
        topPanel();
    }
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        defer row.deinit();
        framesPanel();
        budgetsPanel();
    }
}

const target_entry = struct {
    var buf: [128]u8 = @splat(0);
};
const trace_entry = struct {
    var buf: [260]u8 = @splat(0);
};

fn header() void {
    var bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = th.panel },
        .border = .{ .x = 0, .y = 0, .w = 0, .h = 1 },
        .color_border = .{ .color = th.line },
        .padding = .{ .x = 14, .y = 10, .w = 14, .h = 10 },
    });
    defer bar.deinit();

    {
        var brand = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_y = 0.5, .margin = .{ .x = 0, .y = 0, .w = 18, .h = 0 } });
        defer brand.deinit();
        dvui.labelNoFmt(@src(), "exepert", .{}, .{ .font = brand_font, .color_text = .{ .color = th.text }, .gravity_y = 0.5, .padding = .all(0) });
        dvui.labelNoFmt(@src(), "-vitals", .{}, .{ .font = brand_font, .color_text = .{ .color = th.lime }, .gravity_y = 0.5, .padding = .all(0) });
        dvui.labelNoFmt(@src(), print("  v{s}", .{core.version}), .{}, .{ .color_text = .{ .color = th.faint }, .gravity_y = 0.5 });
    }

    var te = dvui.textEntry(@src(), .{ .text = .{ .buffer = &target_entry.buf }, .placeholder = "app name (exepert-desktop.exe) or PID" }, .{
        .min_size_content = .{ .w = 300 },
        .gravity_y = 0.5,
        .font = mono,
    });
    if (st.set_entry_text) {
        st.set_entry_text = false;
        te.textSet(st.targetString(), false);
    }
    const enter = te.enter_pressed;
    const typed = te.getText();
    te.deinit();

    if (dvui.button(@src(), "Watch", .{}, .{ .gravity_y = 0.5, .style = .highlight, .margin = .{ .x = 6, .y = 0, .w = 0, .h = 0 } }) or enter) {
        watch(typed);
    }
    if (dvui.button(@src(), if (st.picking) "Click a window..." else "Pick window", .{}, .{ .gravity_y = 0.5, .margin = .{ .x = 6, .y = 0, .w = 0, .h = 0 } })) {
        if (st.picking) {
            stopPick();
            st.setMessage(false, "Pick cancelled.", .{});
        } else startPick();
    }
    if (dvui.button(@src(), if (st.paused) "Resume" else "Pause", .{}, .{ .gravity_y = 0.5, .margin = .{ .x = 6, .y = 0, .w = 0, .h = 0 } })) {
        st.paused = !st.paused;
        st.next_sample_ns = 0;
    }
    if (dvui.button(@src(), "Export JSON", .{}, .{ .gravity_y = 0.5, .margin = .{ .x = 6, .y = 0, .w = 0, .h = 0 } })) {
        st.export_requested = true;
        st.dirty = true;
    }
    var gpu_on = st.gpu;
    if (dvui.checkbox(@src(), &gpu_on, "GPU", .{ .gravity_y = 0.5, .margin = .{ .x = 10, .y = 0, .w = 0, .h = 0 } })) {
        st.gpu = gpu_on;
        st.sampler.setGpu(gpu_on);
    }

    const live = if (st.paused) "paused" else print("sampling at {d:.0} Hz", .{1e9 / @as(f64, @floatFromInt(st.interval_ns))});
    dvui.labelNoFmt(@src(), live, .{}, .{ .gravity_x = 1, .gravity_y = 0.5, .color_text = .{ .color = if (st.paused) th.amber else th.lime }, .font = mono });
}

fn statusLine() void {
    var line = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .padding = .{ .x = 6, .y = 6, .w = 6, .h = 2 } });
    defer line.deinit();
    if (!st.has_snap) {
        text(@src(), 0, if (st.target_len == 0) "Type an app name or PID and press Watch, or pick a window." else "Sampling...", th.dim, .{});
    } else if (st.target_len == 0) {
        text(@src(), 1, "No target: showing the system and this monitor. Type an app name or PID, or pick a window.", th.dim, .{});
    } else if (!st.snap.target_found) {
        text(@src(), 2, print("{s} is not running.", .{st.targetString()}), th.amber, .{});
    } else {
        text(@src(), 3, print("Watching {s}: {d} processes in the tree.", .{ st.targetString(), st.snap.totals.procs }), th.text, .{});
    }
    if (st.message_len > 0) {
        text(@src(), 4, print("   {s}", .{st.message[0..st.message_len]}), if (st.message_ok) th.lime else th.amber, .{});
        if (st.last_export_len > 0 and st.message_ok and std.mem.startsWith(u8, st.message[0..st.message_len], "Exported")) {
            if (dvui.button(@src(), "Copy path", .{}, .{ .margin = .{ .x = 8, .y = 0, .w = 0, .h = 0 }, .padding = .{ .x = 6, .y = 2, .w = 6, .h = 2 } })) {
                dvui.clipboardTextSet(st.last_export[0..st.last_export_len]);
            }
        }
    }
}

const TreeGet = *const fn (*const hist.Point) f64;

fn card(id: usize, title: []const u8, value: []const u8, sub: []const u8, color: dvui.Color, comptime get: fn (*const hist.Point) f64) void {
    var c = panel(@src(), id, .{ .expand = .horizontal, .min_size_content = .{ .w = 120 } });
    defer c.deinit();
    text(@src(), id, title, th.dim, .{});
    dvui.labelNoFmt(@src(), value, .{}, .{ .id_extra = id, .color_text = .{ .color = color }, .font = big_mono, .padding = .{ .x = 0, .y = 2, .w = 0, .h = 0 } });
    text(@src(), id, sub, th.faint, .{});
    var buf: [120]f32 = undefined;
    const values = st.history.tail(&buf, get);
    sparkline(@src(), id, values, buf.len, color, 34);
}

const card_get = struct {
    fn cpu(p: *const hist.Point) f64 {
        return p.totals.cpu_pct;
    }
    fn pws(p: *const hist.Point) f64 {
        return @floatFromInt(p.totals.private_ws);
    }
    fn commit(p: *const hist.Point) f64 {
        return @floatFromInt(p.totals.commit);
    }
    fn gpumem(p: *const hist.Point) f64 {
        return @floatFromInt(p.totals.gpu_dedicated + p.totals.gpu_shared);
    }
    fn gpupct(p: *const hist.Point) f64 {
        return p.totals.gpu_pct;
    }
    fn wake(p: *const hist.Point) f64 {
        return p.totals.wakeups_per_s;
    }
    fn explorer(p: *const hist.Point) f64 {
        return @floatFromInt(p.explorer_commit);
    }
};

fn cards() void {
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
    defer row.deinit();
    const t = st.snap.totals;
    card(1, "CPU", pct(t.cpu_pct), print("{d} logical CPUs", .{st.snap.system.cpus}), th.lime, card_get.cpu);
    card(2, "PRIVATE WORKING SET", bytes(t.private_ws), print("WS {s}", .{bytes(t.ws)}), th.lime, card_get.pws);
    card(3, "COMMIT", bytes(t.commit), print("{d} thr, {d} handles", .{ t.threads, t.handles }), th.lime, card_get.commit);
    card(4, "GPU MEMORY", if (t.gpu_available) bytes(t.gpu_dedicated + t.gpu_shared) else "-", if (t.gpu_available) print("{s} ded + {s} shr", .{ bytes(t.gpu_dedicated), bytes(t.gpu_shared) }) else "counters off", th.cyan, card_get.gpumem);
    card(5, "GPU ENGINE", if (t.gpu_available) pct(t.gpu_pct) else "-", "busiest engine", th.cyan, card_get.gpupct);
    card(6, "WAKE-UPS / S", rate(t.wakeups_per_s), print("faults {s}/s", .{rate(t.faults_per_s)}), th.magenta, card_get.wake);
}

const Col = struct { title: []const u8, w: f32 };
const cols = [_]Col{
    .{ .title = "PROCESS", .w = 290 },
    .{ .title = "PID", .w = 54 },
    .{ .title = "CPU", .w = 50 },
    .{ .title = "PRIV WS", .w = 70 },
    .{ .title = "WS", .w = 70 },
    .{ .title = "COMMIT", .w = 70 },
    .{ .title = "THR", .w = 38 },
    .{ .title = "HANDLES", .w = 60 },
    .{ .title = "FAULTS/S", .w = 64 },
    .{ .title = "READ/S", .w = 74 },
    .{ .title = "WRITE/S", .w = 74 },
    .{ .title = "WAKE/S", .w = 58 },
    .{ .title = "GPU DED", .w = 68 },
    .{ .title = "GPU SHR", .w = 68 },
    .{ .title = "GPU", .w = 46 },
};

fn rowCells(id: usize, name: []const u8, kind: []const u8, depth: u8, r: *const model.Row, name_color: dvui.Color, show_pid: bool) void {
    {
        var nb = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = id, .min_size_content = .{ .w = cols[0].w }, .max_size_content = .{ .w = cols[0].w, .h = 1000 }, .gravity_y = 0.5 });
        defer nb.deinit();
        if (depth > 0) {
            _ = dvui.spacer(@src(), .{ .id_extra = id, .min_size_content = .{ .w = 14 * @as(f32, @floatFromInt(depth - 1)) } });
            connector(id);
        }
        text(@src(), id, name, name_color, .{ .padding = .{ .x = 4, .y = 3, .w = 6, .h = 3 }, .gravity_y = 0.5 });
        text(@src(), id, kind, th.dim, .{ .padding = .{ .x = 0, .y = 3, .w = 4, .h = 3 }, .gravity_y = 0.5 });
    }
    const c = th.text;
    cell(@src(), id, if (show_pid) print("{d}", .{r.pid}) else "", cols[1].w, true, th.dim);
    cell(@src(), id, pct(r.cpu_pct), cols[2].w, true, c);
    cell(@src(), id, bytes(r.private_ws), cols[3].w, true, th.lime);
    cell(@src(), id, bytes(r.ws), cols[4].w, true, c);
    cell(@src(), id, bytes(r.commit), cols[5].w, true, c);
    cell(@src(), id, print("{d}", .{r.threads}), cols[6].w, true, c);
    cell(@src(), id, print("{d}", .{r.handles}), cols[7].w, true, c);
    cell(@src(), id, rate(r.faults_per_s), cols[8].w, true, c);
    cell(@src(), id, bps(r.io_read_bps), cols[9].w, true, c);
    cell(@src(), id, bps(r.io_write_bps), cols[10].w, true, c);
    cell(@src(), id, rate(r.wakeups_per_s), cols[11].w, true, th.magenta);
    cell(@src(), id, optBytes(r.gpu_dedicated), cols[12].w, true, th.cyan);
    cell(@src(), id, optBytes(r.gpu_shared), cols[13].w, true, c);
    cell(@src(), id, optPct(r.gpu_pct), cols[14].w, true, c);
}

/// The corner of a tree line: down from the parent, then right.
fn connector(id: usize) void {
    var box = dvui.box(@src(), .{}, .{ .id_extra = id, .min_size_content = .{ .w = 14, .h = 16 }, .expand = .vertical });
    defer box.deinit();
    const rs = box.data().contentRectScale();
    const r = rs.r;
    var path: dvui.Path.Builder = .init(arena());
    defer path.deinit();
    const x = r.x + r.w * 0.45;
    const y = r.y + r.h * 0.5;
    path.addPoint(.{ .x = x, .y = r.y });
    path.addPoint(.{ .x = x, .y = y });
    path.addPoint(.{ .x = r.x + r.w, .y = y });
    dvui.Path.stroke(&.{path.build()}, .{ .thickness = 1.0 * rs.s, .color = .{ .color = th.faint } });
}

/// A small filled circle: lime when a budget is met, red when not.
fn statusDot(id: usize, ok: bool) void {
    var box = dvui.box(@src(), .{}, .{ .id_extra = id, .min_size_content = .{ .w = 16, .h = 14 }, .gravity_y = 0.5 });
    defer box.deinit();
    const rs = box.data().contentRectScale();
    const r = rs.r;
    const d = @min(r.w, r.h) * 0.5;
    const dot: dvui.Rect.Physical = .{ .x = r.x + (r.w - d) / 2, .y = r.y + (r.h - d) / 2, .w = d, .h = d };
    dot.fill(.all(d / 2), .{ .color = .{ .color = if (ok) th.lime else th.red } });
}

fn rowFromTotals(t: *const model.Totals) model.Row {
    return .{
        .cpu_pct = t.cpu_pct,
        .private_ws = t.private_ws,
        .ws = t.ws,
        .commit = t.commit,
        .threads = t.threads,
        .handles = t.handles,
        .faults_per_s = t.faults_per_s,
        .io_read_bps = t.io_read_bps,
        .io_write_bps = t.io_write_bps,
        .wakeups_per_s = t.wakeups_per_s,
        .gpu_dedicated = if (t.gpu_available) t.gpu_dedicated else null,
        .gpu_shared = if (t.gpu_available) t.gpu_shared else null,
        .gpu_pct = if (t.gpu_available) t.gpu_pct else null,
    };
}

const Group = struct { parent: u32, kind: core.tree.Kind, first: usize, count: u32, sum: model.Totals };

fn isLeaf(rows: []const model.Row, i: usize) bool {
    return i + 1 >= rows.len or rows[i + 1].depth <= rows[i].depth;
}

fn processTable() void {
    var p = panel(@src(), 0, .{ .expand = .horizontal, .padding = .{ .x = 6, .y = 8, .w = 6, .h = 8 } });
    defer p.deinit();
    {
        var top = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .padding = .{ .x = 4, .y = 0, .w = 4, .h = 4 } });
        defer top.deinit();
        heading(@src(), 0, "PROCESS TREE");
        _ = dvui.checkbox(@src(), &st.group_helpers, "Fold same-kind helpers", .{ .gravity_x = 1, .gravity_y = 0.5 });
    }
    {
        var hdr = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .border = .{ .x = 0, .y = 0, .w = 0, .h = 1 }, .color_border = .{ .color = th.line } });
        defer hdr.deinit();
        for (cols, 0..) |c, i| cell(@src(), i, c.title, c.w, i > 0, th.dim);
    }
    if (!st.has_snap) return;
    const rows = st.snap.rows.items;
    // Leaf children of one parent with the same kind fold into one row when
    // there are three or more (33 WebView2 renderers read as one line).
    var groups: std.ArrayList(Group) = .empty;
    const member = arena().alloc(i32, rows.len) catch return;
    @memset(member, -1);
    if (st.group_helpers) {
        for (rows, 0..) |*r, i| {
            if (r.depth == 0 or !isLeaf(rows, i)) continue;
            const g: usize = for (groups.items, 0..) |*gr, gi| {
                if (gr.parent == r.parent and gr.kind == r.kind) break gi;
            } else blk: {
                groups.append(arena(), .{ .parent = r.parent, .kind = r.kind, .first = i, .count = 0, .sum = .{} }) catch return;
                break :blk groups.items.len - 1;
            };
            groups.items[g].count += 1;
            groups.items[g].sum.add(r);
            member[i] = @intCast(g);
        }
        for (member) |*m| {
            if (m.* >= 0 and groups.items[@intCast(m.*)].count < 3) m.* = -1;
        }
    }
    var shown: usize = 0;
    for (rows, 0..) |*r, i| {
        if (member[i] >= 0) {
            const g = &groups.items[@intCast(member[i])];
            if (g.first != i) continue;
            var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = i, .expand = .horizontal, .background = shown % 2 == 1, .color_fill = .{ .color = th.row_alt } });
            defer row.deinit();
            const agg = rowFromTotals(&g.sum);
            rowCells(i, print("{s} \xc3\x97{d}", .{ r.name.get(), g.count }), print("{s}s", .{r.kind.short()}), r.depth, &agg, th.text, false);
        } else {
            var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = i, .expand = .horizontal, .background = shown % 2 == 1, .color_fill = .{ .color = th.row_alt } });
            defer row.deinit();
            rowCells(i, r.name.get(), if (r.depth == 0) r.kind.label() else r.kind.short(), r.depth, r, th.text, true);
        }
        shown += 1;
    }
    if (rows.len > 0) {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .border = .{ .x = 0, .y = 1, .w = 0, .h = 0 }, .color_border = .{ .color = th.line } });
        defer row.deinit();
        const total = rowFromTotals(&st.snap.totals);
        rowCells(0, "total", print("{d} processes", .{st.snap.totals.procs}), 0, &total, th.lime, false);
    }
    // The monitor's own row.
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .background = true, .color_fill = .{ .color = .fromHex("#10160a") }, .margin = .{ .x = 0, .y = 6, .w = 0, .h = 0 }, .corners = .all(4) });
    defer row.deinit();
    rowCells(0, "exepert-vitals", "this monitor", 0, &st.snap.self_row, th.lime, true);
}

fn kv(id: usize, k: []const u8, v: []const u8, vc: dvui.Color) void {
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = id, .expand = .horizontal });
    defer row.deinit();
    text(@src(), id, k, th.dim, .{ .min_size_content = .{ .w = 110 } });
    text(@src(), id, v, vc, .{ .font = mono });
}

fn systemPanel() void {
    var p = panel(@src(), 1, .{ .expand = .horizontal, .min_size_content = .{ .w = 300 } });
    defer p.deinit();
    heading(@src(), 0, "SYSTEM");
    const s = &st.snap.system;
    const frac = if (s.commit_limit > 0) @as(f64, @floatFromInt(s.commit_total)) / @as(f64, @floatFromInt(s.commit_limit)) else 0;
    kv(1, "Commit charge", print("{s} of {s} ({d:.0}%)", .{ bytes(s.commit_total), bytes(s.commit_limit), frac * 100 }), if (frac > 0.85) th.red else th.text);
    meter(@src(), 1, frac, if (frac > 0.85) th.red else th.lime, false);
    kv(2, "Page file", print("{s} ({s} in use)", .{ bytes(s.pagefile_total), bytes(s.pagefile_in_use) }), th.text);
    kv(3, "RAM available", print("{s} of {s}", .{ bytes(s.phys_available), bytes(s.phys_total) }), th.text);
    kv(4, "Processes", print("{d}  ({d} threads, {d} handles)", .{ s.process_count, s.thread_count, s.handle_count }), th.text);
    _ = dvui.spacer(@src(), .{ .min_size_content = .{ .h = 6 } });
    text(@src(), 5, "FREE SPACE (fixed drives, read every 10 s)", th.dim, .{});
    for (st.snap.driveSlice(), 0..) |d, i| {
        const used = if (d.total > 0) 1.0 - @as(f64, @floatFromInt(d.free)) / @as(f64, @floatFromInt(d.total)) else 0;
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = i, .expand = .horizontal });
        defer row.deinit();
        text(@src(), i, print("{c}:", .{d.letter}), th.text, .{ .min_size_content = .{ .w = 26 }, .font = mono });
        text(@src(), i, print("{s} free of {s}", .{ bytes(d.free), bytes(d.total) }), th.text, .{ .min_size_content = .{ .w = 170 }, .font = mono });
        meter(@src(), i, used, if (used > 0.92) th.red else th.lime_dim, true);
    }
}

fn explorerPanel() void {
    var p = panel(@src(), 2, .{ .expand = .horizontal, .min_size_content = .{ .w = 280 } });
    defer p.deinit();
    heading(@src(), 0, "EXPLORER LEAK WATCH");
    const e = &st.snap.explorer;
    if (e.pid == 0) {
        text(@src(), 1, "explorer.exe is not running.", th.dim, .{});
        return;
    }
    kv(1, "explorer.exe", print("pid {d}", .{e.pid}), th.text);
    kv(2, "Private bytes", bytes(e.commit), th.text);
    if (e.mb_per_min) |rate_raw| {
        // No "-0.0" for a flat line.
        const r = if (@abs(rate_raw) < 0.05) 0 else rate_raw;
        const color = if (e.flagged) th.red else th.lime;
        dvui.labelNoFmt(@src(), print("{s}{d:.1} MB/min", .{ if (r >= 0) "+" else "", r }), .{}, .{ .color_text = .{ .color = color }, .font = big_mono });
        text(@src(), 3, if (e.flagged) print("LEAKING: over {d:.0} MB/min ({d:.1} min of samples)", .{ model.leak_threshold_mb_per_min, e.window_s / 60 }) else print("under {d:.0} MB/min ({d:.1} min of samples)", .{ model.leak_threshold_mb_per_min, e.window_s / 60 }), if (e.flagged) th.red else th.dim, .{});
    } else {
        text(@src(), 4, "Measuring: the rate needs a minute of samples.", th.dim, .{});
    }
    var buf: [600]f32 = undefined;
    const values = st.history.tail(&buf, card_get.explorer);
    // Scaled from its own minimum, so a slow climb shows.
    var lo: f32 = std.math.floatMax(f32);
    for (values) |v| lo = @min(lo, v);
    for (values) |*v| v.* = v.* - lo * 0.995;
    sparkline(@src(), 0, values, buf.len, if (e.flagged) th.red else th.amber, 44);
}

fn topPanel() void {
    var p = panel(@src(), 3, .{ .expand = .horizontal, .min_size_content = .{ .w = 300 } });
    defer p.deinit();
    heading(@src(), 0, "TOP 10 BY PRIVATE MEMORY");
    const top = st.snap.topSlice();
    if (top.len == 0) return;
    const peak: f64 = @floatFromInt(@max(top[0].commit, 1));
    for (top, 0..) |t, i| {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = i, .expand = .horizontal });
        defer row.deinit();
        text(@src(), i, t.name.get(), th.text, .{ .min_size_content = .{ .w = 170 }, .max_size_content = .{ .w = 170, .h = 100 } });
        text(@src(), i, bytes(t.commit), th.lime, .{ .min_size_content = .{ .w = 70 }, .font = mono });
        meter(@src(), i, @as(f64, @floatFromInt(t.commit)) / peak, th.lime_dim, true);
    }
}

fn framesPanel() void {
    var p = panel(@src(), 4, .{ .expand = .horizontal, .min_size_content = .{ .w = 420 } });
    defer p.deinit();
    heading(@src(), 0, "APP FRAMES");
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        defer row.deinit();
        text(@src(), 0, "GPUI trace", th.dim, .{ .gravity_y = 0.5, .min_size_content = .{ .w = 80 } });
        var te = dvui.textEntry(@src(), .{ .text = .{ .buffer = &trace_entry.buf }, .placeholder = "EXEPERT_FRAME_TRACE log (the GPUI build's stderr)" }, .{ .expand = .horizontal, .font = mono, .gravity_y = 0.5 });
        if (st.set_trace_text) {
            st.set_trace_text = false;
            te.textSet(st.trace_text[0..st.trace_len], false);
        }
        const enter = te.enter_pressed;
        const typed = te.getText();
        te.deinit();
        if (dvui.button(@src(), "Follow", .{}, .{ .gravity_y = 0.5, .margin = .{ .x = 6, .y = 0, .w = 0, .h = 0 } }) or enter) {
            const t = std.mem.trim(u8, typed, " \t\"");
            st.trace_len = @min(t.len, st.trace_text.len);
            @memcpy(st.trace_text[0..st.trace_len], t[0..st.trace_len]);
            st.sampler.setFrameTracePath(if (t.len > 0) t else null) catch {};
            st.setMessage(true, "{s}", .{if (t.len > 0) "Following the frame trace." else "Frame trace off."});
        }
    }
    if (st.snap.frames) |*f| {
        kv(1, "UI thread", if (f.ui_thread_pct) |u| pct(u) else "?", th.text);
        for (f.slice(), 0..) |*w, i| {
            kv(10 + i, w.label(), print("{d:.0}/s  mean {d:.2}  p95 {d:.2}  max {d:.2} ms", .{ w.draws_per_s, w.mean_ms, w.p95_ms, w.max_ms }), if (w.p95_ms > 16.7) th.amber else th.lime);
        }
        if (f.window_count == 0) text(@src(), 2, "No frames in the last report (idle).", th.dim, .{});
    } else if (st.trace_len > 0) {
        text(@src(), 3, "Waiting for a frame-trace line (EXEPERT_FRAME_TRACE=1 prints one every 2 s).", th.dim, .{});
    } else {
        text(@src(), 4, "Run the GPUI build with EXEPERT_FRAME_TRACE=1, its stderr in a file, and follow that file here.", th.dim, .{});
    }
    kv(5, "Rune inspector", "not connected (stub until the pipe format is fixed)", th.faint);
}

fn budgetsPanel() void {
    var p = panel(@src(), 5, .{ .expand = .horizontal, .min_size_content = .{ .w = 360 } });
    defer p.deinit();
    heading(@src(), 0, "THIS MONITOR'S BUDGETS");
    const me = &st.snap.self_row;
    const exe_ok = st.exe_bytes > 0 and st.exe_bytes < core.report.Budgets.exe_bytes;
    budget(1, "exe size", bytes(st.exe_bytes), "< 2 MB", exe_ok);
    budget(2, "private bytes", print("{s} (private WS {s})", .{ bytes(me.commit), bytes(me.private_ws) }), "< 15 MB idle", me.commit < core.report.Budgets.idle_private_bytes);
    const dt = st.snap.dt_s;
    budget(3, "sampling", if (dt > 0) print("every {d:.2} s, {d:.1} ms each", .{ dt, st.snap.sample_ms }) else "starting", "1 Hz", dt == 0 or @abs(dt - 1.0) < 0.1);
    const now = W.nowNs();
    var recent: usize = 0;
    for (st.draw_times) |t| {
        if (t != 0 and now - t < 10 * std.time.ns_per_s) recent += 1;
    }
    budget(4, "redraws", print("{d}{s} in the last 10 s, last took {d:.1} ms", .{ recent, if (recent == st.draw_times.len) "+" else "", st.last_frame_ms }), "on change only", true);
    if (st.min_report) |m| {
        budget(5, "minimised", print("{d} wake-ups in {d:.0} s (restore included)", .{ m.switches, m.seconds }), "0", m.switches <= 3);
    } else {
        budget(5, "minimised", "minimise the window to measure", "0", true);
    }
    budget(6, "wake-ups now", print("{s}/s", .{rate(me.wakeups_per_s)}), "", true);
    budget(7, "renderer", if (st.renderer == .warp) "WARP (software, no GPU driver loaded)" else "hardware (the GPU's D3D11 driver)", "", true);
}

fn budget(id: usize, k: []const u8, v: []const u8, target: []const u8, ok: bool) void {
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = id, .expand = .horizontal });
    defer row.deinit();
    statusDot(id, ok);
    text(@src(), id, k, th.dim, .{ .min_size_content = .{ .w = 100 } });
    text(@src(), id, v, th.text, .{ .font = mono });
    if (target.len > 0) text(@src(), id, print("  target {s}", .{target}), th.faint, .{});
}
