const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Omit debug info") orelse (optimize != .debug);
    const version = getVersion(b);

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

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = imports,
    });
    const options = b.addOptions();
    options.addOption([]const u8, "version", version);
    exe_mod.addOptions("build_options", options);
    const exe = b.addExecutable(.{
        .name = "skink",
        .root_module = exe_mod,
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

fn getVersion(b: *std.Build) []const u8 {
    if (b.option([]const u8, "version", "The version to report")) |version| {
        return version;
    }
    return manifestVersion();
}

/// `build.zig.zon` is the one place the version is written down. The Nix build
/// passes `-Dversion`, and a checkout with no matching tag must still report
/// the same number as the package manifest rather than a git describe string.
fn manifestVersion() []const u8 {
    const manifest = @embedFile("build.zig.zon");
    const key = ".version = \"";
    const at = std.mem.find(u8, manifest, key) orelse return "0.0.0";
    const start = at + key.len;
    const end = std.mem.findScalarPos(u8, manifest, start, '"') orelse return "0.0.0";
    return manifest[start..end];
}
