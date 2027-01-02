//! skink: a fast terminal markdown viewer.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = std.mem.Allocator;
const process = std.process;
const testing = std.testing;
const build_options = @import("build_options");

const cli = @import("cli");
const stdx = @import("stdx");
const stdio = stdx.stdio;

const Imaging = @import("imaging.zig");
const Layout = @import("layout.zig");
const Parser = @import("parser.zig");
const status = @import("status.zig");
const theme_mod = @import("theme.zig");
const Theme = theme_mod.Theme;
const Viewer = @import("viewer.zig");
const Watch = @import("watch.zig");

pub const std_options: std.Options = .{ .log_level = .warn };

const usage_body =
    \\
    \\usage: skink [options] <file.md | ->
    \\
    \\  -h, --help          show this help
    \\  -V, --version       show the version
    \\  -p, --plain         print the laid-out text instead of opening the viewer
    \\  -w, --width N       terminal width for --plain (default: 100)
    \\  -m, --measure N     maximum content column width
    \\  -r, --reload        reload the document when the file changes
    \\      --no-images     do not draw images
    \\      --no-remote-images
    \\                     do not fetch remote images
    \\      --fps           show the frame rate in the status bar
    \\      --stats         print parse and layout timings to stderr
    \\
    \\Keys: j/k scroll, space/b page, g/G top/bottom, / find, n/N match,
    \\t outline, Tab/Enter links, H/L back/forward, i images, z zoom,
    \\</> column width, ? help, q quit.
    \\
;

const Options = struct {
    help: bool = false,
    version: bool = false,
    plain: bool = false,
    width: ?u16 = null,
    measure: ?u16 = null,
    images: bool = true,
    remote_images: bool = true,
    reload: bool = false,
    fps: bool = false,
    stats: bool = false,
    path: ?[]const u8 = null,
};

fn fail(comptime format: []const u8, args: anytype) noreturn {
    stdio.err.print("skink: " ++ format ++ "\n", args);
    stdio.flush();
    process.exit(1);
}

const ParseError = error{
    MissingValue,
    InvalidValue,
    UnknownOption,
    TooManyFiles,
};

fn parseArgs(
    raw: process.Args,
    gpa: Allocator,
    arena: Allocator,
    program_out: *[]const u8,
) !Options {
    var args: cli.Args = try .initAllocator(raw, gpa);
    defer args.deinit();
    if (args.program_name.len > 0) program_out.* = try arena.dupe(u8, args.program_name);
    return parseTokens(&args);
}

fn parseTokens(args: *cli.Args) ParseError!Options {
    var opts: Options = .{};
    while (args.next()) |tok| switch (tok) {
        .positional => |value| {
            if (opts.path == null) {
                opts.path = value;
            } else {
                return error.TooManyFiles;
            }
        },
        .option => |opt| {
            if (opt.isSwitch("help", 'h')) {
                opts.help = true;
            } else if (opt.isSwitch("version", 'V')) {
                opts.version = true;
            } else if (opt.isSwitch("plain", 'p')) {
                opts.plain = true;
            } else if (opt.isSwitch("reload", 'r')) {
                opts.reload = true;
            } else if (opt.isSwitch("no-images", null)) {
                opts.images = false;
            } else if (opt.isSwitch("no-remote-images", null)) {
                opts.remote_images = false;
            } else if (opt.isSwitch("fps", null)) {
                opts.fps = true;
            } else if (opt.isSwitch("stats", null)) {
                opts.stats = true;
            } else if (opt.is("width", 'w')) {
                const value = args.takeValue(opt) orelse return error.MissingValue;
                opts.width = cli.parse(u16, value) catch return error.InvalidValue;
            } else if (opt.is("measure", 'm')) {
                const value = args.takeValue(opt) orelse return error.MissingValue;
                opts.measure = cli.parse(u16, value) catch return error.InvalidValue;
            } else {
                return error.UnknownOption;
            }
        },
    };
    return opts;
}

