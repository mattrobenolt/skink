const std = @import("std");
const Build = std.Build;

pub fn build(b: *Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Omit debug info") orelse (optimize != .debug);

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
    const markdown_dep = b.dependency("markdown", .{ .target = target, .optimize = optimize });
    const mermaid_dep = b.dependency("mermaid", .{ .target = target, .optimize = optimize });

    // SVG 0.1.0 pins an older image commit. Share one decoder for embedded and standalone images.
    const image = image_dep.module("image");
    const svg = svg_dep.module("svg");
    svg.addImport("image", image);

    const imports: []const Build.Module.Import = &.{
        .{ .name = "stdx", .module = stdx_dep.module("stdx") },
        .{ .name = "cli", .module = cli_dep.module("cli") },
        .{ .name = "image", .module = image },
        .{ .name = "svg", .module = svg },
        .{ .name = "html", .module = html_dep.module("html") },
        .{ .name = "compress", .module = compress_dep.module("compress") },
        .{ .name = "vaxis", .module = vaxis_dep.module("vaxis") },
        .{ .name = "markdown", .module = markdown_dep.module("markdown") },
        .{ .name = "mermaid", .module = mermaid_dep.module("mermaid") },
    };

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = imports,
    });
    if (b.option([]const u8, "version", "The version to report")) |version| {
        const options = b.addOptions();
        options.addOption([]const u8, "version", version);
        exe_mod.addOptions("build_options", options);
    } else {
        const version_file = sourceVersionFile(b);
        exe_mod.addAnonymousImport("build_options", .{ .root_source_file = version_file });
    }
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
    const runner: Build.Step.Compile.TestRunner = .{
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

/// A source build without `-Dversion` reports the manifest version plus the
/// git revision and a dirty marker when the working tree differs from HEAD.
/// Nix and release builds pass `-Dversion` explicitly because neither has a
/// usable `.git` directory.
fn sourceVersionFile(b: *Build) Build.LazyPath {
    const script =
        \\out="$1"
        \\base="$2"
        \\version="$base"
        \\if command -v git >/dev/null 2>&1; then
        \\    rev=$(git rev-parse --short HEAD 2>/dev/null) || rev=""
        \\    if [ -n "$rev" ]; then
        \\        version="$base+$rev"
        \\        if ! git diff --quiet HEAD -- 2>/dev/null; then
        \\            version="$version.dirty"
        \\        fi
        \\    fi
        \\fi
        \\printf 'pub const version = "%s";\n' "$version" > "$out"
    ;
    const run = b.addSystemCommand(&.{ "sh", "-c", script, "sh" });
    const version_file = run.addOutputFileArg("build_options.zig");
    run.addArg(manifestVersion());
    run.setCwd(b.path("."));
    run.has_side_effects = true;
    return version_file;
}

/// `build.zig.zon` is the one place the version is written down. A build
/// without git metadata still reports the same number as the package manifest.
fn manifestVersion() []const u8 {
    const manifest = @embedFile("build.zig.zon");
    const key = ".version = \"";
    const at = std.mem.find(u8, manifest, key) orelse return "0.0.0";
    const start = at + key.len;
    const end = std.mem.findScalarPos(u8, manifest, start, '"') orelse return "0.0.0";
    return manifest[start..end];
}
