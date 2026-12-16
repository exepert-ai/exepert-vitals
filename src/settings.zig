//! The window's settings: what the Settings dialog changes, kept in
//! %APPDATA%\exepert-vitals\settings.json. A missing or broken file gives the
//! defaults; unknown keys are ignored and every value is clamped, so an old or
//! hand-edited file never stops the window from opening.

const std = @import("std");
const palette = @import("palette.zig");
const cli = @import("cli.zig");
const sys = @import("sys.zig");

pub const ModePref = enum { dark, light, system };
pub const Density = enum { comfortable, compact };
pub const Depth = palette.Depth;
pub const Renderer = cli.Renderer;

/// The sampling intervals the dialog offers.
pub const intervals_ms = [_]u32{ 500, 1000, 2000, 5000 };
pub const text_scale_min: f32 = 0.9;
pub const text_scale_max: f32 = 1.3;
pub const file_version: u32 = 1;

pub const WindowRect = struct { x: i32, y: i32, w: i32, h: i32, maximized: bool = false };

pub const Settings = struct {
    theme_buf: [48]u8 = undefined,
    theme_len: u8 = 0,
    mode: ModePref = .dark,
    depth: Depth = .tactile,
    density: Density = .comfortable,
    text_scale: f32 = 1.0,
    reduce_motion: bool = false,
    interval_ms: u32 = 1000,
    gpu: bool = true,
    renderer: Renderer = .warp,
    fold_helpers: bool = true,
    leak_mb_per_min: f64 = 5.0,
    always_on_top: bool = false,
    remember_window: bool = true,
    window: ?WindowRect = null,

    pub fn defaults() Settings {
        var s: Settings = .{};
        s.setTheme(palette.default_id);
        return s;
    }

    pub fn theme(self: *const Settings) []const u8 {
        return self.theme_buf[0..self.theme_len];
    }

    pub fn setTheme(self: *Settings, id: []const u8) void {
        const n: u8 = @intCast(@min(id.len, self.theme_buf.len));
        @memcpy(self.theme_buf[0..n], id[0..n]);
        self.theme_len = n;
    }

    pub fn themeIndex(self: *const Settings) usize {
        return palette.indexOf(self.theme()) orelse 0;
    }

    /// Unknown themes fall back to the default; numbers are clamped.
    pub fn normalize(self: *Settings) void {
        if (palette.indexOf(self.theme()) == null) self.setTheme(palette.default_id);
        if (std.math.isNan(self.text_scale)) self.text_scale = 1.0;
        self.text_scale = std.math.clamp(self.text_scale, text_scale_min, text_scale_max);
        self.interval_ms = std.math.clamp(self.interval_ms, 100, 60_000);
        if (std.math.isNan(self.leak_mb_per_min)) self.leak_mb_per_min = 5.0;
        self.leak_mb_per_min = std.math.clamp(self.leak_mb_per_min, 0.5, 1000);
        if (self.window) |w| {
            if (w.w < 320 or w.h < 240 or w.w > 32_000 or w.h > 32_000) self.window = null;
        }
    }

    pub fn eql(a: *const Settings, b: *const Settings) bool {
        return std.mem.eql(u8, a.theme(), b.theme()) and a.mode == b.mode and a.depth == b.depth and a.density == b.density and
            a.text_scale == b.text_scale and a.reduce_motion == b.reduce_motion and a.interval_ms == b.interval_ms and
            a.gpu == b.gpu and a.renderer == b.renderer and a.fold_helpers == b.fold_helpers and
            a.leak_mb_per_min == b.leak_mb_per_min and a.always_on_top == b.always_on_top and
            a.remember_window == b.remember_window and std.meta.eql(a.window, b.window);
    }
};

/// The file's shape: every key optional, so a missing one keeps its default.
const Stored = struct {
    version: u32 = file_version,
    theme: ?[]const u8 = null,
    mode: ?ModePref = null,
    depth: ?Depth = null,
    density: ?Density = null,
    text_scale: ?f32 = null,
    reduce_motion: ?bool = null,
    interval_ms: ?u32 = null,
    gpu: ?bool = null,
    renderer: ?Renderer = null,
    fold_helpers: ?bool = null,
    leak_mb_per_min: ?f64 = null,
    always_on_top: ?bool = null,
    remember_window: ?bool = null,
    window: ?WindowRect = null,
};

/// Settings from a file's text; the defaults for anything missing or wrong.
pub fn parse(gpa: std.mem.Allocator, text: []const u8) Settings {
    var s: Settings = .defaults();
    const parsed = std.json.parseFromSlice(Stored, gpa, text, .{ .ignore_unknown_fields = true }) catch return s;
    defer parsed.deinit();
    const v = parsed.value;
    if (v.theme) |t| s.setTheme(t);
    if (v.mode) |x| s.mode = x;
    if (v.depth) |x| s.depth = x;
    if (v.density) |x| s.density = x;
    if (v.text_scale) |x| s.text_scale = x;
    if (v.reduce_motion) |x| s.reduce_motion = x;
    if (v.interval_ms) |x| s.interval_ms = x;
    if (v.gpu) |x| s.gpu = x;
    if (v.renderer) |x| s.renderer = x;
    if (v.fold_helpers) |x| s.fold_helpers = x;
    if (v.leak_mb_per_min) |x| s.leak_mb_per_min = x;
    if (v.always_on_top) |x| s.always_on_top = x;
    if (v.remember_window) |x| s.remember_window = x;
    s.window = v.window;
    s.normalize();
    return s;
}