fn readStdin(allocator: Allocator, io: Io) ![]u8 {
    var buf: [8192]u8 = undefined;
    var reader = Io.File.stdin().reader(io, &buf);
    const remaining = reader.interface.allocRemaining(
        allocator,
        .limited(64 * 1024 * 1024),
    ) catch |err| switch (err) {
        error.ReadFailed => return reader.err orelse error.ReadFailed,
        else => |e| return e,
    };
    return remaining;
}

fn printPlain(layout: *const Layout.Layout) void {
    for (layout.rows) |row| {
        var last_index: ?usize = null;
        var last_len: usize = 0;
        for (row.spans, 0..) |span, idx| {
            var end = span.text.len;
            while (end > 0 and span.text[end - 1] == ' ') end -= 1;
            if (end > 0) {
                last_index = idx;
                last_len = end;
            }
        }
        if (last_index) |li| {
            for (row.spans[0..li]) |span| stdio.out.writeAll(span.text);
            stdio.out.writeAll(row.spans[li].text[0..last_len]);
        }
        stdio.out.writeByte('\n');
    }
}

fn reportOpenError(io: Io, path: []const u8, err: anyerror) void {
    const stderr_is_tty = Io.File.stderr().isTty(io) catch false;
    if (!stderr_is_tty) return;
    var msg_buf: [256]u8 = undefined;
    const msg = mem.print(&msg_buf, "cannot open document: {s}", .{@errorName(err)}) catch
        "cannot open document";
    var writer_buf: [4096]u8 = undefined;
    var writer = Io.File.stderr().writer(io, &writer_buf);
    status.writeError(&writer.interface, Io.Dir.path.basename(path), msg) catch return;
    writer.interface.flush() catch return;
}

