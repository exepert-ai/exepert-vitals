//! The window: dvui on its native DX11 backend, drawn only when something
//! changed (input, a new sample, an animation), and asleep while minimised.
//! Surfaces have depth (depth.zig) in the theme chosen in Settings (Ctrl+,).

const std = @import("std");
const dvui = @import("dvui");
const Backend = @import("backend");
const win32 = Backend.win32;
const core = @import("core");
const th = @import("theme.zig");
const depth = @import("depth.zig");

const W = core.win;
const model = core.model;
const hist = core.history;
const fmtx = core.fmt;
const cli = core.cli;
const palette = core.palette;
const settings = core.settings;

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
extern "user32" fn GetKeyState(vk: i32) callconv(.winapi) i16;
const VK_CONTROL: i32 = 0x11;
const VK_OEM_COMMA: usize = 0xBC;
// Windows' own light/dark choice for apps, read only.
extern "advapi32" fn RegGetValueW(hkey: usize, sub: [*:0]const u16, value: [*:0]const u16, flags: u32, kind: ?*u32, data: ?*anyopaque, size: ?*u32) callconv(.winapi) i32;
const HKEY_CURRENT_USER: usize = 0x80000001;
const RRF_RT_REG_DWORD: u32 = 0x10;

const Section = enum { appearance, sampling, alerts, window, about };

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

    // Settings (settings.zig), saved half a second after the last change.
    cfg: settings.Settings = .{},
    cfg_path: [1100]u8 = undefined,
    cfg_path_len: usize = 0,
    cfg_changed_ns: u64 = 0,
    /// Given on the command line: these win over the saved settings.
    cli_interval: bool = false,
    cli_gpu: bool = false,
    cli_renderer: bool = false,
    system_light: bool = false,
    check_system_theme: bool = false,
    settings_open: bool = false,
    section: Section = .appearance,
    /// What the window last drew with: theme, mode and depth.
    applied: struct { index: usize, dark: bool, depth: palette.Depth } = .{ .index = std.math.maxInt(usize), .dark = true, .depth = .tactile },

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

    fn cfgPath(self: *const State) ?[]const u8 {
        return if (self.cfg_path_len > 0) self.cfg_path[0..self.cfg_path_len] else null;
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
        .cli_interval = a.interval_set,
        .cli_gpu = a.gpu_set,
        .cli_renderer = a.renderer_set,
    };
    defer st.sampler.deinit();
    defer st.history.deinit();
    defer st.snap.deinit(gpa);

    loadSettings();
    // The command line wins for this run; the saved settings give the rest.
    if (!a.interval_set) st.interval_ns = @as(u64, st.cfg.interval_ms) * std.time.ns_per_ms;
    if (!a.gpu_set) {
        st.gpu = st.cfg.gpu;
        st.sampler.setGpu(st.gpu);
    }
    st.renderer = if (a.renderer_set) a.renderer else st.cfg.renderer;
    st.group_helpers = st.cfg.fold_helpers;
    st.sampler.leak_threshold_mb_per_min = st.cfg.leak_mb_per_min;
    st.system_light = systemPrefersLight();
    applyTheme();

    st.sampler.setTarget(a.target);
    st.setTargetString(a.target_text);
    if (a.frame_trace) |p| {
        st.trace_len = @min(p.len, st.trace_text.len);
        @memcpy(st.trace_text[0..st.trace_len], p[0..st.trace_len]);
    }

    try createWindow(st.renderer);
    updateTitle();

    loop();
    rememberWindow();
    if (st.cfg_changed_ns != 0 or st.cfg.remember_window) saveSettings();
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

// ------------------------------------------------------------ settings

fn loadSettings() void {
    st.cfg = .defaults();
    const appdata = core.sys.env(st.gpa, "APPDATA");
    const p = settings.path(&st.cfg_path, appdata) orelse return;
    st.cfg_path_len = p.len;
    st.cfg = settings.load(st.gpa, p);
}

fn saveSettings() void {
    st.cfg_changed_ns = 0;
    const p = st.cfgPath() orelse return;
    if (!settings.save(p, &st.cfg)) st.setMessage(false, "Could not save settings to {s}", .{p});
}

/// A setting changed: redraw now, save a moment later.
fn changed() void {
    st.cfg_changed_ns = W.nowNs();
    st.dirty = true;
}

fn wantDark() bool {
    return switch (st.cfg.mode) {
        .dark => true,
        .light => false,
        .system => !st.system_light,
    };
}

/// Switch palette and depth when the theme, mode or depth changed.
fn applyTheme() void {
    const want = .{ .index = st.cfg.themeIndex(), .dark = wantDark(), .depth = st.cfg.depth };
    if (want.index == st.applied.index and want.dark == st.applied.dark and want.depth == st.applied.depth) return;
    st.applied = .{ .index = want.index, .dark = want.dark, .depth = want.depth };
    th.apply(want.index, want.dark, want.depth);
    if (attached) {
        st.backend.getWindow().themeSet(th.dvuiTheme());
        titleBarColors();
    }
    st.dirty = true;
}

fn systemPrefersLight() bool {
    var v: u32 = 0;
    var size: u32 = @sizeOf(u32);
    const sub = std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize");
    const name = std.unicode.utf8ToUtf16LeStringLiteral("AppsUseLightTheme");
    if (RegGetValueW(HKEY_CURRENT_USER, sub, name, RRF_RT_REG_DWORD, null, &v, &size) != 0) return false;
    return v != 0;
}

fn titleBarColors() void {
    const dark: i32 = if (th.dark) 1 else 0;
    _ = win32.DwmSetWindowAttribute(st.hwnd, .USE_IMMERSIVE_DARK_MODE, &dark, 4);
    const caption: u32 = th.colorRef(th.base);
    const border: u32 = th.colorRef(th.accent_dim);
    const title_text: u32 = th.colorRef(th.text);
    _ = win32.DwmSetWindowAttribute(st.hwnd, .CAPTION_COLOR, &caption, 4);
    _ = win32.DwmSetWindowAttribute(st.hwnd, .BORDER_COLOR, &border, 4);
    _ = win32.DwmSetWindowAttribute(st.hwnd, .TEXT_COLOR, &title_text, 4);
}

fn applyTopmost() void {
    const after = if (st.cfg.always_on_top) win32.HWND_TOPMOST else win32.HWND_NOTOPMOST;
    _ = win32.SetWindowPos(st.hwnd, after, 0, 0, 0, 0, .{ .NOMOVE = 1, .NOSIZE = 1, .NOACTIVATE = 1 });
}

