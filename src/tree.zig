//! Process-tree grouping and labelling. Pure, so it is unit-tested without
//! Windows: the sampler fills `Node`s from the kernel's process list.

const std = @import("std");

pub const Node = struct {
    pid: u32,
    parent: u32,
    /// Process creation time (100 ns since 1601). A parent id only counts if
    /// that process started before the child: ids are reused.
    create_time: i64,
    /// Image name, as the kernel reports it (`msedgewebview2.exe`).
    name: []const u8,
};

pub const Member = struct {
    /// Index into the `nodes` slice that was grouped.
    index: u32,
    /// 0 for a root, 1 for its children and so on.
    depth: u8,
};

/// Whether `name` is the image the user asked for: case does not matter,
/// and the `.exe` may be left out of either.
pub fn nameMatches(name: []const u8, query: []const u8) bool {
    const a = trimExe(name);
    const b = trimExe(query);
    return a.len > 0 and std.ascii.eqlIgnoreCase(a, b);
}

fn trimExe(s: []const u8) []const u8 {
    if (s.len >= 4 and std.ascii.eqlIgnoreCase(s[s.len - 4 ..], ".exe")) return s[0 .. s.len - 4];
    return s;
}

/// The node's real parent, or null when the parent id is unknown or was
/// reused by a younger process.
pub fn parentOf(nodes: []const Node, i: usize) ?usize {
    const n = nodes[i];
    if (n.parent == 0 or n.parent == n.pid) return null;
    for (nodes, 0..) |p, j| {
        if (p.pid == n.parent) {
            if (p.create_time > n.create_time) return null;
            return j;
        }
    }
    return null;
}

/// Roots for a name: every process with that image whose real parent does
/// not also have it (a browser's renderers hang under its main process).
pub fn rootsByName(nodes: []const Node, query: []const u8, out: []u32) []u32 {
    var n: usize = 0;
    for (nodes, 0..) |node, i| {
        if (!nameMatches(node.name, query)) continue;
        if (parentOf(nodes, i)) |p| {
            if (nameMatches(nodes[p].name, query)) continue;
        }
        if (n == out.len) break;
        out[n] = @intCast(i);
        n += 1;
    }
    return out[0..n];
}

/// The roots and all their descendants, depth first, children in the order
/// they appear in `nodes`. A process is listed once even if two roots
/// would reach it.
pub fn collect(
    gpa: std.mem.Allocator,
    nodes: []const Node,
    roots: []const u32,
    out: *std.ArrayList(Member),
) !void {
    out.clearRetainingCapacity();
    // parent index of every node, computed once (n^2 on a few hundred
    // processes once a second is a few hundred microseconds).
    const parents = try gpa.alloc(i32, nodes.len);
    defer gpa.free(parents);
    for (parents, 0..) |*p, i| p.* = if (parentOf(nodes, i)) |j| @intCast(j) else -1;
    const seen = try gpa.alloc(bool, nodes.len);
    defer gpa.free(seen);
    @memset(seen, false);
    for (roots) |r| try visit(gpa, nodes, parents, seen, r, 0, out);
}

fn visit(
    gpa: std.mem.Allocator,
    nodes: []const Node,
    parents: []const i32,
    seen: []bool,
    i: u32,
    depth: u8,
    out: *std.ArrayList(Member),
) !void {
    if (seen[i]) return;
    seen[i] = true;
    try out.append(gpa, .{ .index = i, .depth = depth });
    if (depth == std.math.maxInt(u8)) return;
    for (parents, 0..) |p, j| {
        if (p == @as(i32, @intCast(i))) try visit(gpa, nodes, parents, seen, @intCast(j), depth + 1, out);
    }
}