pub fn write(w: *std.Io.Writer, s: *const Settings) std.Io.Writer.Error!void {
    const stored: Stored = .{
        .theme = s.theme(),
        .mode = s.mode,
        .depth = s.depth,
        .density = s.density,
        .text_scale = s.text_scale,
        .reduce_motion = s.reduce_motion,
        .interval_ms = s.interval_ms,
        .gpu = s.gpu,
        .renderer = s.renderer,
        .fold_helpers = s.fold_helpers,
        .leak_mb_per_min = s.leak_mb_per_min,
        .always_on_top = s.always_on_top,
        .remember_window = s.remember_window,
        .window = if (s.remember_window) s.window else null,
    };
    try w.print("{f}\n", .{std.json.fmt(stored, .{ .whitespace = .indent_2, .emit_null_optional_fields = false })});
}

/// "<APPDATA>\exepert-vitals\settings.json", or null without APPDATA.
pub fn path(buf: []u8, appdata: ?[]const u8) ?[]const u8 {
    const base = appdata orelse return null;
    if (base.len == 0) return null;
    return std.fmt.bufPrint(buf, "{s}\\exepert-vitals\\settings.json", .{base}) catch null;
}

pub fn load(gpa: std.mem.Allocator, file: []const u8) Settings {
    const text = sys.readFileAlloc(gpa, file, 64 * 1024) orelse return .defaults();
    defer gpa.free(text);
    return parse(gpa, text);
}

/// Write to a temp file beside it, then move it over the old one.
pub fn save(file: []const u8, s: *const Settings) bool {
    const dir = std.fs.path.dirname(file) orelse return false;
    if (!sys.makePath(dir)) return false;
    var tmp_buf: [1100]u8 = undefined;
    const tmp = std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{file}) catch return false;
    {
        var buf: [4096]u8 = undefined;
        var fw = sys.HandleWriter.create(tmp, &buf) catch return false;
        defer fw.close();
        write(&fw.interface, s) catch return false;
        fw.interface.flush() catch return false;
    }
    return sys.replaceFile(tmp, file);
}

// ------------------------------------------------------------ tests

test "defaults: EXEPERT, dark, tactile, 1 s" {
    const s: Settings = .defaults();
    try std.testing.expectEqualStrings("exepert", s.theme());
    try std.testing.expectEqual(ModePref.dark, s.mode);
    try std.testing.expectEqual(Depth.tactile, s.depth);
    try std.testing.expectEqual(@as(u32, 1000), s.interval_ms);
    try std.testing.expect(s.gpu and s.fold_helpers and s.remember_window and !s.always_on_top);
}

test "settings round-trip through the file's JSON" {
    var s: Settings = .defaults();
    s.setTheme("tokyonight");
    s.mode = .light;
    s.depth = .soft;
    s.density = .compact;
    s.text_scale = 1.2;
    s.interval_ms = 2000;
    s.gpu = false;
    s.renderer = .hardware;
    s.leak_mb_per_min = 8.5;
    s.always_on_top = true;
    s.window = .{ .x = 10, .y = 20, .w = 1200, .h = 800 };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try write(&out.writer, &s);
    const back = parse(std.testing.allocator, out.written());
    try std.testing.expect(back.eql(&s));
}

test "missing keys keep their defaults; unknown keys and bad values are ignored" {
    const a = parse(std.testing.allocator, "{\"depth\":\"flat\",\"future_option\":42}");
    try std.testing.expectEqual(Depth.flat, a.depth);
    try std.testing.expectEqualStrings("exepert", a.theme());
    try std.testing.expectEqual(@as(u32, 1000), a.interval_ms);
    // Not JSON at all, or a wrong type: the defaults.
    const b = parse(std.testing.allocator, "not json");
    var d: Settings = .defaults();
    try std.testing.expect(b.eql(&d));
    const c = parse(std.testing.allocator, "{\"depth\":\"neon\"}");
    try std.testing.expect(c.eql(&d));
}

test "values are clamped and an unknown theme falls back to the default" {
    const s = parse(std.testing.allocator, "{\"theme\":\"no-such-theme\",\"text_scale\":9,\"interval_ms\":5,\"leak_mb_per_min\":0,\"window\":{\"x\":0,\"y\":0,\"w\":10,\"h\":10}}");
    try std.testing.expectEqualStrings("exepert", s.theme());
    try std.testing.expectEqual(text_scale_max, s.text_scale);
    try std.testing.expectEqual(@as(u32, 100), s.interval_ms);
    try std.testing.expectEqual(@as(f64, 0.5), s.leak_mb_per_min);
    try std.testing.expect(s.window == null);
}

test "the file lives under APPDATA" {
    var buf: [300]u8 = undefined;
    try std.testing.expectEqualStrings("C:\\Users\\x\\AppData\\Roaming\\exepert-vitals\\settings.json", path(&buf, "C:\\Users\\x\\AppData\\Roaming").?);
    try std.testing.expect(path(&buf, null) == null);
}