/// Keep the window's normal place and whether it was maximised.
fn rememberWindow() void {
    if (!attached or !st.cfg.remember_window) return;
    var wp = std.mem.zeroes(win32.WINDOWPLACEMENT);
    wp.length = @sizeOf(win32.WINDOWPLACEMENT);
    if (win32.GetWindowPlacement(st.hwnd, &wp) == 0) return;
    const r = wp.rcNormalPosition;
    const show: u32 = @bitCast(wp.showCmd);
    const next: settings.WindowRect = .{ .x = r.left, .y = r.top, .w = r.right - r.left, .h = r.bottom - r.top, .maximized = show == 3 };
    if (!std.meta.eql(st.cfg.window, @as(?settings.WindowRect, next))) {
        st.cfg.window = next;
        st.cfg_changed_ns = W.nowNs();
    }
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

    // The title bar in the theme's colours.
    titleBarColors();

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
        .window_init_opts = .{ .theme = th.dvuiTheme() },
    });
    attached = true;

    // Back where it was last time (Windows moves it on screen if needed).
    var shown = false;
    if (st.cfg.remember_window) {
        if (st.cfg.window) |w| {
            var wp = std.mem.zeroes(win32.WINDOWPLACEMENT);
            wp.length = @sizeOf(win32.WINDOWPLACEMENT);
            wp.showCmd = @bitCast(@as(u32, if (w.maximized) 3 else 1));
            wp.rcNormalPosition = .{ .left = w.x, .top = w.y, .right = w.x + w.w, .bottom = w.y + w.h };
            shown = win32.SetWindowPlacement(hwnd, &wp) != 0;
        }
    }
    if (!shown) _ = win32.ShowWindow(hwnd, .{ .SHOWNORMAL = 1 });
    if (st.cfg.always_on_top) applyTopmost();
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
        // Ctrl+, opens Settings. dvui's backend has no key code for the
        // comma key, so it is caught here before dvui sees it.
        win32.WM_KEYDOWN => {
            if (wparam == VK_OEM_COMMA and GetKeyState(VK_CONTROL) < 0) {
                st.settings_open = !st.settings_open;
                st.dirty = true;
                return 0;
            }
            st.dirty = true;
        },
        // Windows' light/dark choice may have changed.
        win32.WM_SETTINGCHANGE => {
            st.check_system_theme = true;
            st.dirty = true;
        },
        win32.WM_MOUSEMOVE, win32.WM_LBUTTONDOWN, win32.WM_LBUTTONUP, win32.WM_LBUTTONDBLCLK, win32.WM_RBUTTONDOWN, win32.WM_RBUTTONUP, win32.WM_MBUTTONDOWN, win32.WM_MBUTTONUP, win32.WM_MOUSEWHEEL, win32.WM_MOUSEHWHEEL, win32.WM_KEYUP, win32.WM_SYSKEYDOWN, win32.WM_SYSKEYUP, win32.WM_CHAR, win32.WM_SETFOCUS, win32.WM_KILLFOCUS, win32.WM_CLOSE, win32.WM_DPICHANGED, win32.WM_ACTIVATE, win32.WM_PAINT => st.dirty = true,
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

const save_delay_ns: u64 = 500 * std.time.ns_per_ms;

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
            if (st.cfg_changed_ns != 0) saveSettings();
            _ = WaitMessage();
            continue;
        }

        if (st.check_system_theme) {
            st.check_system_theme = false;
            const light = systemPrefersLight();
            if (light != st.system_light) {
                st.system_light = light;
                applyTheme();
            }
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

        // Settings are saved half a second after the last change.
        now = W.nowNs();
        if (st.cfg_changed_ns != 0 and now - st.cfg_changed_ns >= save_delay_ns) saveSettings();

        // Wait for input, the next sample, the next animation frame or the save.
        now = W.nowNs();
        var deadline = st.anim_deadline_ns;
        if (!st.paused) deadline = @min(deadline, st.next_sample_ns);
        if (st.picking) deadline = @min(deadline, st.pick_started_ns + 15 * std.time.ns_per_s);
        if (st.cfg_changed_ns != 0) deadline = @min(deadline, st.cfg_changed_ns + save_delay_ns);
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
    win.content_scale = st.cfg.text_scale;
    dvui.reduce_motion = st.cfg.reduce_motion;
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

/// Spacing, tighter in the compact density.
fn sp(v: f32) f32 {
    return if (st.cfg.density == .compact) @round(v * 0.62) else v;
}

const mono: dvui.Font = .find(.{ .family = "Vera Sans Mono" });
const big_mono: dvui.Font = .find(.{ .family = "Vera Sans Mono", .weight = .bold, .size = dvui.Font.DefaultSize + 7 });
const brand_font: dvui.Font = .find(.{ .family = "Vera Sans", .weight = .bold, .size = dvui.Font.DefaultSize + 5 });
const heading_font: dvui.Font = .find(.{ .family = "Vera Sans", .weight = .bold, .size = dvui.Font.DefaultSize + 1 });
const title_font: dvui.Font = .find(.{ .family = "Vera Sans", .weight = .bold, .size = dvui.Font.DefaultSize + 3 });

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
        .padding = .{ .x = 4, .y = sp(3), .w = 4, .h = sp(3) },
        .gravity_y = 0.5,
    });
}

