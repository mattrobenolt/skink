//! Native file-change notification for the open document.
//!
//! Linux uses inotify on the parent directory so in-place writes and atomic
//! replacements both report the document name. macOS uses kqueue vnode filters
//! on the parent directory and the document itself because directory events do
//! not identify the entry that changed.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = std.mem.Allocator;
const posix = std.posix;
const testing = std.testing;
const builtin = @import("builtin");

pub const Watcher = struct {
    impl: Impl,

    pub fn init(gpa: Allocator, io: Io, path: []const u8) !Watcher {
        return .{ .impl = try Impl.init(gpa, io, path) };
    }

    pub fn deinit(self: *Watcher) void {
        self.impl.deinit();
        self.* = undefined;
    }

    pub fn changed(self: *Watcher) bool {
        return self.impl.changed();
    }
};

const Impl = switch (builtin.os.tag) {
    .linux => Linux,
    .macos => Mac,
    else => Unsupported,
};

fn ignoreErr(_: anyerror) void {}

const Linux = struct {
    const linux = std.os.linux;

    gpa: Allocator,
    fd: posix.fd_t,
    name: []u8,

    const in = struct {
        const close_write: u32 = 0x0000_0008;
        const moved_from: u32 = 0x0000_0040;
        const moved_to: u32 = 0x0000_0080;
        const create: u32 = 0x0000_0100;
        const delete: u32 = 0x0000_0200;
        const delete_self: u32 = 0x0000_0400;
        const move_self: u32 = 0x0000_0800;
        const attrib: u32 = 0x0000_0004;
        const ignored: u32 = 0x0000_8000;
        const q_overflow: u32 = 0x0000_4000;
        const nonblock: u32 = 0o0004000;
        const cloexec: u32 = 0o2000000;
    };

    const watch_mask: u32 = in.close_write |
        in.moved_from |
        in.moved_to |
        in.create |
        in.delete |
        in.attrib |
        in.delete_self |
        in.move_self;

    fn init(gpa: Allocator, _: Io, path: []const u8) !Linux {
        const dir_path = Io.Dir.path.dirname(path) orelse ".";
        const base = Io.Dir.path.basename(path);
        if (base.len == 0) return error.InvalidPath;
        const dir_z = posix.toPosixPath(dir_path) catch return error.InvalidPath;
        const raw_fd = linux.inotify_init1(in.nonblock | in.cloexec);
        if (posix.errno(raw_fd) != .SUCCESS) return error.WatchInitFailed;
        const fd: posix.fd_t = @intCast(raw_fd);
        errdefer _ = linux.close(fd);
        const raw_wd = linux.inotify_add_watch(fd, &dir_z, watch_mask);
        if (posix.errno(raw_wd) != .SUCCESS) return error.WatchInitFailed;
        const name = try gpa.dupe(u8, base);
        return .{ .gpa = gpa, .fd = fd, .name = name };
    }

    fn deinit(self: *Linux) void {
        _ = linux.close(self.fd);
        self.gpa.free(self.name);
        self.* = undefined;
    }

    fn changed(self: *Linux) bool {
        const event_size = @sizeOf(linux.inotify_event);
        var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
        var found = false;
        while (true) {
            const n = posix.read(self.fd, &buf) catch |err| switch (err) {
                error.WouldBlock => break,
                else => break,
            };
            if (n == 0) break;
            var offset: usize = 0;
            while (offset + event_size <= n) {
                const event: *const linux.inotify_event =
                    @ptrCast(@alignCast(&buf[offset]));
                const step = event_size + @as(usize, event.len);
                if (step > n - offset) break;
                found = found or self.matches(event);
                offset += step;
            }
        }
        return found;
    }

    fn matches(self: *const Linux, event: *const linux.inotify_event) bool {
        if (event.mask & in.q_overflow != 0) return true;
        if (event.mask & (in.delete_self | in.move_self | in.ignored) != 0 and
            event.getName() == null) return true;
        const name = event.getName() orelse return false;
        return mem.eql(u8, name, self.name);
    }
};

