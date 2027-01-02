//! Rex and terminal status protocols: Program Status (OSC 7501) and Program
//! Resume (OSC 7577).

const std = @import("std");
const ascii = std.ascii;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;
const unicode = std.unicode;
const builtin = @import("builtin");

const stdx = @import("stdx");

const max_resume_sequence: usize = 2048;
const app_name = "skink";

const ReportState = enum { idle, failed, working };

fn stateName(state: ReportState) []const u8 {
    return switch (state) {
        .idle => "idle",
        .failed => "error",
        .working => "working",
    };
}

fn sanitizeText(out: []u8, text: []const u8, max_decoded: usize) []const u8 {
    const limit = @min(out.len, max_decoded);
    var n: usize = 0;
    var pending_space = false;
    var i: usize = 0;
    while (i < text.len) {
        const seq_len = unicode.utf8ByteSequenceLength(text[i]) catch {
            i += 1;
            continue;
        };
        if (i + seq_len > text.len) break;
        const seq = text[i .. i + seq_len];
        const cp = decodeUtf8(seq) orelse {
            i += 1;
            continue;
        };
        i += seq_len;
        if (cp < 0x20 or cp == 0x7f or (cp >= 0x80 and cp <= 0x9f) or cp == ' ') {
            pending_space = true;
            continue;
        }
        const need_space = pending_space and n > 0;
        if (n + @as(usize, seq_len) + @intFromBool(need_space) > limit) break;
        if (need_space) {
            out[n] = ' ';
            n += 1;
        }
        pending_space = false;
        @memcpy(out[n..][0..@as(usize, seq_len)], seq);
        n += seq_len;
    }
    return out[0..n];
}

fn decodeUtf8(seq: []const u8) ?u21 {
    return switch (seq.len) {
        1 => seq[0],
        2 => unicode.utf8Decode2(seq[0..2].*) catch return null,
        3 => unicode.utf8Decode3(seq[0..3].*) catch return null,
        4 => unicode.utf8Decode4(seq[0..4].*) catch return null,
        else => null,
    };
}

fn validText(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        const seq_len = unicode.utf8ByteSequenceLength(text[i]) catch return false;
        if (i + seq_len > text.len) return false;
        const cp = decodeUtf8(text[i .. i + seq_len]) orelse return false;
        if (cp < 0x20 or cp == 0x7f or (cp >= 0x80 and cp <= 0x9f)) return false;
        i += seq_len;
    }
    return true;
}