/// A line of `values` (oldest first) scaled from zero to its peak, the
/// newest point at the right edge, over an area that fades out toward the
/// baseline, in a well pressed into the card. Area and line are one
/// triangle mesh, drawn in one call: the backend makes new buffers for
/// every draw call, and a path stroke's tessellated joins made WARP hold
/// about 10 MB more once the line had a minute of points.
fn sparkline(src: std.builtin.SourceLocation, id: usize, values: []const f32, slots: usize, color: dvui.Color, height: f32) void {
    var box = dvui.box(src, .{}, depth.inset(.{ .id_extra = id, .expand = .horizontal, .min_size_content = .{ .w = 60, .h = height }, .padding = .all(3), .margin = .{ .x = 0, .y = sp(5), .w = 0, .h = 0 } }));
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
    const fill_top: dvui.Color.PMA = .fromColor(color.opacity(@as(f32, if (th.dark) 0.34 else 0.26)));
    const fill_bottom: dvui.Color.PMA = .fromColor(color.opacity(0.02));
    const ink: dvui.Color.PMA = .fromColor(color);
    const half = 0.8 * rs.s;
    for (values, 0..) |v, i| {
        const x = x0 + step * @as(f32, @floatFromInt(i));
        const vv = if (std.math.isNan(v)) 0 else v;
        const y = base - r.h * (vv / peak);
        tb.appendVertex(.{ .pos = .{ .x = x, .y = y }, .col = fill_top });
        tb.appendVertex(.{ .pos = .{ .x = x, .y = base }, .col = fill_bottom });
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

/// A horizontal bar for a fraction 0..1: a raised fill in a pressed-in track.
fn meter(src: std.builtin.SourceLocation, id: usize, frac: f64, color: dvui.Color, in_row: bool) void {
    var box = dvui.box(src, .{}, .{ .id_extra = id, .expand = .horizontal, .min_size_content = .{ .w = 40, .h = 8 }, .margin = .{ .x = 0, .y = 3, .w = 0, .h = 3 }, .gravity_y = if (in_row) 0.5 else null });
    defer box.deinit();
    const rs = box.data().contentRectScale();
    const r = rs.r;
    if (r.empty()) return;
    depth.drawWell(r, rs.s, th.base, 4);
    const f: f32 = @floatCast(std.math.clamp(frac, 0, 1));
    if (f > 0) {
        const pad = 1 * rs.s;
        const done: dvui.Rect.Physical = .{ .x = r.x + pad, .y = r.y + pad, .w = @max((r.w - 2 * pad) * f, 5 * rs.s), .h = r.h - 2 * pad };
        depth.drawLifted(done, rs.s, color, 3, false);
    }
}

/// A raised card (`--v2-elevation-raised`), with room under it for its shadow.
fn panel(src: std.builtin.SourceLocation, id: usize, opts: dvui.Options) *dvui.BoxWidget {
    var o = depth.raised(opts);
    o.id_extra = id;
    o.padding = o.padding orelse .all(sp(11));
    o.margin = o.margin orelse .{ .x = sp(6), .y = sp(5), .w = sp(6), .h = sp(6) + th.params.offset };
    return dvui.box(src, .{}, o);
}

fn heading(src: std.builtin.SourceLocation, id: usize, s: []const u8) void {
    dvui.labelNoFmt(src, s, .{}, .{
        .id_extra = id,
        .color_text = .{ .color = th.accent },
        .font = heading_font,
        .padding = .{ .x = 0, .y = 0, .w = 0, .h = sp(7) },
    });
}

/// Draw the hover overlay over a table row under the mouse.
fn rowHover(row: *dvui.BoxWidget) void {
    const rs = row.data().borderRectScale();
    if (rs.r.contains(dvui.currentWindow().mouse_pt)) {
        rs.r.fill(.round(4 * rs.s), .{ .color = .{ .color = th.ink.opacity(th.p.hover) } });
    }
}

// ------------------------------------------------------------ the UI

fn ui() void {
    var root = dvui.box(@src(), .{}, .{ .expand = .both, .background = true, .color_fill = .{ .color = th.deep } });
    defer root.deinit();
    shortcuts();
    header();
    var scroll = dvui.scrollArea(@src(), .{ .horizontal = .auto }, .{ .expand = .both, .background = false });
    defer scroll.deinit();
    var col = dvui.box(@src(), .{}, .{ .expand = .horizontal, .padding = .{ .x = 10, .y = 4, .w = 10, .h = 10 } });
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
    if (st.settings_open) settingsDialog();
}

/// Escape closes Settings (Ctrl+, is caught in wndProc).
fn shortcuts() void {
    if (!st.settings_open) return;
    for (dvui.events()) |*e| {
        if (e.handled or e.evt != .key) continue;
        const k = e.evt.key;
        if (k.action == .down and k.code == .escape) {
            st.settings_open = false;
            e.handle(@src(), dvui.currentWindow().data());
        }
    }
}

const target_entry = struct {
    var buf: [128]u8 = @splat(0);
};
const trace_entry = struct {
    var buf: [260]u8 = @splat(0);
};
const search_entry = struct {
    var buf: [48]u8 = @splat(0);
};

fn header() void {
    var bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = depth.vgrad(th.base.lerp(.white, th.params.gradient * 0.5), th.base),
        .border = .{ .x = 0, .y = 0, .w = 0, .h = 1 },
        .color_border = .{ .color = th.line },
        .box_shadow = depth.shadow(th.params.offset * 0.7, th.params.fade, 0.8),
        .padding = .{ .x = 14, .y = sp(9), .w = 14, .h = sp(9) },
    });
    defer bar.deinit();

    {
        var brand = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_y = 0.5, .margin = .{ .x = 0, .y = 0, .w = 18, .h = 0 } });
        defer brand.deinit();
        dvui.labelNoFmt(@src(), "exepert", .{}, .{ .font = brand_font, .color_text = .{ .color = th.text }, .gravity_y = 0.5, .padding = .all(0) });
        dvui.labelNoFmt(@src(), "-vitals", .{}, .{ .font = brand_font, .color_text = .{ .color = th.accent }, .gravity_y = 0.5, .padding = .all(0) });
        dvui.labelNoFmt(@src(), print("  v{s}", .{core.version}), .{}, .{ .color_text = .{ .color = th.faint }, .gravity_y = 0.5 });
    }

    var te = dvui.textEntry(@src(), .{ .text = .{ .buffer = &target_entry.buf }, .placeholder = "app name (exepert-desktop.exe) or PID" }, depth.inset(.{
        .min_size_content = .{ .w = 300 },
        .gravity_y = 0.5,
        .font = mono,
        .padding = .{ .x = 8, .y = 5, .w = 8, .h = 5 },
    }));
    if (st.set_entry_text) {
        st.set_entry_text = false;
        te.textSet(st.targetString(), false);
    }
    const enter = te.enter_pressed;
    const typed = te.getText();
    te.deinit();

    const gap: dvui.Rect = .{ .x = 7, .y = 0, .w = 0, .h = 0 };
    if (depth.button(@src(), "Watch", .{ .kind = .accent }, .{ .gravity_y = 0.5, .margin = gap }) or enter) {
        watch(typed);
    }
    if (depth.button(@src(), if (st.picking) "Click a window..." else "Pick window", .{ .selected = st.picking }, .{ .gravity_y = 0.5, .margin = gap })) {
        if (st.picking) {
            stopPick();
            st.setMessage(false, "Pick cancelled.", .{});
        } else startPick();
    }
    if (depth.button(@src(), if (st.paused) "Resume" else "Pause", .{ .selected = st.paused }, .{ .gravity_y = 0.5, .margin = gap })) {
        st.paused = !st.paused;
        st.next_sample_ns = 0;
    }
    if (depth.button(@src(), "Export JSON", .{}, .{ .gravity_y = 0.5, .margin = gap })) {
        st.export_requested = true;
        st.dirty = true;
    }
    var gpu_on = st.gpu;
    if (depth.toggle(@src(), &gpu_on, "GPU", .{ .gravity_y = 0.5, .margin = .{ .x = 12, .y = 0, .w = 0, .h = 0 } })) setGpu(gpu_on);

    {
        var right = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_x = 1, .gravity_y = 0.5 });
        defer right.deinit();
        {
            var pill = dvui.box(@src(), .{ .dir = .horizontal }, depth.inset(.{ .gravity_y = 0.5, .padding = .{ .x = 9, .y = 4, .w = 11, .h = 4 }, .corners = .all(100) }));
            defer pill.deinit();
            liveDot(st.paused);
            const live = if (st.paused) "paused" else print("sampling at {d:.0} Hz", .{1e9 / @as(f64, @floatFromInt(st.interval_ns))});
            dvui.labelNoFmt(@src(), live, .{}, .{ .gravity_y = 0.5, .color_text = .{ .color = if (st.paused) th.warn else th.accent }, .font = mono, .padding = .all(0) });
        }
        if (depth.button(@src(), "Settings", .{ .icon = .{ .name = "cog", .tvg = dvui.entypo.cog } }, .{ .gravity_y = 0.5, .margin = .{ .x = 10, .y = 0, .w = 0, .h = 0 } })) {
            st.settings_open = true;
        }
    }
}