const Mac = struct {
    gpa: Allocator,
    io: Io,
    kq: posix.fd_t,
    dir: Io.Dir,
    file: ?Io.File = null,
    path: []u8,

    const dir_udata: usize = 1;
    const file_udata: usize = 2;
    const dir_fflags: u32 = std.c.NOTE.WRITE |
        std.c.NOTE.RENAME |
        std.c.NOTE.DELETE |
        std.c.NOTE.ATTRIB;
    const file_fflags: u32 = std.c.NOTE.WRITE |
        std.c.NOTE.EXTEND |
        std.c.NOTE.ATTRIB |
        std.c.NOTE.RENAME |
        std.c.NOTE.DELETE;

    fn init(gpa: Allocator, io: Io, path: []const u8) !Mac {
        const dir_path = Io.Dir.path.dirname(path) orelse ".";
        const dir = try Io.Dir.cwd().openDir(io, dir_path, .{});
        errdefer dir.close(io);
        const owned_path = try gpa.dupe(u8, path);
        errdefer gpa.free(owned_path);
        const kq = std.c.kqueue();
        if (kq < 0) return error.WatchInitFailed;
        errdefer _ = std.c.close(kq);
        var mac: Mac = .{
            .gpa = gpa,
            .io = io,
            .kq = kq,
            .dir = dir,
            .path = owned_path,
        };
        try mac.register(dir.handle, dir_udata, dir_fflags, std.c.EV.ADD | std.c.EV.CLEAR);
        mac.reopenFile();
        return mac;
    }

    fn deinit(self: *Mac) void {
        self.closeFile();
        self.dir.close(self.io);
        _ = std.c.close(self.kq);
        self.gpa.free(self.path);
        self.* = undefined;
    }

    fn changed(self: *Mac) bool {
        var events: [8]posix.Kevent = undefined;
        const timeout: posix.timespec = .{ .sec = 0, .nsec = 0 };
        const count = Io.Kqueue.kevent(self.kq, &.{}, &events, &timeout) catch |err| {
            ignoreErr(err);
            return false;
        };
        if (count == 0) return false;
        // Directory vnode events name no entry, so any event checks the file
        // metadata and refreshes the file watch for atomic replacements.
        self.reopenFile();
        return true;
    }

    fn register(
        self: *Mac,
        fd: posix.fd_t,
        udata: usize,
        fflags: u32,
        flags: u16,
    ) !void {
        var change: [1]posix.Kevent = .{.{
            .ident = @intCast(fd),
            .filter = std.c.EVFILT.VNODE,
            .flags = flags,
            .fflags = fflags,
            .data = 0,
            .udata = udata,
        }};
        _ = Io.Kqueue.kevent(self.kq, &change, &.{}, null) catch |err| {
            ignoreErr(err);
            return error.WatchInitFailed;
        };
    }

    fn reopenFile(self: *Mac) void {
        self.closeFile();
        const file = Io.Dir.cwd().openFile(self.io, self.path, .{}) catch return;
        self.register(
            file.handle,
            file_udata,
            file_fflags,
            std.c.EV.ADD | std.c.EV.CLEAR,
        ) catch {
            file.close(self.io);
            return;
        };
        self.file = file;
    }

    fn closeFile(self: *Mac) void {
        const file = self.file orelse return;
        var change: [1]posix.Kevent = .{.{
            .ident = @intCast(file.handle),
            .filter = std.c.EVFILT.VNODE,
            .flags = std.c.EV.DELETE,
            .fflags = 0,
            .data = 0,
            .udata = file_udata,
        }};
        _ = Io.Kqueue.kevent(self.kq, &change, &.{}, null) catch |err| ignoreErr(err);
        file.close(self.io);
        self.file = null;
    }
};

const Unsupported = struct {
    fn init(_: Allocator, _: Io, _: []const u8) !Unsupported {
        return error.WatchUnsupported;
    }

    fn deinit(self: *Unsupported) void {
        self.* = undefined;
    }

    fn changed(_: *Unsupported) bool {
        return false;
    }
};

fn waitForChange(watcher: *Watcher, io: Io) !void {
    var waited: usize = 0;
    while (waited < 100) : (waited += 1) {
        if (watcher.changed()) return;
        io.sleep(.fromMilliseconds(10), .awake) catch return error.TestUnexpectedResult;
    }
    return error.TestUnexpectedResult;
}

test "watcher reports file changes" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) {
        return error.SkipZigTest;
    }
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.md", .data = "one" });
    const path = try tmp.dir.realPathFileAlloc(
        io,
        "doc.md",
        testing.allocator,
    );
    defer testing.allocator.free(path);
    var watcher: Watcher = try .init(testing.allocator, io, path);
    defer watcher.deinit();
    try testing.expect(!watcher.changed());
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.md", .data = "two" });
    try waitForChange(&watcher, io);
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.tmp", .data = "three" });
    try tmp.dir.rename("doc.tmp", tmp.dir, "doc.md", io);
    try waitForChange(&watcher, io);
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.md", .data = "four" });
    try waitForChange(&watcher, io);
}
