//! Run a TUI in a 120x40 pty, answer the terminal queries it sends, and exit
//! when the first frame is painted. `just compare` wraps this in hyperfine.
//!
//! Replies cover the queries skink, leaf, and glow send at startup: OSC 4,
//! 10, 11, and 12 colors, device attributes, cursor position and status, cell
//! size, kitty keyboard and graphics queries, and color-scheme queries. Set
//! PAINT_VERBOSE=1 to print first-byte and first-frame times in milliseconds.

const std = @import("std");
const ascii = std.ascii;
const Io = std.Io;
const mem = std.mem;
const posix = std.posix;
const winsize = posix.winsize;
const process = std.process;

const sys = struct {
    extern "c" fn forkpty(
        amaster: *c_int,
        name: ?[*]u8,
        termp: ?*const std.c.termios,
        winp: ?*const winsize,
    ) c_int;
    extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn _exit(status: c_int) noreturn;
    extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
    extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
    extern "c" fn kill(pid: c_int, sig: c_int) c_int;
    extern "c" fn waitpid(pid: c_int, status: *c_int, options: c_int) c_int;
};

const Mode = enum { normal, esc, csi, osc, apc, dcs, terminator };

const Parser = struct {
    fd: c_int,
    mode: Mode = .normal,
    seq: Mode = .normal,
    buf: [4096]u8 = undefined,
    len: usize = 0,
    content: bool = false,
    frame_end: bool = false,
    first_ns: i96 = 0,
    last_ns: i96 = 0,
    bytes: usize = 0,

    fn replyFd(fd: c_int, text: []const u8) void {
        _ = sys.write(fd, text.ptr, text.len);
    }

    fn replyFmt(fd: c_int, comptime format: []const u8, args: anytype) void {
        var buf: [128]u8 = undefined;
        const text = mem.print(&buf, format, args) catch return;
        replyFd(fd, text);
    }
};

fn elapsedNs(io: Io, start: Io.Timestamp) i96 {
    return start.durationTo(.now(io, .awake)).nanoseconds;
}

fn handleCsi(p: *Parser) void {
    if (p.len == 0) return;
    const final = p.buf[p.len - 1];
    const params = p.buf[0 .. p.len - 1];
    if (final == 'u' and mem.findScalar(u8, params, '?') != null) {
        Parser.replyFd(p.fd, "\x1b[?0u");
    } else if (final == 'c') {
        Parser.replyFd(p.fd, "\x1b[?62;22c");
    } else if (final == 'n' and mem.eql(u8, params, "6")) {
        Parser.replyFd(p.fd, "\x1b[1;1R");
    } else if (final == 'n' and mem.eql(u8, params, "5")) {
        Parser.replyFd(p.fd, "\x1b[0n");
    } else if (final == 'n' and mem.eql(u8, params, "?996")) {
        Parser.replyFd(p.fd, "\x1b[?997;1n");
    } else if (final == 't' and mem.eql(u8, params, "16")) {
        Parser.replyFd(p.fd, "\x1b[6;16;8t");
    } else if (final == 'q' and mem.eql(u8, params, ">0")) {
        Parser.replyFd(p.fd, "\x1bP>|ghostty 1.0\x1b\\");
    } else if (final == 'l' and mem.find(u8, params, "?2026") != null) {
        p.frame_end = true;
    }
}

fn handleOsc(p: *Parser) void {
    const payload = p.buf[0..p.len];
    if (mem.startsWith(u8, payload, "10;?")) {
        Parser.replyFd(p.fd, "\x1b]10;rgb:c5c5/c8c8/c6c6\x1b\\");
    } else if (mem.startsWith(u8, payload, "11;?")) {
        Parser.replyFd(p.fd, "\x1b]11;rgb:1d1d/1f1f/2121\x1b\\");
    } else if (mem.startsWith(u8, payload, "12;?")) {
        Parser.replyFd(p.fd, "\x1b]12;rgb:c5c5/c8c8/c6c6\x1b\\");
    } else if (mem.startsWith(u8, payload, "4;")) {
        const semi = mem.findScalarPos(u8, payload, 2, ';') orelse return;
        Parser.replyFmt(p.fd, "\x1b]4;{s};rgb:8080/8080/8080\x1b\\", .{payload[2..semi]});
    }
}

fn handleApc(p: *Parser) void {
    const payload = p.buf[0..p.len];
    if (mem.find(u8, payload, "a=q") == null) return;
    var id: []const u8 = "1";
    if (mem.find(u8, payload, "i=")) |at| {
        const rest = payload[at + 2 ..];
        var end: usize = 0;
        while (end < rest.len and ascii.isDigit(rest[end])) : (end += 1) {}
        if (end > 0) id = rest[0..end];
    }
    Parser.replyFmt(p.fd, "\x1b_Gi={s};OK\x1b\\", .{id});
}