fn setGpu(on: bool) void {
    st.gpu = on;
    st.sampler.setGpu(on);
    if (!st.cli_gpu) {
        st.cfg.gpu = on;
        changed();
    }
}

/// The sampling light: a small lit dot, amber when paused.
fn liveDot(paused: bool) void {
    var box = dvui.box(@src(), .{}, .{ .min_size_content = .{ .w = 14, .h = 12 }, .gravity_y = 0.5 });
    defer box.deinit();
    const rs = box.data().contentRectScale();
    const r = rs.r;
    const d = @min(r.w, r.h) * 0.62;
    const dot: dvui.Rect.Physical = .{ .x = r.x + (r.w - d) / 2 - 2 * rs.s, .y = r.y + (r.h - d) / 2, .w = d, .h = d };
    const c = if (paused) th.warn else th.accent;
    // A soft glow under the dot, then the dot.
    dot.insetAll(-2.5 * rs.s).fill(.round(d), .{ .color = .{ .color = c.opacity(0.22) }, .fade = 3 * rs.s });
    depth.drawLifted(dot, rs.s, c, d / 2 / rs.s, false);
}

fn statusLine() void {
    var line = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .padding = .{ .x = 6, .y = sp(8), .w = 6, .h = sp(3) } });
    defer line.deinit();
    if (!st.has_snap) {
        text(@src(), 0, if (st.target_len == 0) "Type an app name or PID and press Watch, or pick a window." else "Sampling...", th.dim, .{});
    } else if (st.target_len == 0) {
        text(@src(), 1, "No target: showing the system and this monitor. Type an app name or PID, or pick a window.", th.dim, .{});
    } else if (!st.snap.target_found) {
        text(@src(), 2, print("{s} is not running.", .{st.targetString()}), th.warn, .{});
    } else {
        text(@src(), 3, print("Watching {s}: {d} processes in the tree.", .{ st.targetString(), st.snap.totals.procs }), th.text, .{});
    }
    if (st.message_len > 0) {
        text(@src(), 4, print("   {s}", .{st.message[0..st.message_len]}), if (st.message_ok) th.accent else th.warn, .{});
        if (st.last_export_len > 0 and st.message_ok and std.mem.startsWith(u8, st.message[0..st.message_len], "Exported")) {
            if (depth.button(@src(), "Copy path", .{ .kind = .ghost }, .{ .margin = .{ .x = 8, .y = 0, .w = 0, .h = 0 }, .padding = .{ .x = 8, .y = 2, .w = 8, .h = 2 } })) {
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
    sparkline(@src(), id, values, buf.len, color, if (st.cfg.density == .compact) 26 else 36);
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
    card(1, "CPU", pct(t.cpu_pct), print("{d} logical CPUs", .{st.snap.system.cpus}), th.accent, card_get.cpu);
    card(2, "PRIVATE WORKING SET", bytes(t.private_ws), print("WS {s}", .{bytes(t.ws)}), th.accent, card_get.pws);
    card(3, "COMMIT", bytes(t.commit), print("{d} thr, {d} handles", .{ t.threads, t.handles }), th.accent, card_get.commit);
    card(4, "GPU MEMORY", if (t.gpu_available) bytes(t.gpu_dedicated + t.gpu_shared) else "-", if (t.gpu_available) print("{s} ded + {s} shr", .{ bytes(t.gpu_dedicated), bytes(t.gpu_shared) }) else "counters off", th.gpu, card_get.gpumem);
    card(5, "GPU ENGINE", if (t.gpu_available) pct(t.gpu_pct) else "-", "busiest engine", th.gpu, card_get.gpupct);
    card(6, "WAKE-UPS / S", rate(t.wakeups_per_s), print("faults {s}/s", .{rate(t.faults_per_s)}), th.wake, card_get.wake);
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

fn rowCells(id: usize, name: []const u8, kind: []const u8, level: u8, r: *const model.Row, name_color: dvui.Color, show_pid: bool) void {
    {
        var nb = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = id, .min_size_content = .{ .w = cols[0].w }, .max_size_content = .{ .w = cols[0].w, .h = 1000 }, .gravity_y = 0.5 });
        defer nb.deinit();
        if (level > 0) {
            _ = dvui.spacer(@src(), .{ .id_extra = id, .min_size_content = .{ .w = 14 * @as(f32, @floatFromInt(level - 1)) } });
            connector(id);
        }
        text(@src(), id, name, name_color, .{ .padding = .{ .x = 4, .y = sp(3), .w = 6, .h = sp(3) }, .gravity_y = 0.5 });
        text(@src(), id, kind, th.dim, .{ .padding = .{ .x = 0, .y = sp(3), .w = 4, .h = sp(3) }, .gravity_y = 0.5 });
    }
    const c = th.text;
    cell(@src(), id, if (show_pid) print("{d}", .{r.pid}) else "", cols[1].w, true, th.dim);
    cell(@src(), id, pct(r.cpu_pct), cols[2].w, true, c);
    cell(@src(), id, bytes(r.private_ws), cols[3].w, true, th.accent);
    cell(@src(), id, bytes(r.ws), cols[4].w, true, c);
    cell(@src(), id, bytes(r.commit), cols[5].w, true, c);
    cell(@src(), id, print("{d}", .{r.threads}), cols[6].w, true, c);
    cell(@src(), id, print("{d}", .{r.handles}), cols[7].w, true, c);
    cell(@src(), id, rate(r.faults_per_s), cols[8].w, true, c);
    cell(@src(), id, bps(r.io_read_bps), cols[9].w, true, c);
    cell(@src(), id, bps(r.io_write_bps), cols[10].w, true, c);
    cell(@src(), id, rate(r.wakeups_per_s), cols[11].w, true, th.wake);
    cell(@src(), id, optBytes(r.gpu_dedicated), cols[12].w, true, th.gpu);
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

/// A small lit dot: the theme's success colour when a budget is met, its
/// danger colour when not.
fn statusDot(id: usize, ok: bool) void {
    var box = dvui.box(@src(), .{}, .{ .id_extra = id, .min_size_content = .{ .w = 16, .h = 14 }, .gravity_y = 0.5 });
    defer box.deinit();
    const rs = box.data().contentRectScale();
    const r = rs.r;
    const d = @min(r.w, r.h) * 0.55;
    const dot: dvui.Rect.Physical = .{ .x = r.x + (r.w - d) / 2, .y = r.y + (r.h - d) / 2, .w = d, .h = d };
    depth.drawLifted(dot, rs.s, if (ok) th.ok else th.danger, d / 2 / rs.s, true);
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
    var p = panel(@src(), 0, .{ .expand = .horizontal, .padding = .{ .x = 8, .y = sp(10), .w = 8, .h = sp(10) } });
    defer p.deinit();
    {
        var top = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .padding = .{ .x = 4, .y = 0, .w = 4, .h = 4 } });
        defer top.deinit();
        heading(@src(), 0, "PROCESS TREE");
        if (depth.toggle(@src(), &st.group_helpers, "Fold same-kind helpers", .{ .gravity_x = 1, .gravity_y = 0.5 })) {
            st.cfg.fold_helpers = st.group_helpers;
            changed();
        }
    }
    {
        var hdr = dvui.box(@src(), .{ .dir = .horizontal }, depth.inset(.{ .expand = .horizontal, .margin = .{ .x = 0, .y = 0, .w = 0, .h = 4 }, .padding = .all(0) }));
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
            var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = i, .expand = .horizontal, .background = shown % 2 == 1, .color_fill = .{ .color = th.zebra }, .corners = .all(4) });
            defer row.deinit();
            rowHover(row);
            const agg = rowFromTotals(&g.sum);
            rowCells(i, print("{s} \xc3\x97{d}", .{ r.name.get(), g.count }), print("{s}s", .{r.kind.short()}), r.depth, &agg, th.text, false);
        } else {
            var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = i, .expand = .horizontal, .background = shown % 2 == 1, .color_fill = .{ .color = th.zebra }, .corners = .all(4) });
            defer row.deinit();
            rowHover(row);
            rowCells(i, r.name.get(), if (r.depth == 0) r.kind.label() else r.kind.short(), r.depth, r, th.text, true);
        }
        shown += 1;
    }
    if (rows.len > 0) {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .border = .{ .x = 0, .y = 1, .w = 0, .h = 0 }, .color_border = .{ .color = th.line } });
        defer row.deinit();
        const total = rowFromTotals(&st.snap.totals);
        rowCells(0, "total", print("{d} processes", .{st.snap.totals.procs}), 0, &total, th.accent, false);
    }
    // The monitor's own row, on an accent-tinted strip.
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = depth.vgrad(th.accent.lerp(th.layer1, 0.84), th.accent.lerp(th.layer1, 0.91)),
        .border = .all(1),
        .color_border = .{ .color = th.accent_dim.opacity(0.45) },
        .margin = .{ .x = 0, .y = 6, .w = 0, .h = 0 },
        .corners = .all(6),
    });
    defer row.deinit();
    rowCells(0, "exepert-vitals", "this monitor", 0, &st.snap.self_row, th.accent, true);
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
    kv(1, "Commit charge", print("{s} of {s} ({d:.0}%)", .{ bytes(s.commit_total), bytes(s.commit_limit), frac * 100 }), if (frac > 0.85) th.danger else th.text);
    meter(@src(), 1, frac, if (frac > 0.85) th.danger else th.accent, false);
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
        text(@src(), i, print("{s} free of {s}", .{ bytes(d.free), bytes(d.total) }), th.text, .{ .min_size_content = .{ .w = 250 }, .font = mono });
        meter(@src(), i, used, if (used > 0.92) th.danger else th.accent_dim, true);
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
    const limit = st.cfg.leak_mb_per_min;
    if (e.mb_per_min) |rate_raw| {
        // No "-0.0" for a flat line.
        const r = if (@abs(rate_raw) < 0.05) 0 else rate_raw;
        const value = print("{s}{d:.1} MB/min", .{ if (r >= 0) "+" else "", r });
        if (e.flagged) {
            // An alert chip: a raised, danger-tinted key.
            var chip = dvui.box(@src(), .{ .dir = .horizontal }, depth.surface(.{ .margin = .{ .x = 0, .y = 4, .w = 0, .h = 4 + th.params.offset }, .padding = .{ .x = 10, .y = 3, .w = 12, .h = 3 } }, th.danger.lerp(th.layer1, 0.82), false));
            defer chip.deinit();
            dvui.labelNoFmt(@src(), value, .{}, .{ .color_text = .{ .color = th.danger }, .font = big_mono, .padding = .all(0) });
        } else {
            dvui.labelNoFmt(@src(), value, .{}, .{ .color_text = .{ .color = th.accent }, .font = big_mono });
        }
        text(@src(), 3, if (e.flagged) print("LEAKING: over {d:.1} MB/min ({d:.1} min of samples)", .{ limit, e.window_s / 60 }) else print("under {d:.1} MB/min ({d:.1} min of samples)", .{ limit, e.window_s / 60 }), if (e.flagged) th.danger else th.dim, .{});
    } else {
        text(@src(), 4, "Measuring: the rate needs a minute of samples.", th.dim, .{});
    }
    var buf: [600]f32 = undefined;
    const values = st.history.tail(&buf, card_get.explorer);
    // Scaled from its own minimum, so a slow climb shows.
    var lo: f32 = std.math.floatMax(f32);
    for (values) |v| lo = @min(lo, v);
    for (values) |*v| v.* = v.* - lo * 0.995;
    sparkline(@src(), 0, values, buf.len, if (e.flagged) th.danger else th.warn, 44);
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
        text(@src(), i, bytes(t.commit), th.accent, .{ .min_size_content = .{ .w = 70 }, .font = mono });
        meter(@src(), i, @as(f64, @floatFromInt(t.commit)) / peak, th.accent_dim, true);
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
        var te = dvui.textEntry(@src(), .{ .text = .{ .buffer = &trace_entry.buf }, .placeholder = "EXEPERT_FRAME_TRACE log (the GPUI build's stderr)" }, depth.inset(.{ .expand = .horizontal, .font = mono, .gravity_y = 0.5, .padding = .{ .x = 8, .y = 4, .w = 8, .h = 4 } }));
        if (st.set_trace_text) {
            st.set_trace_text = false;
            te.textSet(st.trace_text[0..st.trace_len], false);
        }
        const enter = te.enter_pressed;
        const typed = te.getText();
        te.deinit();
        if (depth.button(@src(), "Follow", .{}, .{ .gravity_y = 0.5, .margin = .{ .x = 7, .y = 0, .w = 0, .h = 0 } }) or enter) {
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
            kv(10 + i, w.label(), print("{d:.0}/s  mean {d:.2}  p95 {d:.2}  max {d:.2} ms", .{ w.draws_per_s, w.mean_ms, w.p95_ms, w.max_ms }), if (w.p95_ms > 16.7) th.warn else th.accent);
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
    const want_s = @as(f64, @floatFromInt(st.interval_ns)) / 1e9;
    budget(3, "sampling", if (dt > 0) print("every {d:.2} s, {d:.1} ms each", .{ dt, st.snap.sample_ms }) else "starting", print("every {d:.1} s", .{want_s}), dt == 0 or @abs(dt - want_s) < 0.1 * want_s);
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

// ------------------------------------------------------------ settings dialog

const sections = [_]struct { v: Section, label: []const u8 }{
    .{ .v = .appearance, .label = "Appearance" },
    .{ .v = .sampling, .label = "Sampling" },
    .{ .v = .alerts, .label = "Alerts" },
    .{ .v = .window, .label = "Window" },
    .{ .v = .about, .label = "About" },
};

fn settingsDialog() void {
    // A fixed size (not sized to its contents: the theme gallery would make
    // it taller than the window), centred, within the window.
    const wr = dvui.windowRect();
    var fw = dvui.floatingWindow(@src(), .{ .modal = true, .open_flag = &st.settings_open }, depth.floating(.{
        .rect = .{ .x = 0, .y = 0, .w = @min(880, wr.w - 32), .h = @min(620, wr.h - 32) },
        .min_size_content = .{ .w = 520, .h = 360 },
        .padding = .all(0),
    }));
    defer fw.deinit();
    fw.dragAreaSet(dvui.windowHeader(.{ .title = "Settings", .right_str = "Ctrl+,", .open_flag = &st.settings_open }));

    var body = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .both });
    {
        var rail = dvui.box(@src(), .{}, .{
            .expand = .vertical,
            .min_size_content = .{ .w = 168 },
            .background = true,
            .color_fill = .{ .color = th.base },
            .border = .{ .x = 0, .y = 1, .w = 1, .h = 0 },
            .color_border = .{ .color = th.line },
            .padding = .{ .x = 8, .y = 10, .w = 8, .h = 10 },
        });
        defer rail.deinit();
        for (sections, 0..) |s, i| {
            if (depth.button(@src(), s.label, .{ .kind = .ghost, .selected = st.section == s.v }, .{ .id_extra = i, .expand = .horizontal, .margin = .{ .x = 0, .y = 2, .w = 0, .h = 2 }, .padding = .{ .x = 12, .y = 7, .w = 12, .h = 7 } })) {
                st.section = s.v;
            }
        }
    }
    {
        var right = dvui.box(@src(), .{}, .{ .expand = .both, .border = .{ .x = 0, .y = 1, .w = 0, .h = 0 }, .color_border = .{ .color = th.line } });
        defer right.deinit();
        {
            // The footer first, at the bottom, so the scroll area cannot push it out.
            var foot = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .gravity_y = 1, .border = .{ .x = 0, .y = 1, .w = 0, .h = 0 }, .color_border = .{ .color = th.line }, .padding = .{ .x = 14, .y = 10, .w = 14, .h = 10 } });
            defer foot.deinit();
            const where = if (st.cfgPath() != null) "Changes apply at once and are saved for next time." else "Changes apply at once (no APPDATA: not saved).";
            text(@src(), 0, where, th.faint, .{ .gravity_y = 0.5 });
            if (depth.button(@src(), "Done", .{ .kind = .accent }, .{ .gravity_x = 1, .gravity_y = 0.5 })) st.settings_open = false;
        }
        {
            var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both });
            defer scroll.deinit();
            var col = dvui.box(@src(), .{}, .{ .expand = .horizontal, .padding = .{ .x = 20, .y = 14, .w = 20, .h = 14 } });
            defer col.deinit();
            switch (st.section) {
                .appearance => appearanceSection(),
                .sampling => samplingSection(),
                .alerts => alertsSection(),
                .window => windowSection(),
                .about => aboutSection(),
            }
        }
    }
    body.deinit();
}

