//! Image header probing, decoding, and scaling for inline figures.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const image = @import("image");

const Document = @import("document.zig");

pub const Decoded = struct {
    pixels: []u8,
    width: u32,
    height: u32,
    allocator: Allocator,

    pub fn deinit(self: *Decoded) void {
        self.allocator.free(self.pixels);
        self.* = undefined;
    }
};

/// Read only the image header to learn its pixel dimensions.
pub fn probe(io: Io, ref: *const Document.ImageRef) ?Document.Dims {
    if (ref.dims) |dims| return dims;
    return switch (ref.source) {
        .path => |path| probePath(io, path),
        .data => |bytes| probeBytes(bytes),
    };
}

fn probePath(io: Io, path: []const u8) ?Document.Dims {
    var file = Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = file.reader(io, &buf);
    var decoder: image.Decoder = image.Decoder.initDetect(
        &reader.interface,
        .{ .seeker = image.Seeker.file(&reader) },
    ) catch return null;
    const config = decoder.decodeConfig() catch return null;
    if (config.width == 0 or config.height == 0) return null;
    return .{ .width = config.width, .height = config.height };
}

fn probeBytes(bytes: []const u8) ?Document.Dims {
    var reader: Io.Reader = .fixed(bytes);
    var decoder: image.Decoder = image.Decoder.initDetect(
        &reader,
        .{ .seeker = image.Seeker.fixed(&reader) },
    ) catch return null;
    const config = decoder.decodeConfig() catch return null;
    if (config.width == 0 or config.height == 0) return null;
    return .{ .width = config.width, .height = config.height };
}

/// Decode the first frame of the image to RGBA8.
pub fn decode(allocator: Allocator, io: Io, ref: *const Document.ImageRef) !Decoded {
    return switch (ref.source) {
        .path => |path| decodePath(allocator, io, path),
        .data => |bytes| decodeBytes(allocator, bytes),
    };
}

fn decodePath(allocator: Allocator, io: Io, path: []const u8) !Decoded {
    var file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buf: [8192]u8 = undefined;
    var reader = file.reader(io, &buf);
    var decoder: image.Decoder = try .initDetect(
        &reader.interface,
        .{ .seeker = image.Seeker.file(&reader) },
    );
    return decodeFrom(allocator, &decoder);
}

fn decodeBytes(allocator: Allocator, bytes: []const u8) !Decoded {
    if (bytes.len == 0) return error.EmptyImage;
    var reader: Io.Reader = .fixed(bytes);
    var decoder: image.Decoder = try .initDetect(
        &reader,
        .{ .seeker = image.Seeker.fixed(&reader) },
    );
    return decodeFrom(allocator, &decoder);
}

fn decodeFrom(allocator: Allocator, decoder: *image.Decoder) !Decoded {
    const config = try decoder.decodeConfig();
    const len = image.PixelBuffer.len(.rgba8, config.width, config.height) orelse
        return error.ImageTooLarge;
    const pixels = try allocator.alloc(u8, len);
    errdefer allocator.free(pixels);
    const work = try allocator.alloc(u8, config.work_len);
    defer allocator.free(work);
    const dst: image.PixelBuffer = try .init(pixels, .rgba8, config.width, config.height);
    _ = try decoder.decodeFrame(dst, work) orelse return error.NoFrames;
    return .{
        .pixels = pixels,
        .width = config.width,
        .height = config.height,
        .allocator = allocator,
    };
}

/// Resize RGBA8 pixels to fit a target cell grid. The caller owns the result.
pub fn scale(
    allocator: Allocator,
    src: *const Decoded,
    width: u32,
    height: u32,
) ![]u8 {
    if (width == 0 or height == 0) return &.{};
    const dst_len = image.PixelBuffer.len(.rgba8, width, height) orelse return error.ImageTooLarge;
    const dst_pixels = try allocator.alloc(u8, dst_len);
    errdefer allocator.free(dst_pixels);
    const src_buf: image.PixelBuffer = try .init(src.pixels, .rgba8, src.width, src.height);
    const dst_buf: image.PixelBuffer = try .init(dst_pixels, .rgba8, width, height);
    const opts: image.resize.Options = .{ .filter = .default, .colorspace = .linear };
    const work_len = image.resize.workLen(
        .rgba8,
        width,
        height,
        .rgba8,
        src.width,
        src.height,
        opts,
    ) orelse return error.ImageTooLarge;
    const work = try allocator.alloc(u8, work_len);
    defer allocator.free(work);
    try image.resize.resize(dst_buf, src_buf, work, opts);
    return dst_pixels;
}

test "probe and decode a generated png" {
    var pixels: [8 * 8 * 3]u8 = undefined;
    for (0..8 * 8) |i| pixels[i * 3 ..][0..3].* = .{ 200, 40, 10 };
    const src: image.PixelBuffer = try .init(&pixels, .rgb8, 8, 8);
    const work = try testing.allocator.alloc(u8, image.png.workLen(.{}, 8, 8).?);
    defer testing.allocator.free(work);
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try image.png.encode(&out.writer, src, .{}, work);
    const png = out.written();

    const ref: Document.ImageRef = .{
        .source = .{ .data = png },
        .alt = "red",
    };
    const dims = probe(testing.io, &ref).?;
    try testing.expectEqual(@as(u32, 8), dims.width);
    try testing.expectEqual(@as(u32, 8), dims.height);

    var decoded = try decode(testing.allocator, testing.io, &ref);
    defer decoded.deinit();
    try testing.expectEqual(@as(usize, 8 * 8 * 4), decoded.pixels.len);
    try testing.expectEqual([4]u8{ 200, 40, 10, 255 }, decoded.pixels[0..4].*);

    const scaled = try scale(testing.allocator, &decoded, 4, 4);
    defer testing.allocator.free(scaled);
    try testing.expectEqual(@as(usize, 4 * 4 * 4), scaled.len);
}
