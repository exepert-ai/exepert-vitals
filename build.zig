const std = @import("std");

const version = "0.2.0";

pub fn build(b: *std.Build) void {
    // A portable exe by default: baseline x86-64 Windows, not the build
    // machine's CPU (a CI runner's CPU features crash other machines).
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu },
    });
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug info (default: on for ReleaseSmall)");

    if (target.result.os.tag != .windows) {
        b.getInstallStep().dependOn(&b.addFail("exepert-vitals is a Windows program: pass -Dtarget=x86_64-windows").step);
        return;
    }

    const options = b.addOptions();
    options.addOption([]const u8, "version", version);

    // Sampling, maths, history and the JSON export: no GUI.
    const core = b.createModule(.{
        .root_source_file = b.path("src/core.zig"),
        .target = target,
        .optimize = optimize,
    });
    core.addOptions("build_options", options);
    core.linkSystemLibrary("gdi32", .{});

    // dvui with its native DX11 backend; no SDL, FreeType, tree-sitter or
    // file-dialog library, to keep the exe small.
    const dvui_dep = b.dependency("dvui", .{
        .target = target,
        .optimize = optimize,
        .backend = .dx11,
        .freetype = false,
        .@"tiny-file-dialogs" = false,
        .@"tree-sitter" = false,
    });

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = strip,
    });
    exe_mod.addImport("core", core);
    exe_mod.addImport("dvui", dvui_dep.module("dvui_dx11"));
    exe_mod.addImport("backend", dvui_dep.module("dx11"));
    exe_mod.addWin32ResourceFile(.{ .file = b.path("res/app.rc") });
    // RegGetValueW: Windows' own light/dark choice for "Follow Windows".
    exe_mod.linkSystemLibrary("advapi32", .{});

    const exe = b.addExecutable(.{
        .name = "exepert-vitals",
        .root_module = exe_mod,
        // Console subsystem so the CLI prints and shells wait for it; the
        // manifest's `detached` console policy keeps the window app from
        // opening a console when started from Explorer (Windows 11 24H2+).
        .win32_manifest = b.path("res/app.manifest"),
    });
    exe.subsystem = .console;
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run exepert-vitals").dependOn(&run_cmd.step);

    const core_tests = b.addTest(.{ .root_module = core });
    const run_core_tests = b.addRunArtifact(core_tests);
    const test_step = b.step("test", "Run the unit tests");
    test_step.dependOn(&run_core_tests.step);
}
