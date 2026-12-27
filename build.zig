const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Omit debug info (the release build)");

    const stdx_dep = b.dependency("stdx", .{ .target = target, .optimize = optimize });
    const cli_dep = b.dependency("cli", .{ .target = target, .optimize = optimize });
    const image_dep = b.dependency("image", .{ .target = target, .optimize = optimize });
    const svg_dep = b.dependency("svg", .{
        .target = target,
        .optimize = optimize,
        .image = true,
        .gzip = true,
        .text = true,
    });
    const html_dep = b.dependency("html", .{ .target = target, .optimize = optimize });
    const compress_dep = b.dependency("compress", .{ .target = target, .optimize = optimize });
    const vaxis_dep = b.dependency("vaxis", .{ .target = target, .optimize = optimize });

    const imports: []const std.Build.Module.Import = &.{
        .{ .name = "stdx", .module = stdx_dep.module("stdx") },
        .{ .name = "cli", .module = cli_dep.module("cli") },
        .{ .name = "image", .module = image_dep.module("image") },
        .{ .name = "svg", .module = svg_dep.module("svg") },
        .{ .name = "html", .module = html_dep.module("html") },
        .{ .name = "compress", .module = compress_dep.module("compress") },
        .{ .name = "vaxis", .module = vaxis_dep.module("vaxis") },
    };

    const exe = b.addExecutable(.{
        .name = "skink",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = imports,
        }),
    });
    b.installArtifact(exe);

    const paint = b.addExecutable(.{
        .name = "paint",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/paint.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    if (target.result.os.tag == .linux) paint.root_module.linkSystemLibrary("util", .{});
    const paint_step = b.step("paint", "Build the pty benchmark driver");
    paint_step.dependOn(&b.addInstallArtifact(paint, .{}).step);

    const run_step = b.step("run", "Run skink");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    // testingx is lazy: only the root build needs it. On the first configure
    // pass it is not fetched yet, and the build runner reruns this script.
    const testingx = b.dependencyLazy("testingx", .{ .target = target }) catch return;
    const runner: std.Build.Step.Compile.TestRunner = .{
        .path = testingx.path("src/runner.zig"),
        .mode = .simple,
    };
    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
        .test_runner = runner,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);
    run_exe_tests.addPassthruArgs();
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_exe_tests.step);

    const fmt_step = b.step("fmt", "Check code formatting");
    const fmt_check = b.addFmt(.{
        .paths = b.pathList(&.{ "src", "bench/paint.zig", "build.zig", "build.zig.zon" }),
        .check = true,
    });
    fmt_step.dependOn(&fmt_check.step);
    test_step.dependOn(fmt_step);
}