pub fn tokenValid(token: []const u8) bool {
    if (token.len < 22 or token.len > 64) return false;
    for (token) |c| {
        if (!(ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

fn validCommand(program: []const u8) bool {
    if (program.len == 0 or !validText(program)) return false;
    if (mem.findScalar(u8, program, '/') != null) return Io.Dir.path.isAbsolute(program);
    return program[0] != '-';
}

pub fn currentPid() u32 {
    return switch (builtin.os.tag) {
        .linux => @intCast(std.os.linux.getpid()),
        else => @intCast(std.c.getpid()),
    };
}

pub fn nowSeconds(io: Io) u64 {
    const seconds = Io.Timestamp.now(io, .real).toSeconds();
    return if (seconds > 0) @intCast(seconds) else 0;
}

fn writeReport(writer: *Io.Writer, state: ReportState, title: []const u8, msg: []const u8) !void {
    var title_clean: [192]u8 = undefined;
    const title_text = sanitizeText(&title_clean, title, title_clean.len);
    var title_b64_buf: [256]u8 = undefined;
    const title_b64 = stdx.base64.standard.encode(&title_b64_buf, title_text);

    var msg_clean: [2048]u8 = undefined;
    const msg_text = sanitizeText(&msg_clean, msg, msg_clean.len);
    var msg_b64_buf: [2732]u8 = undefined;
    const msg_b64 = stdx.base64.standard.encode(&msg_b64_buf, msg_text);

    try writer.print("\x1b]7501;state={s}:app={s}", .{ stateName(state), app_name });
    if (title_b64.len > 0) try writer.print(":title={s}", .{title_b64});
    if (msg_b64.len > 0) try writer.print(":msg={s}", .{msg_b64});
    try writer.writeAll("\x1b\\");
}

pub fn writeIdle(writer: *Io.Writer, title: []const u8, msg: []const u8) !void {
    try writeReport(writer, .idle, title, msg);
}

pub fn writeError(writer: *Io.Writer, title: []const u8, msg: []const u8) !void {
    try writeReport(writer, .failed, title, msg);
}

pub fn writeWorking(writer: *Io.Writer, title: []const u8, msg: []const u8) !void {
    try writeReport(writer, .working, title, msg);
}

pub fn writeClear(writer: *Io.Writer) !void {
    try writer.writeAll("\x1b]7501;state=clear\x1b\\");
}

fn appendBase64(out: *std.ArrayList(u8), allocator: Allocator, text: []const u8) !void {
    const encoded_len = stdx.base64.standard.encodedLen(text.len);
    if (encoded_len == 0) return;
    const buf = try allocator.alloc(u8, encoded_len);
    defer allocator.free(buf);
    const encoded = stdx.base64.standard.encode(buf, text);
    try out.appendSlice(allocator, encoded);
}

fn resumeMac(body: []const u8, token: []const u8) [32]u8 {
    var hasher = Sha256.init(.{});
    hasher.update(body);
    hasher.update(":");
    hasher.update(token);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

fn writeResumeSequence(
    writer: *Io.Writer,
    body: []const u8,
    token: []const u8,
) !void {
    const digest = resumeMac(body, token);
    const hex = std.fmt.bytesToHex(digest, .lower);
    try writer.print("\x1b]7577;{s}:mac={s}\x1b\\", .{ body, hex[0..] });
}

pub fn writeResumeReport(
    writer: *Io.Writer,
    allocator: Allocator,
    token: []const u8,
    pid: u32,
    now_seconds: u64,
    args: []const []const u8,
    cwd: ?[]const u8,
) !bool {
    if (!tokenValid(token)) return false;
    if (args.len == 0) return false;
    if (!validCommand(args[0])) return false;
    for (args) |arg| {
        if (!validText(arg)) return false;
    }
    var include_cwd = false;
    if (cwd) |c| {
        include_cwd = c.len > 0 and Io.Dir.path.isAbsolute(c) and validText(c);
    }

    var argv_b64: std.ArrayList(u8) = .empty;
    defer argv_b64.deinit(allocator);
    for (args, 0..) |arg, idx| {
        if (idx > 0) try argv_b64.append(allocator, ',');
        try appendBase64(&argv_b64, allocator, arg);
    }

    var cwd_b64: std.ArrayList(u8) = .empty;
    defer cwd_b64.deinit(allocator);
    if (include_cwd) try appendBase64(&cwd_b64, allocator, cwd.?);

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    try body.print(allocator, "pid={d}:time={d}:argv={s}", .{
        pid,
        now_seconds,
        argv_b64.items,
    });
    if (include_cwd) try body.print(allocator, ":cwd={s}", .{cwd_b64.items});
    if (body.items.len + 78 > max_resume_sequence) return false;

    try writeResumeSequence(writer, body.items, token);
    return true;
}

pub fn writeResumeClear(
    writer: *Io.Writer,
    token: []const u8,
    pid: u32,
    now_seconds: u64,
) !bool {
    if (!tokenValid(token)) return false;
    var body_buf: [96]u8 = undefined;
    const body = mem.print(&body_buf, "pid={d}:time={d}:clear=1", .{
        pid,
        now_seconds,
    }) catch return false;
    try writeResumeSequence(writer, body, token);
    return true;
}

test "OSC 7501 idle report encodes sanitized title and message" {
    var buf: [4096]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    try writeIdle(&writer, "Skink\nDemo", "README.md");
    try testing.expectEqualStrings(
        "\x1b]7501;state=idle:app=skink:title=U2tpbmsgRGVtbw==:msg=UkVBRE1FLm1k\x1b\\",
        writer.buffered(),
    );
}

test "OSC 7501 working report encodes title and message" {
    var buf: [4096]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    try writeWorking(&writer, "Notes", "loading 2 remote images");
    try testing.expectEqualStrings(
        "\x1b]7501;state=working:app=skink:title=Tm90ZXM=:" ++
            "msg=bG9hZGluZyAyIHJlbW90ZSBpbWFnZXM=\x1b\\",
        writer.buffered(),
    );
}

test "OSC 7501 error and clear reports" {
    var buf: [4096]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    try writeError(&writer, "Notes", "error message");
    try testing.expectEqualStrings(
        "\x1b]7501;state=error:app=skink:title=Tm90ZXM=:msg=ZXJyb3IgbWVzc2FnZQ==\x1b\\",
        writer.buffered(),
    );

    writer = .fixed(&buf);
    try writeClear(&writer);
    try testing.expectEqualStrings("\x1b]7501;state=clear\x1b\\", writer.buffered());
}

test "OSC 7501 sanitizer drops control characters and truncates on code points" {
    var out: [192]u8 = undefined;
    const cleaned = sanitizeText(&out, " A\tB\x00C\nD\x7fE\xc2\x85F ", out.len);
    try testing.expectEqualStrings("A B C D E F", cleaned);

    var long: [400]u8 = undefined;
    for (0..200) |i| {
        long[i * 2] = 0xc3;
        long[i * 2 + 1] = 0xa9;
    }
    const truncated = sanitizeText(&out, &long, out.len);
    try testing.expectEqual(@as(usize, 192), truncated.len);
    try testing.expectEqual(@as(u8, 0xc3), truncated[190]);
    try testing.expectEqual(@as(u8, 0xa9), truncated[191]);

    const invalid = sanitizeText(&out, "\xff\xfeok", out.len);
    try testing.expectEqualStrings("ok", invalid);
}

test "OSC 7577 clear report matches the specification vector" {
    var buf: [512]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    const token = "dummy-token-replace-me";
    try testing.expect(try writeResumeClear(&writer, token, 74877, 1795543200));
    try testing.expectEqualStrings(
        "\x1b]7577;pid=74877:time=1795543200:clear=1:mac=" ++
            "c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93\x1b\\",
        writer.buffered(),
    );
}

test "OSC 7577 resume reports match the specification vectors" {
    var buf: [1024]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    const token = "dummy-token-replace-me";

    const nvim_args = [_][]const u8{
        "nvim",
        "-S",
        "/home/user/.local/state/nvim/sessions/8f2c1d.vim",
    };
    try testing.expect(try writeResumeReport(
        &writer,
        testing.allocator,
        token,
        74877,
        1795543200,
        &nvim_args,
        null,
    ));
    try testing.expectEqualStrings(
        "\x1b]7577;pid=74877:time=1795543200:argv=bnZpbQ==,LVM=," ++
            "L2hvbWUvdXNlci8ubG9jYWwvc3RhdGUvbnZpbS9zZXNzaW9ucy84ZjJjMWQudmlt:mac=" ++
            "9dbb99bfb856749a87563839d7ce9062818d78cf25909db93f309e0cd3b1909b\x1b\\",
        writer.buffered(),
    );

    writer = .fixed(&buf);
    const lazygit_args = [_][]const u8{"lazygit"};
    try testing.expect(try writeResumeReport(
        &writer,
        testing.allocator,
        token,
        74877,
        1795543200,
        &lazygit_args,
        "/home/user/src/project",
    ));
    try testing.expectEqualStrings(
        "\x1b]7577;pid=74877:time=1795543200:argv=bGF6eWdpdA==:" ++
            "cwd=L2hvbWUvdXNlci9zcmMvcHJvamVjdA==:mac=" ++
            "35cb909805c380336efd3689a125acc774a9dec8422a1d21492ebec06ca758e1\x1b\\",
        writer.buffered(),
    );
}

test "OSC 7577 rejects invalid tokens, commands, controls, and oversized reports" {
    var buf: [4096]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    const token = "dummy-token-replace-me";
    try testing.expect(!tokenValid("short"));
    try testing.expect(!tokenValid("1234567890123456789012!"));
    try testing.expect(tokenValid(token));

    const bad_token_args = [_][]const u8{"skink"};
    try testing.expect(!try writeResumeReport(
        &writer,
        testing.allocator,
        "short",
        1,
        1,
        &bad_token_args,
        null,
    ));
    const relative_args = [_][]const u8{"./run.sh"};
    try testing.expect(!try writeResumeReport(
        &writer,
        testing.allocator,
        token,
        1,
        1,
        &relative_args,
        null,
    ));
    const control_args = [_][]const u8{ "skink", "/tmp/a\nb" };
    try testing.expect(!try writeResumeReport(
        &writer,
        testing.allocator,
        token,
        1,
        1,
        &control_args,
        null,
    ));
    try testing.expectEqual(@as(usize, 0), writer.buffered().len);

    var long_path_buf: [1600]u8 = undefined;
    long_path_buf[0] = '/';
    for (long_path_buf[1..]) |*b| b.* = 'a';
    const long_args = [_][]const u8{ "skink", &long_path_buf };
    try testing.expect(!try writeResumeReport(
        &writer,
        testing.allocator,
        token,
        1,
        1,
        &long_args,
        null,
    ));
    try testing.expectEqual(@as(usize, 0), writer.buffered().len);
}