pub const Kind = enum {
    app,
    webview2_browser,
    webview2_renderer,
    webview2_gpu,
    webview2_utility,
    webview2_crashpad,
    cef_renderer,
    cef_gpu,
    cef_utility,
    cef_other,
    bun,
    node,
    conpty,
    shell,
    child,

    /// A short label for tables and the JSON report.
    pub fn label(k: Kind) []const u8 {
        return switch (k) {
            .app => "app",
            .webview2_browser => "WebView2 browser",
            .webview2_renderer => "WebView2 renderer",
            .webview2_gpu => "WebView2 GPU",
            .webview2_utility => "WebView2 utility",
            .webview2_crashpad => "WebView2 crashpad",
            .cef_renderer => "CEF renderer",
            .cef_gpu => "CEF GPU",
            .cef_utility => "CEF utility",
            .cef_other => "CEF helper",
            .bun => "Bun",
            .node => "Node",
            .conpty => "ConPTY host",
            .shell => "shell",
            .child => "child",
        };
    }

    /// The label without the runtime's name, for rows whose image name
    /// already says it (msedgewebview2.exe renderer).
    pub fn short(k: Kind) []const u8 {
        return switch (k) {
            .webview2_browser => "browser",
            .webview2_renderer => "renderer",
            .webview2_gpu => "GPU",
            .webview2_utility => "utility",
            .webview2_crashpad => "crashpad",
            .cef_renderer => "renderer",
            .cef_gpu => "GPU",
            .cef_utility => "utility",
            .cef_other => "helper",
            else => k.label(),
        };
    }
};

/// The `--type=` value of a Chromium-style command line, or null.
pub fn chromiumType(cmdline: []const u8) ?[]const u8 {
    const key = "--type=";
    const at = std.mem.indexOf(u8, cmdline, key) orelse return null;
    const rest = cmdline[at + key.len ..];
    var end: usize = 0;
    while (end < rest.len and rest[end] != ' ' and rest[end] != '"' and rest[end] != '\t') end += 1;
    return rest[0..end];
}

/// What a process in a tree is, from its image name, its command line (may
/// be empty when it could not be read) and the root's image name.
pub fn classify(name: []const u8, cmdline: []const u8, depth: u8, root_name: []const u8) Kind {
    const t = chromiumType(cmdline);
    if (nameMatches(name, "msedgewebview2")) {
        const ty = t orelse return .webview2_browser;
        if (std.mem.eql(u8, ty, "renderer")) return .webview2_renderer;
        if (std.mem.eql(u8, ty, "gpu-process")) return .webview2_gpu;
        if (std.mem.eql(u8, ty, "utility")) return .webview2_utility;
        if (std.mem.eql(u8, ty, "crashpad-handler")) return .webview2_crashpad;
        return .webview2_utility;
    }
    if (depth == 0) return .app;
    // CEF (and Electron) start their helpers from the app's own image, or
    // from a `<app> Helper` / `cefclient`-style image, with a `--type=`.
    if (t) |ty| {
        if (std.mem.eql(u8, ty, "renderer")) return .cef_renderer;
        if (std.mem.eql(u8, ty, "gpu-process")) return .cef_gpu;
        if (std.mem.eql(u8, ty, "utility")) return .cef_utility;
        return .cef_other;
    }
    if (nameMatches(name, root_name)) return .cef_other;
    if (nameMatches(name, "bun")) return .bun;
    if (nameMatches(name, "node")) return .node;
    if (nameMatches(name, "conhost") or nameMatches(name, "OpenConsole")) return .conpty;
    const shells = [_][]const u8{ "cmd", "powershell", "pwsh", "bash", "sh", "wsl", "git-bash", "nu" };
    for (shells) |s| if (nameMatches(name, s)) return .shell;
    return .child;
}

fn testNodes() [8]Node {
    return .{
        .{ .pid = 4, .parent = 0, .create_time = 1, .name = "System" },
        .{ .pid = 100, .parent = 4, .create_time = 10, .name = "explorer.exe" },
        .{ .pid = 200, .parent = 100, .create_time = 20, .name = "exepert-desktop.exe" },
        .{ .pid = 210, .parent = 200, .create_time = 21, .name = "msedgewebview2.exe" },
        .{ .pid = 211, .parent = 210, .create_time = 22, .name = "msedgewebview2.exe" },
        .{ .pid = 220, .parent = 200, .create_time = 23, .name = "conhost.exe" },
        // Parent id 200 was reused: this process is older than pid 200, so
        // it is not 200's child.
        .{ .pid = 300, .parent = 200, .create_time = 5, .name = "bun.exe" },
        .{ .pid = 230, .parent = 220, .create_time = 24, .name = "bun.exe" },
    };
}