fn sectionTitle(s: []const u8, sub: []const u8) void {
    dvui.labelNoFmt(@src(), s, .{}, .{ .font = title_font, .color_text = .{ .color = th.text }, .padding = .{ .x = 0, .y = 0, .w = 0, .h = 2 } });
    if (sub.len > 0) dvui.labelNoFmt(@src(), sub, .{}, .{ .color_text = .{ .color = th.dim }, .padding = .{ .x = 0, .y = 0, .w = 0, .h = 12 } });
}

/// One setting: a label (and a note under it) on the left, its control on the right.
fn settingRow(id: usize, label: []const u8, note: []const u8) *dvui.BoxWidget {
    const row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = id, .expand = .horizontal, .margin = .{ .x = 0, .y = 4, .w = 0, .h = 8 } });
    {
        var l = dvui.box(@src(), .{}, .{ .min_size_content = .{ .w = 250 }, .max_size_content = .{ .w = 250, .h = 400 }, .gravity_y = 0.5 });
        defer l.deinit();
        dvui.labelNoFmt(@src(), label, .{}, .{ .color_text = .{ .color = th.text }, .padding = .all(0) });
        if (note.len > 0) dvui.labelNoFmt(@src(), note, .{}, .{ .color_text = .{ .color = th.faint }, .padding = .{ .x = 0, .y = 2, .w = 0, .h = 0 } });
    }
    return row;
}