pub fn main(init: process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const env = init.environ_map;
    const arena = init.arena.allocator();

    var program: []const u8 = "skink";
    const opts = parseArgs(init.minimal.args, gpa, arena, &program) catch |err| switch (err) {
        error.MissingValue => fail("missing value for option", .{}),
        error.InvalidValue => fail("invalid numeric value", .{}),
        error.UnknownOption => fail("unknown option", .{}),
        error.TooManyFiles => fail("only one document can be opened", .{}),
        error.OutOfMemory => fail("out of memory", .{}),
    };

    if (opts.help) {
        stdio.out.writeAll(usage_body);
        stdio.flush();
        return;
    }
    if (opts.version) {
        stdio.out.print("skink {s}\n", .{build_options.version});
        stdio.flush();
        return;
    }

    const raw_path = opts.path orelse {
        stdio.err.writeAll(usage_body);
        stdio.flush();
        process.exit(2);
    };

    const from_stdin = mem.eql(u8, raw_path, "-");
    var cwd_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_len = process.currentPath(io, &cwd_buf) catch |err|
        fail("cannot read the current directory: {s}", .{@errorName(err)});
    const cwd = cwd_buf[0..cwd_len];
    if (program.len == 0) program = "skink";
    if (mem.findScalar(u8, program, '/') != null and !Io.Dir.path.isAbsolute(program)) {
        program = Io.Dir.path.resolveAlloc(arena, &.{ cwd, program }) catch |err|
            fail("cannot resolve program path: {s}", .{@errorName(err)});
    }
    var abs_path: []const u8 = "<stdin>";
    var dir: []const u8 = ".";
    if (!from_stdin) {
        const resolved = Io.Dir.path.resolveAlloc(arena, &.{ cwd, raw_path }) catch |err| {
            if (!opts.plain) reportOpenError(io, raw_path, err);
            fail("cannot resolve {s}: {s}", .{ raw_path, @errorName(err) });
        };
        abs_path = resolved;
        dir = Io.Dir.path.dirname(abs_path) orelse ".";
    }

    const source: []u8 = if (from_stdin)
        readStdin(gpa, io) catch |err| fail("cannot read stdin: {s}", .{@errorName(err)})
    else blk: {
        const data = Io.Dir.cwd().readFileAlloc(
            io,
            abs_path,
            gpa,
            .limited(64 * 1024 * 1024),
        ) catch |err| {
            if (!opts.plain) reportOpenError(io, raw_path, err);
            fail("cannot read {s}: {s}", .{ raw_path, @errorName(err) });
        };
        break :blk data;
    };

    if (opts.plain) {
        const width: u16 = opts.width orelse 100;
        const theme: Theme = .fromProbe(.{});
        const t0: Io.Timestamp = .now(io, .awake);
        var doc = Parser.parseWith(
            gpa,
            source,
            abs_path,
            dir,
            .{ .images = false },
        ) catch |err| {
            gpa.free(source);
            fail("parse failed: {s}", .{@errorName(err)});
        };
        gpa.free(source);
        defer doc.deinit();
        const t1: Io.Timestamp = .now(io, .awake);
        var layout = try Layout.compute(gpa, &doc, .{
            .width = width,
            .measure = opts.measure,
            .theme = &theme,
            .plain = true,
            .images = false,
        });
        defer layout.deinit();
        const t2: Io.Timestamp = .now(io, .awake);
        printPlain(&layout);
        stdio.flush();
        if (opts.stats) {
            const parse_ns = t0.durationTo(t1).nanoseconds;
            const layout_ns = t1.durationTo(t2).nanoseconds;
            stdio.err.print("parse {d:.2} ms, layout {d:.2} ms, rows {d}\n", .{
                @as(f64, @floatFromInt(parse_ns)) / 1e6,
                @as(f64, @floatFromInt(layout_ns)) / 1e6,
                layout.rows.len,
            });
            stdio.flush();
        }
        return;
    }

    var tty_buffer: [4096]u8 = undefined;
    Viewer.run(gpa, io, env, .{
        .path = abs_path,
        .dir = dir,
        .source = source,
        .program = program,
        .measure = opts.measure,
        .images = opts.images,
        .remote_images = opts.remote_images,
        .reload = opts.reload,
        .fps = opts.fps,
        .stats = opts.stats,
        .tty_buffer = &tty_buffer,
    }) catch |err| switch (err) {
        error.NotATerminal => fail("not a terminal; use --plain for piped output", .{}),
        else => return err,
    };
}

test {
    _ = Theme;
    _ = Imaging;
    _ = Parser;
    _ = Layout;
    _ = Viewer;
    _ = status;
    _ = Watch;
}

test "parseTokens handles long, short, inline values, and positional" {
    const tokens = [_][]const u8{
        "--plain",
        "-w",
        "80",
        "--measure=70",
        "--no-images",
        "--no-remote-images",
        "-r",
        "doc.md",
    };
    var args: cli.Args = .fromSlice(&tokens);
    const opts = try parseTokens(&args);
    try testing.expect(opts.plain);
    try testing.expect(opts.reload);
    try testing.expect(!opts.fps);
    try testing.expectEqual(@as(?u16, 80), opts.width);
    try testing.expectEqual(@as(?u16, 70), opts.measure);
    try testing.expect(!opts.images);
    try testing.expect(!opts.remote_images);
    try testing.expectEqualStrings("doc.md", opts.path.?);

    var fps: cli.Args = .fromSlice(&.{ "--fps", "doc.md" });
    try testing.expect((try parseTokens(&fps)).fps);
    var unknown: cli.Args = .fromSlice(&.{"--nope"});
    try testing.expectError(error.UnknownOption, parseTokens(&unknown));
    var bad_width: cli.Args = .fromSlice(&.{ "--width", "abc" });
    try testing.expectError(error.InvalidValue, parseTokens(&bad_width));
    var two_files: cli.Args = .fromSlice(&.{ "a.md", "b.md" });
    try testing.expectError(error.TooManyFiles, parseTokens(&two_files));
}