fn appendByte(p: *Parser, c: u8) void {
    if (p.len < p.buf.len) {
        p.buf[p.len] = c;
        p.len += 1;
    }
}

fn feedByte(p: *Parser, c: u8) void {
    switch (p.mode) {
        .normal => {
            if (c == 0x1b) {
                p.mode = .esc;
            } else if (c >= 0x20 and c != 0x7f) {
                p.content = true;
            }
        },
        .esc => switch (c) {
            '[' => {
                p.mode = .csi;
                p.len = 0;
            },
            ']' => {
                p.mode = .osc;
                p.seq = .osc;
                p.len = 0;
            },
            '_' => {
                p.mode = .apc;
                p.seq = .apc;
                p.len = 0;
            },
            'P' => {
                p.mode = .dcs;
                p.seq = .dcs;
                p.len = 0;
            },
            0x1b => p.mode = .esc,
            else => p.mode = .normal,
        },
        .csi => {
            appendByte(p, c);
            if (c >= 0x40 and c <= 0x7e) {
                handleCsi(p);
                p.mode = .normal;
            }
        },
        .osc => {
            if (c == 0x07) {
                handleOsc(p);
                p.mode = .normal;
            } else if (c == 0x1b) {
                p.mode = .terminator;
            } else {
                appendByte(p, c);
            }
        },
        .apc, .dcs => {
            if (c == 0x1b) {
                p.mode = .terminator;
            } else {
                appendByte(p, c);
            }
        },
        .terminator => {
            if (c == '\\') {
                switch (p.seq) {
                    .osc => handleOsc(p),
                    .apc => handleApc(p),
                    else => {},
                }
            }
            p.mode = .normal;
        },
    }
}

fn feed(p: *Parser, chunk: []const u8) void {
    for (chunk) |c| feedByte(p, c);
}

fn stopChild(pid: c_int) void {
    _ = sys.kill(-pid, 9);
    _ = sys.kill(pid, 9);
    var status: c_int = 0;
    _ = sys.waitpid(pid, &status, 0);
}

pub fn main(init: process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();

    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.skip();
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    defer argv.deinit(gpa);
    while (args.next()) |arg| {
        const z = try arena.dupeSentinel(u8, arg, 0);
        try argv.append(gpa, z.ptr);
    }
    if (argv.items.len == 0) {
        std.debug.print("usage: paint command [args...]\n", .{});
        process.exit(2);
    }
    try argv.append(gpa, null);
    const argv_z: [*:null]const ?[*:0]const u8 = @ptrCast(argv.items.ptr);
    const program = argv.items[0].?;

    const ws: winsize = .{ .row = 40, .col = 120, .xpixel = 1200, .ypixel = 800 };
    var master: c_int = -1;
    const pid = sys.forkpty(&master, null, null, &ws);
    if (pid < 0) {
        std.debug.print("forkpty failed\n", .{});
        process.exit(2);
    }
    if (pid == 0) {
        _ = sys.setenv("TERM", "xterm-256color", 1);
        _ = sys.setenv("COLORTERM", "truecolor", 1);
        _ = sys.execvp(program, argv_z);
        sys._exit(127);
    }

    var parser: Parser = .{ .fd = master };
    const start: Io.Timestamp = .now(io, .awake);
    while (true) {
        if (elapsedNs(io, start) > 12_000_000_000) {
            stopChild(pid);
            process.exit(3);
        }
        var fds = [_]posix.pollfd{.{
            .fd = master,
            .events = posix.POLL.IN,
            .revents = 0,
        }};
        const ready = posix.poll(&fds, 1) catch 0;
        if (ready > 0 and (fds[0].revents & posix.POLL.IN) != 0) {
            var chunk: [65536]u8 = undefined;
            const n = sys.read(master, &chunk, chunk.len);
            if (n <= 0) break;
            const now = elapsedNs(io, start);
            if (parser.first_ns == 0) parser.first_ns = now;
            parser.last_ns = now;
            parser.bytes += @intCast(n);
            feed(&parser, chunk[0..@intCast(n)]);
            if (parser.content and parser.frame_end) break;
        }
        if (parser.content and parser.last_ns != 0 and
            elapsedNs(io, start) - parser.last_ns > 3_000_000 and !parser.frame_end) break;
    }

    stopChild(pid);
    if (init.environ_map.get("PAINT_VERBOSE") != null) {
        const first_ms: f64 = @as(f64, @floatFromInt(parser.first_ns)) / 1e6;
        const settled_ms: f64 = @as(f64, @floatFromInt(parser.last_ns)) / 1e6;
        std.debug.print("first={d:.2}ms settled={d:.2}ms bytes={d}\n", .{
            first_ms,
            settled_ms,
            parser.bytes,
        });
    }
    process.exit(if (parser.content) 0 else 4);
}