fn appearanceSection() void {
    sectionTitle("Appearance", "Theme, light or dark, and how much depth the surfaces have.");
    {
        var r = settingRow(1, "Mode", if (st.cfg.mode == .system) (if (st.system_light) "Windows is in light mode" else "Windows is in dark mode") else "");
        defer r.deinit();
        if (depth.segmented(@src(), settings.ModePref, &st.cfg.mode, &.{
            .{ .value = .dark, .label = "Dark" },
            .{ .value = .light, .label = "Light" },
            .{ .value = .system, .label = "Follow Windows" },
        }, .{ .gravity_y = 0.5 })) {
            applyTheme();
            changed();
        }
    }
    {
        var r = settingRow(2, "Depth", switch (st.cfg.depth) {
            .tactile => "Keys that sink when pressed",
            .soft => "OpenCode's subtle edges",
            .flat => "No bevels or shadows",
        });
        defer r.deinit();
        if (depth.segmented(@src(), settings.Depth, &st.cfg.depth, &.{
            .{ .value = .tactile, .label = "Tactile" },
            .{ .value = .soft, .label = "Soft" },
            .{ .value = .flat, .label = "Flat" },
        }, .{ .gravity_y = 0.5 })) {
            applyTheme();
            changed();
        }
    }
    {
        var r = settingRow(3, "Density", "");
        defer r.deinit();
        if (depth.segmented(@src(), settings.Density, &st.cfg.density, &.{
            .{ .value = .comfortable, .label = "Comfortable" },
            .{ .value = .compact, .label = "Compact" },
        }, .{ .gravity_y = 0.5 })) changed();
    }
    {
        var r = settingRow(4, "Text size", "");
        defer r.deinit();
        if (depth.segmented(@src(), f32, &st.cfg.text_scale, &.{
            .{ .value = 0.9, .label = "90%" },
            .{ .value = 1.0, .label = "100%" },
            .{ .value = 1.1, .label = "110%" },
            .{ .value = 1.2, .label = "120%" },
            .{ .value = 1.3, .label = "130%" },
        }, .{ .gravity_y = 0.5 })) changed();
    }
    {
        var r = settingRow(5, "Reduce motion", "No easing on hover and press");
        defer r.deinit();
        if (depth.toggle(@src(), &st.cfg.reduce_motion, "", .{ .gravity_y = 0.5 })) changed();
    }

    _ = dvui.spacer(@src(), .{ .min_size_content = .{ .h = 8 } });
    var query: []const u8 = "";
    {
        var head = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .margin = .{ .x = 0, .y = 4, .w = 0, .h = 8 } });
        defer head.deinit();
        dvui.labelNoFmt(@src(), print("Theme  ({d})", .{palette.sources.len}), .{}, .{ .font = heading_font, .color_text = .{ .color = th.text }, .gravity_y = 0.5 });
        var te = dvui.textEntry(@src(), .{ .text = .{ .buffer = &search_entry.buf }, .placeholder = "Search themes" }, depth.inset(.{ .gravity_x = 1, .gravity_y = 0.5, .min_size_content = .{ .w = 220 }, .padding = .{ .x = 8, .y = 4, .w = 8, .h = 4 } }));
        // A slice of the static buffer: still valid after deinit.
        query = te.getText();
        te.deinit();
    }
    themeGallery(query);
}

