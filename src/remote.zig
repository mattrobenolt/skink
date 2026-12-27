//! Remote image fetching and the per-viewer response cache.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;
const build_options = @import("build_options");

pub const max_body_bytes = 16 * 1024 * 1024;
pub const max_cache_bytes = 64 * 1024 * 1024;
pub const timeout_ms = 10_000;

pub const EntryState = enum { pending, ready, failed };

const Entry = struct {
    state: EntryState = .pending,
    bytes: ?[]u8 = null,
};

/// Maps a remote URL to its fetched bytes. Keys and values belong to the cache.
pub const Cache = struct {
    gpa: Allocator,
    entries: std.StringHashMapUnmanaged(Entry),
    total_bytes: usize,

    pub fn init(gpa: Allocator) Cache {
        return .{ .gpa = gpa, .entries = .empty, .total_bytes = 0 };
    }

    pub fn deinit(self: *Cache) void {
        var iter = self.entries.iterator();
        while (iter.next()) |kv| {
            self.gpa.free(kv.key_ptr.*);
            if (kv.value_ptr.bytes) |bytes| self.gpa.free(bytes);
        }
        self.entries.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn lookup(self: *const Cache, url: []const u8) ?[]const u8 {
        const entry = self.entries.get(url) orelse return null;
        if (entry.state != .ready) return null;
        return entry.bytes;
    }

    pub fn state(self: *const Cache, url: []const u8) ?EntryState {
        const entry = self.entries.get(url) orelse return null;
        return entry.state;
    }

    pub fn pendingCount(self: *const Cache) usize {
        var count: usize = 0;
        var iter = self.entries.iterator();
        while (iter.next()) |kv| {
            if (kv.value_ptr.state == .pending) count += 1;
        }
        return count;
    }

    /// Mark a URL pending when it has no entry yet. Returns true when new work
    /// is needed.
    pub fn request(self: *Cache, url: []const u8) bool {
        if (self.entries.contains(url)) return false;
        const key = self.gpa.dupe(u8, url) catch return false;
        self.entries.put(self.gpa, key, .{ .state = .pending }) catch {
            self.gpa.free(key);
            return false;
        };
        return true;
    }

    pub fn complete(self: *Cache, url: []const u8, bytes: []u8) void {
        const entry = self.entries.getPtr(url) orelse {
            self.gpa.free(bytes);
            return;
        };
        if (self.total_bytes + bytes.len > max_cache_bytes) {
            self.gpa.free(bytes);
            entry.state = .failed;
            return;
        }
        if (entry.bytes) |old| self.gpa.free(old);
        entry.bytes = bytes;
        entry.state = .ready;
        self.total_bytes += bytes.len;
    }

    pub fn fail(self: *Cache, url: []const u8) void {
        const entry = self.entries.getPtr(url) orelse return;
        entry.state = .failed;
    }
};

pub const FetchOutcome = struct {
    bytes: ?[]u8,
    err: ?anyerror,
};

const BodyWriter = struct {
    gpa: Allocator,
    max: usize,
    too_large: bool = false,
    out_of_memory: bool = false,
    writer: Io.Writer = undefined,

    fn init(self: *BodyWriter, gpa: Allocator, max: usize) void {
        self.* = .{
            .gpa = gpa,
            .max = max,
            .writer = .{
                .vtable = &.{
                    .drain = drain,
                    .flush = noopFlush,
                    .rebase = growingRebase,
                },
                .buffer = &.{},
            },
        };
    }

    fn deinit(self: *BodyWriter) void {
        if (self.writer.buffer.len > 0) {
            self.gpa.rawFree(self.writer.buffer, .of(u8), @returnAddress());
        }
        self.* = undefined;
    }

    fn written(self: *const BodyWriter) []const u8 {
        return self.writer.buffer[0..self.writer.end];
    }

    fn noopFlush(_: *Io.Writer) Io.Writer.Error!void {}

    fn grow(self: *BodyWriter, w: *Io.Writer, needed: usize) Io.Writer.Error!void {
        if (w.buffer.len >= needed) return;
        const limit = self.max + 1;
        if (needed > limit) {
            self.too_large = true;
            return error.WriteFailed;
        }
        var capacity = if (w.buffer.len == 0) 4096 else w.buffer.len * 2;
        capacity = @min(limit, @max(capacity, needed));
        if (w.buffer.len > 0) {
            if (self.gpa.rawRemap(w.buffer, .of(u8), capacity, @returnAddress())) |new| {
                w.buffer = new[0..capacity];
                return;
            }
        }
        const new = self.gpa.rawAlloc(capacity, .of(u8), @returnAddress()) orelse {
            self.out_of_memory = true;
            return error.WriteFailed;
        };
        if (w.end > 0) @memcpy(new[0..w.end], w.buffer[0..w.end]);
        if (w.buffer.len > 0) self.gpa.rawFree(w.buffer, .of(u8), @returnAddress());
        w.buffer = new[0..capacity];
    }

    fn growingRebase(
        w: *Io.Writer,
        preserve: usize,
        minimum_len: usize,
    ) Io.Writer.Error!void {
        const self: *BodyWriter = @alignCast(@fieldParentPtr("writer", w));
        try self.grow(w, @max(w.end, preserve) + minimum_len);
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *BodyWriter = @alignCast(@fieldParentPtr("writer", w));
        const total = Io.Writer.countSplat(data, splat);
        if (total == 0) return 0;
        if (total > self.max -| w.end) {
            self.too_large = true;
            return error.WriteFailed;
        }
        try self.grow(w, w.end + total);
        for (data[0 .. data.len - 1]) |chunk| {
            @memcpy(w.buffer[w.end..][0..chunk.len], chunk);
            w.end += chunk.len;
        }
        const last = data[data.len - 1];
        var i: usize = 0;
        while (i < splat) : (i += 1) {
            @memcpy(w.buffer[w.end..][0..last.len], last);
            w.end += last.len;
        }
        return total;
    }
};

pub fn fetch(
    gpa: Allocator,
    client: *std.http.Client,
    url: []const u8,
) ![]u8 {
    var body: BodyWriter = undefined;
    body.init(gpa, max_body_bytes);
    defer body.deinit();
    var ua_buf: [64]u8 = undefined;
    const user_agent = mem.print(&ua_buf, "skink/{s}", .{build_options.version}) catch "skink";
    const headers = [_]std.http.Header{
        .{ .name = "user-agent", .value = user_agent },
        .{ .name = "accept", .value = "image/*,*/*;q=0.8" },
    };
    const result = client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &body.writer,
        .extra_headers = &headers,
    }) catch |err| {
        if (err == error.WriteFailed) {
            if (body.out_of_memory) return error.OutOfMemory;
            if (body.too_large) return error.ResponseTooLarge;
        }
        return err;
    };
    if (result.status.class() != .success) return error.HttpStatus;
    if (body.too_large or body.writer.end > body.max) return error.ResponseTooLarge;
    if (body.writer.end == 0) return &.{};
    return gpa.dupe(u8, body.written());
}

test "cache takes ownership and deduplicates URLs" {
    var cache: Cache = .init(testing.allocator);
    defer cache.deinit();
    try testing.expect(cache.request("https://example.com/a.png"));
    try testing.expect(!cache.request("https://example.com/a.png"));
    try testing.expectEqual(@as(?EntryState, .pending), cache.state("https://example.com/a.png"));
    try testing.expectEqual(@as(usize, 1), cache.pendingCount());
    const bytes = try testing.allocator.dupe(u8, "image");
    cache.complete("https://example.com/a.png", bytes);
    try testing.expectEqual(@as(usize, 0), cache.pendingCount());
    try testing.expectEqualStrings("image", cache.lookup("https://example.com/a.png").?);
}

test "body writer rejects a body over the limit" {
    var body: BodyWriter = undefined;
    body.init(testing.allocator, 4);
    defer body.deinit();
    try body.writer.writeAll("abcd");
    try testing.expectError(error.WriteFailed, body.writer.writeAll("ef"));
    try testing.expect(body.too_large);
    try testing.expectEqualStrings("abcd", body.written());
}