test "names match without case and with or without .exe" {
    try std.testing.expect(nameMatches("EXEPERT-Desktop.exe", "exepert-desktop"));
    try std.testing.expect(nameMatches("exepert-desktop", "exepert-desktop.EXE"));
    try std.testing.expect(!nameMatches("exepert-desktop-old.exe", "exepert-desktop"));
    try std.testing.expect(!nameMatches(".exe", ""));
}

test "a tree holds the app, its WebView2 and console children, and not a reused parent id" {
    const nodes = testNodes();
    var roots_buf: [4]u32 = undefined;
    const roots = rootsByName(&nodes, "exepert-desktop", &roots_buf);
    try std.testing.expectEqual(@as(usize, 1), roots.len);
    try std.testing.expectEqual(@as(u32, 2), roots[0]);

    var out: std.ArrayList(Member) = .empty;
    defer out.deinit(std.testing.allocator);
    try collect(std.testing.allocator, &nodes, roots, &out);
    var pids: [8]u32 = undefined;
    var depths: [8]u8 = undefined;
    for (out.items, 0..) |m, i| {
        pids[i] = nodes[m.index].pid;
        depths[i] = m.depth;
    }
    try std.testing.expectEqualSlices(u32, &.{ 200, 210, 211, 220, 230 }, pids[0..out.items.len]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 1, 2 }, depths[0..out.items.len]);
}

test "a browser's own sub-processes are not separate roots" {
    const nodes = testNodes();
    var roots_buf: [4]u32 = undefined;
    const roots = rootsByName(&nodes, "msedgewebview2.exe", &roots_buf);
    try std.testing.expectEqual(@as(usize, 1), roots.len);
    try std.testing.expectEqual(@as(u32, 210), nodes[roots[0]].pid);
    // Two instances of an app are two roots.
    const two = [_]Node{
        .{ .pid = 1, .parent = 0, .create_time = 1, .name = "a.exe" },
        .{ .pid = 2, .parent = 0, .create_time = 1, .name = "a.exe" },
    };
    try std.testing.expectEqual(@as(usize, 2), rootsByName(&two, "a", &roots_buf).len);
}

test "children are labelled from their image and Chromium --type" {
    try std.testing.expectEqual(Kind.app, classify("exepert-desktop.exe", "", 0, "exepert-desktop.exe"));
    try std.testing.expectEqual(Kind.webview2_browser, classify("msedgewebview2.exe", "\"msedgewebview2.exe\" --embedded-browser-webview=1", 1, "x.exe"));
    try std.testing.expectEqual(Kind.webview2_renderer, classify("msedgewebview2.exe", "msedgewebview2.exe --type=renderer --x", 2, "x.exe"));
    try std.testing.expectEqual(Kind.webview2_gpu, classify("msedgewebview2.exe", "msedgewebview2.exe --type=gpu-process", 2, "x.exe"));
    try std.testing.expectEqual(Kind.webview2_utility, classify("msedgewebview2.exe", "--type=utility --utility-sub-type=network.mojom.NetworkService", 2, "x.exe"));
    try std.testing.expectEqual(Kind.webview2_crashpad, classify("msedgewebview2.exe", "--type=crashpad-handler", 2, "x.exe"));
    try std.testing.expectEqual(Kind.cef_renderer, classify("app.exe", "app.exe --type=renderer", 1, "app.exe"));
    try std.testing.expectEqual(Kind.cef_gpu, classify("app helper.exe", "\"app helper.exe\" --type=gpu-process", 1, "app.exe"));
    try std.testing.expectEqual(Kind.cef_other, classify("app.exe", "", 1, "app.exe"));
    try std.testing.expectEqual(Kind.bun, classify("bun.exe", "bun run x", 1, "app.exe"));
    try std.testing.expectEqual(Kind.conpty, classify("conhost.exe", "\\??\\C:\\Windows\\system32\\conhost.exe 0xffffffff -ForceV1", 1, "app.exe"));
    try std.testing.expectEqual(Kind.conpty, classify("OpenConsole.exe", "", 1, "app.exe"));
    try std.testing.expectEqual(Kind.shell, classify("pwsh.exe", "", 2, "app.exe"));
    try std.testing.expectEqual(Kind.child, classify("git.exe", "", 2, "app.exe"));
    try std.testing.expectEqualStrings("gpu-process", chromiumType("x --type=gpu-process --y").?);
    try std.testing.expectEqual(@as(?[]const u8, null), chromiumType("x --y"));
}