fn matches(name: []const u8, query: []const u8) bool {
    const q = std.mem.trim(u8, query, " ");
    if (q.len == 0) return true;
    return std.ascii.findIgnoreCase(name, q) != null;
}

fn themeGallery(query: []const u8) void {
    var fb = dvui.flexbox(@src(), .{ .justify_content = .start }, .{ .expand = .horizontal });
    defer fb.deinit();
    const want_dark = wantDark();
    for (palette.sources, 0..) |s, i| {
        if (!matches(s.name, query) and !matches(s.id, query)) continue;
        const pal = palette.forTheme(i, if (want_dark) .dark else .light);
        if (swatchCard(i, s.name, &pal, i == st.cfg.themeIndex())) {
            st.cfg.setTheme(s.id);
            applyTheme();
            changed();
        }
    }
}

/// A theme as a little card in its own colours: its surfaces, its name and
/// chips of its accent, series and status colours.
fn swatchCard(id: usize, name: []const u8, pal: *const palette.Palette, selected: bool) bool {
    var bw: dvui.ButtonWidget = undefined;
    bw.init(@src(), .{}, .{ .id_extra = id, .background = false, .min_size_content = .{ .w = 176, .h = 64 }, .margin = .{ .x = 0, .y = 0, .w = 10, .h = 10 + th.params.offset }, .padding = .all(0), .corners = .all(th.params.corner) });
    bw.processEvents();
    const hover_t = dvui.hoverFade(bw.data().id, bw.hovered());
    const rs = bw.data().borderRectScale();
    const s = rs.s;
    const corners: dvui.CornerRect.Physical = .round(th.params.corner * s);
    const lift: f32 = (if (bw.pressed()) 0 else hover_t * 2) * @min(th.params.travel, 1.5);
    var face = rs.r.offsetPoint(.{ .x = 0, .y = -lift * s });
    if (depth.shadow(th.params.offset + lift, th.params.fade + lift * 2, 1.0)) |bs| {
        rs.r.offsetPoint(.{ .x = 0, .y = bs.offset.y * s }).fill(corners, .{ .color = .{ .color = bs.color.opacity(bs.alpha) }, .fade = bs.fade * s });
    }
    const card_c = th.col(pal.layer1);
    face.fill(corners, .{ .color = depth.vgrad(card_c.lerp(.white, th.params.gradient), th.col(pal.base)) });
    if (selected) {
        face.stroke(corners, .{ .thickness = 2 * s, .color = .{ .color = th.accent } });
    } else {
        face.stroke(corners, .{ .thickness = 1 * s, .color = .{ .color = th.col(pal.line_strong).opacity(0.8) } });
    }
    // Name, then a row of colour chips.
    const pad = 10 * s;
    const chips = [_]palette.Rgba{ pal.deep, pal.layer2, pal.accent, pal.gpu, pal.wake, pal.ok, pal.danger };
    const cw = 14 * s;
    const ch = 10 * s;
    for (chips, 0..) |c, k| {
        const chip: dvui.Rect.Physical = .{ .x = face.x + pad + @as(f32, @floatFromInt(k)) * (cw + 4 * s), .y = face.y + face.h - pad - ch, .w = cw, .h = ch };
        chip.fill(.round(3 * s), .{ .color = .{ .color = th.col(c) } });
        chip.stroke(.round(3 * s), .{ .thickness = 1 * s, .color = .{ .color = th.col(pal.line).opacity(0.9) } });
    }
    dvui.labelNoFmt(@src(), name, .{}, .{
        .color_text = .{ .color = th.col(pal.text) },
        .font = heading_font,
        .padding = .{ .x = 10, .y = 8 - lift, .w = 10, .h = 0 },
        .gravity_x = 0,
        .gravity_y = 0,
    });
    bw.drawFocus();
    const clicked = bw.clicked();
    bw.deinit();
    return clicked;
}

fn cliNote(set: bool) []const u8 {
    return if (set) "Set on the command line" else "";
}

fn samplingSection() void {
    sectionTitle("Sampling", "How often Vitals reads the process tree, and what it reads.");
    {
        var r = settingRow(1, "Interval", cliNote(st.cli_interval));
        defer r.deinit();
        if (depth.segmented(@src(), u32, &st.cfg.interval_ms, &.{
            .{ .value = 500, .label = "0.5 s" },
            .{ .value = 1000, .label = "1 s" },
            .{ .value = 2000, .label = "2 s" },
            .{ .value = 5000, .label = "5 s" },
        }, .{ .gravity_y = 0.5 })) {
            if (!st.cli_interval) {
                st.interval_ns = @as(u64, st.cfg.interval_ms) * std.time.ns_per_ms;
                st.next_sample_ns = 0;
            }
            changed();
        }
    }
    {
        var r = settingRow(2, "GPU statistics", if (st.cli_gpu) cliNote(true) else "GPU memory and engine load");
        defer r.deinit();
        var on = st.gpu;
        if (depth.toggle(@src(), &on, "", .{ .gravity_y = 0.5 })) setGpu(on);
    }
    {
        var r = settingRow(3, "Renderer", "Applies at the next start");
        defer r.deinit();
        if (depth.segmented(@src(), settings.Renderer, &st.cfg.renderer, &.{
            .{ .value = .warp, .label = "WARP (software)" },
            .{ .value = .hardware, .label = "Hardware" },
        }, .{ .gravity_y = 0.5 })) changed();
    }
    {
        var r = settingRow(4, "Fold same-kind helpers", "33 WebView2 renderers as one row");
        defer r.deinit();
        if (depth.toggle(@src(), &st.cfg.fold_helpers, "", .{ .gravity_y = 0.5 })) {
            st.group_helpers = st.cfg.fold_helpers;
            changed();
        }
    }
}

fn alertsSection() void {
    sectionTitle("Alerts", "When Explorer's memory growth counts as a leak.");
    var r = settingRow(1, "Explorer leak threshold", "Private bytes rising faster");
    defer r.deinit();
    if (depth.segmented(@src(), f64, &st.cfg.leak_mb_per_min, &.{
        .{ .value = 2, .label = "2 MB/min" },
        .{ .value = 5, .label = "5 MB/min" },
        .{ .value = 10, .label = "10 MB/min" },
        .{ .value = 20, .label = "20 MB/min" },
    }, .{ .gravity_y = 0.5 })) {
        st.sampler.leak_threshold_mb_per_min = st.cfg.leak_mb_per_min;
        changed();
    }
}

fn windowSection() void {
    sectionTitle("Window", "");
    {
        var r = settingRow(1, "Always on top", "Above other windows");
        defer r.deinit();
        if (depth.toggle(@src(), &st.cfg.always_on_top, "", .{ .gravity_y = 0.5 })) {
            applyTopmost();
            changed();
        }
    }
    {
        var r = settingRow(2, "Remember position", "Open where it was closed");
        defer r.deinit();
        if (depth.toggle(@src(), &st.cfg.remember_window, "", .{ .gravity_y = 0.5 })) {
            if (!st.cfg.remember_window) st.cfg.window = null;
            changed();
        }
    }
}

fn aboutSection() void {
    sectionTitle(print("exepert-vitals {s}", .{core.version}), "Every metric of a running app's process tree, in a small window. MIT licence.");
    kv(1, "Themes", print("{d}: EXEPERT, OpenCode Desktop and {d} of OpenCode's (MIT)", .{ palette.sources.len, palette.sources.len - 2 }), th.text);
    kv(2, "Theme source", print("anomalyco/opencode@{s}", .{palette.source_commit[0..9]}), th.dim);
    kv(3, "Settings file", st.cfgPath() orelse "not saved (no APPDATA)", th.dim);
    _ = dvui.spacer(@src(), .{ .min_size_content = .{ .h = 10 } });
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{});
    defer row.deinit();
    if (st.cfgPath()) |p| {
        if (depth.button(@src(), "Copy settings path", .{}, .{})) dvui.clipboardTextSet(p);
    }
    if (depth.button(@src(), "Reset to defaults", .{ .kind = .danger }, .{ .margin = .{ .x = 10, .y = 1, .w = 3, .h = 1 } })) {
        const window = st.cfg.window;
        st.cfg = .defaults();
        st.cfg.window = window;
        if (!st.cli_interval) {
            st.interval_ns = @as(u64, st.cfg.interval_ms) * std.time.ns_per_ms;
            st.next_sample_ns = 0;
        }
        if (!st.cli_gpu) setGpu(st.cfg.gpu);
        st.group_helpers = st.cfg.fold_helpers;
        st.sampler.leak_threshold_mb_per_min = st.cfg.leak_mb_per_min;
        applyTopmost();
        applyTheme();
        changed();
    }
}
