//! Image header probing, decoding, and scaling for inline figures.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const image = @import("image");
const svg = @import("svg");

const Document = @import("document.zig");

const svg_bytes_max = 256 * 1024;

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

/// Read only the image header to learn its display dimensions.
pub fn probe(
    gpa: Allocator,
    io: Io,
    ref: *const Document.ImageRef,
    dark: bool,
) ?Document.Dims {
    const intrinsic = probeSource(gpa, io, ref.sourceFor(dark)) orelse return null;
    return applyDisplaySize(intrinsic, ref.width_hint, ref.height_hint);
}

fn probeSource(gpa: Allocator, io: Io, source: Document.ImageSource) ?Document.Dims {
    return switch (source) {
        .path => |path| probePath(gpa, io, path),
        .data => |bytes| probeBytes(bytes),
    };
}

fn applyDisplaySize(
    dims: Document.Dims,
    width_hint: ?u32,
    height_hint: ?u32,
) Document.Dims {
    const iw: u64 = dims.width;
    const ih: u64 = dims.height;
    if (iw == 0 or ih == 0) return dims;
    const width = if (width_hint) |value| if (value > 0) value else null else null;
    const height = if (height_hint) |value| if (value > 0) value else null else null;
    if (width != null and height != null) {
        return .{ .width = width.?, .height = height.? };
    }
    if (width) |w| return .{ .width = w, .height = scaledDimension(w, ih, iw) };
    if (height) |h| return .{ .width = scaledDimension(h, iw, ih), .height = h };
    return dims;
}

fn scaledDimension(value: u32, numerator: u64, denominator: u64) u32 {
    const product: u128 = @as(u128, value) * numerator;
    const rounded = (product + denominator / 2) / denominator;
    if (rounded == 0) return 1;
    if (rounded > std.math.maxInt(u32)) return std.math.maxInt(u32);
    return @intCast(rounded);
}

fn probePath(gpa: Allocator, io: Io, path: []const u8) ?Document.Dims {
    var file = Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = file.reader(io, &buf);
    var decoder: image.Decoder = image.Decoder.initDetect(
        &reader.interface,
        .{ .seeker = image.Seeker.file(&reader) },
    ) catch return probeSvgPath(gpa, io, path);
    const config = decoder.decodeConfig() catch return null;
    if (config.width == 0 or config.height == 0) return null;
    return .{ .width = config.width, .height = config.height };
}

fn probeSvgPath(gpa: Allocator, io: Io, path: []const u8) ?Document.Dims {
    const bytes = Io.Dir.cwd().readFileAlloc(
        io,
        path,
        gpa,
        .limited(svg_bytes_max),
    ) catch return null;
    defer gpa.free(bytes);
    return svgDims(bytes);
}

fn probeBytes(bytes: []const u8) ?Document.Dims {
    if (findSvgRoot(bytes) != null) return svgDims(bytes);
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
pub fn decode(
    allocator: Allocator,
    io: Io,
    ref: *const Document.ImageRef,
    current_color: u32,
    dark: bool,
) !Decoded {
    return switch (ref.sourceFor(dark)) {
        .path => |path| decodePath(allocator, io, path, current_color),
        .data => |bytes| decodeBytes(allocator, bytes, current_color),
    };
}

fn decodePath(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    current_color: u32,
) !Decoded {
    var file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buf: [8192]u8 = undefined;
    var reader = file.reader(io, &buf);
    var decoder: image.Decoder = image.Decoder.initDetect(
        &reader.interface,
        .{ .seeker = image.Seeker.file(&reader) },
    ) catch return decodeSvgPath(allocator, io, path, current_color);
    return decodeFrom(allocator, &decoder);
}

fn decodeBytes(
    allocator: Allocator,
    bytes: []const u8,
    current_color: u32,
) !Decoded {
    if (findSvgRoot(bytes) != null) return decodeSvgBytes(allocator, bytes, current_color);
    if (bytes.len == 0) return error.EmptyImage;
    var reader: Io.Reader = .fixed(bytes);
    var decoder: image.Decoder = try .initDetect(
        &reader,
        .{ .seeker = image.Seeker.fixed(&reader) },
    );
    return decodeFrom(allocator, &decoder);
}

fn decodeSvgPath(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    current_color: u32,
) !Decoded {
    const bytes = try Io.Dir.cwd().readFileAlloc(
        io,
        path,
        allocator,
        .limited(svg_bytes_max),
    );
    defer allocator.free(bytes);
    return decodeSvgBytes(allocator, bytes, current_color);
}

fn decodeSvgBytes(
    allocator: Allocator,
    bytes: []const u8,
    current_color: u32,
) !Decoded {
    const size = svgViewport(bytes) orelse return error.InvalidSvg;
    const target = svgRenderSize(size);
    const len = target.width * target.height * 4;
    const pixels = try allocator.alloc(u8, len);
    errdefer allocator.free(pixels);
    const scratch = try allocator.create(svg.Scratch);
    defer allocator.destroy(scratch);
    try svg.render(bytes, scratch, target.width, target.height, pixels, current_color);
    premulBgraToRgba(pixels);
    return .{
        .pixels = pixels,
        .width = @intCast(target.width),
        .height = @intCast(target.height),
        .allocator = allocator,
    };
}

const SvgSize = struct {
    width: f64,
    height: f64,
};

const RenderSize = struct {
    width: usize,
    height: usize,
};

fn svgRenderSize(size: SvgSize) RenderSize {
    const side: f64 = @floatFromInt(svg.side_max);
    const factor = side / @max(size.width, size.height);
    const w = @max(@as(f64, 1), @min(side, @round(size.width * factor)));
    const h = @max(@as(f64, 1), @min(side, @round(size.height * factor)));
    return .{ .width = @intFromFloat(w), .height = @intFromFloat(h) };
}

fn svgDims(bytes: []const u8) ?Document.Dims {
    const size = svgViewport(bytes) orelse return null;
    const w = @ceil(size.width);
    const h = @ceil(size.height);
    if (!(w >= 1 and h >= 1 and w <= @as(f64, @floatFromInt(std.math.maxInt(u32))))) return null;
    if (!(h <= @as(f64, @floatFromInt(std.math.maxInt(u32))))) return null;
    return .{ .width = @intFromFloat(w), .height = @intFromFloat(h) };
}

fn svgViewport(bytes: []const u8) ?SvgSize {
    const root = findSvgRoot(bytes) orelse return null;
    var view_box: ?[]const u8 = null;
    var width_text: ?[]const u8 = null;
    var height_text: ?[]const u8 = null;
    var i: usize = 1;
    while (i < root.len and !isTagSpace(root[i]) and root[i] != '>' and
        root[i] != '/') : (i += 1)
    {}
    while (i < root.len) {
        while (i < root.len and isTagSpace(root[i])) : (i += 1) {}
        if (i >= root.len or root[i] == '>' or root[i] == '/') break;
        const name_start = i;
        while (i < root.len and !isTagSpace(root[i]) and root[i] != '=' and
            root[i] != '>' and root[i] != '/') : (i += 1)
        {}
        const name = root[name_start..i];
        while (i < root.len and isTagSpace(root[i])) : (i += 1) {}
        if (i >= root.len or root[i] != '=') break;
        i += 1;
        while (i < root.len and isTagSpace(root[i])) : (i += 1) {}
        var value: []const u8 = "";
        if (i < root.len and (root[i] == '"' or root[i] == '\'')) {
            const quote = root[i];
            i += 1;
            const start = i;
            while (i < root.len and root[i] != quote) : (i += 1) {}
            if (i >= root.len) return null;
            value = root[start..i];
            i += 1;
        } else {
            const start = i;
            while (i < root.len and !isTagSpace(root[i]) and root[i] != '>') : (i += 1) {}
            value = root[start..i];
        }
        if (mem.eql(u8, name, "viewBox")) {
            view_box = value;
        } else if (mem.eql(u8, name, "width")) {
            width_text = value;
        } else if (mem.eql(u8, name, "height")) {
            height_text = value;
        }
    }
    if (view_box) |box| return parseViewBox(box);
    const width = parseLength(width_text orelse return null) orelse return null;
    const height = parseLength(height_text orelse return null) orelse return null;
    if (!(width > 0 and height > 0)) return null;
    return .{ .width = width, .height = height };
}

fn parseViewBox(text: []const u8) ?SvgSize {
    var tokens = mem.tokenizeAny(u8, text, " \t\r\n,");
    var values: [4]f64 = undefined;
    for (&values) |*value| {
        value.* = parseNumber(tokens.next() orelse return null) orelse return null;
    }
    if (tokens.next() != null) return null;
    if (!(values[2] > 0 and values[3] > 0)) return null;
    return .{ .width = values[2], .height = values[3] };
}

fn parseLength(text: []const u8) ?f64 {
    const trimmed = mem.trim(u8, text, " \t\r\n");
    const units = [_]struct { suffix: []const u8, scale: f64 }{
        .{ .suffix = "px", .scale = 1 },
        .{ .suffix = "pt", .scale = 96.0 / 72.0 },
        .{ .suffix = "pc", .scale = 16 },
        .{ .suffix = "in", .scale = 96 },
        .{ .suffix = "cm", .scale = 96.0 / 2.54 },
        .{ .suffix = "mm", .scale = 96.0 / 25.4 },
        .{ .suffix = "q", .scale = 96.0 / 101.6 },
    };
    for (units) |unit| {
        if (mem.endsWith(u8, trimmed, unit.suffix)) {
            const number_text = trimmed[0 .. trimmed.len - unit.suffix.len];
            const number = parseNumber(number_text) orelse return null;
            const result = number * unit.scale;
            return if (result > 0) result else null;
        }
    }
    return parseNumber(trimmed);
}

fn parseNumber(text: []const u8) ?f64 {
    const trimmed = mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return null;
    const value = std.fmt.parseFloat(f64, trimmed) catch return null;
    return if (std.math.isFinite(value)) value else null;
}

fn isTagSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn findSvgRoot(bytes: []const u8) ?[]const u8 {
    var i: usize = 0;
    if (mem.startsWith(u8, bytes, "\xef\xbb\xbf")) i = 3;
    while (i < bytes.len) {
        while (i < bytes.len and isTagSpace(bytes[i])) : (i += 1) {}
        if (i >= bytes.len or bytes[i] != '<') return null;
        if (mem.startsWith(u8, bytes[i..], "<!--")) {
            const end = mem.find(u8, bytes[i + 4 ..], "-->") orelse return null;
            i += 4 + end + 3;
            continue;
        }
        if (mem.startsWith(u8, bytes[i..], "<?")) {
            const end = mem.find(u8, bytes[i + 2 ..], "?>") orelse return null;
            i += 2 + end + 2;
            continue;
        }
        if (mem.startsWith(u8, bytes[i..], "<!")) {
            const end = mem.findScalar(u8, bytes[i + 2 ..], '>') orelse return null;
            i += 2 + end + 1;
            continue;
        }
        const name_start = i + 1;
        var j = name_start;
        while (j < bytes.len and !isTagSpace(bytes[j]) and bytes[j] != '>' and
            bytes[j] != '/') : (j += 1)
        {}
        const name = bytes[name_start..j];
        if (mem.eql(u8, name, "svg") or mem.eql(u8, name, "svg:svg")) return bytes[i..];
        return null;
    }
    return null;
}

fn premulBgraToRgba(pixels: []u8) void {
    var i: usize = 0;
    while (i + 3 < pixels.len) : (i += 4) {
        const b = pixels[i];
        const g = pixels[i + 1];
        const r = pixels[i + 2];
        const a = pixels[i + 3];
        pixels[i] = unpremul(r, a);
        pixels[i + 1] = unpremul(g, a);
        pixels[i + 2] = unpremul(b, a);
    }
}

fn unpremul(channel: u8, alpha: u8) u8 {
    if (alpha == 0) return 0;
    const value = (@as(u32, channel) * 255 + alpha / 2) / alpha;
    return @intCast(@min(value, 255));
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
    const dims = probe(testing.allocator, testing.io, &ref, true).?;
    try testing.expectEqual(@as(u32, 8), dims.width);
    try testing.expectEqual(@as(u32, 8), dims.height);

    var decoded = try decode(testing.allocator, testing.io, &ref, 0xff000000, true);
    defer decoded.deinit();
    try testing.expectEqual(@as(usize, 8 * 8 * 4), decoded.pixels.len);
    try testing.expectEqual([4]u8{ 200, 40, 10, 255 }, decoded.pixels[0..4].*);

    const scaled = try scale(testing.allocator, &decoded, 4, 4);
    defer testing.allocator.free(scaled);
    try testing.expectEqual(@as(usize, 4 * 4 * 4), scaled.len);
}

test "probe and decode svg images" {
    const source =
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 2 2">
        \\  <rect width="1" height="1" fill="#123456"/>
        \\</svg>
    ;
    const ref: Document.ImageRef = .{
        .source = .{ .data = source },
        .alt = "svg",
    };
    const dims = probe(testing.allocator, testing.io, &ref, true).?;
    try testing.expectEqual(@as(u32, 2), dims.width);
    try testing.expectEqual(@as(u32, 2), dims.height);

    var decoded = try decode(testing.allocator, testing.io, &ref, 0xff000000, true);
    defer decoded.deinit();
    try testing.expectEqual(@as(u32, 256), decoded.width);
    try testing.expectEqual(@as(u32, 256), decoded.height);
    try testing.expectEqual([4]u8{ 0x12, 0x34, 0x56, 0xff }, decoded.pixels[0..4].*);
    const corner = (255 * 256 + 255) * 4;
    try testing.expectEqual([4]u8{ 0, 0, 0, 0 }, decoded.pixels[corner..][0..4].*);
}

test "svg currentColor and width fallback" {
    const source =
        \\<svg xmlns="http://www.w3.org/2000/svg" width="8" height="4">
        \\  <rect width="8" height="4" fill="currentColor"/>
        \\</svg>
    ;
    const ref: Document.ImageRef = .{
        .source = .{ .data = source },
        .alt = "icon",
    };
    const dims = probe(testing.allocator, testing.io, &ref, true).?;
    try testing.expectEqual(@as(u32, 8), dims.width);
    try testing.expectEqual(@as(u32, 4), dims.height);

    var decoded = try decode(testing.allocator, testing.io, &ref, 0xff00ff00, true);
    defer decoded.deinit();
    try testing.expectEqual([4]u8{ 0, 255, 0, 255 }, decoded.pixels[0..4].*);
}

test "probe and decode select theme source and honor size hints" {
    const light =
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 8 4">
        \\  <rect width="8" height="4" fill="#0000ff"/>
        \\</svg>
    ;
    const dark =
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 2 4">
        \\  <rect width="2" height="4" fill="#ff0000"/>
        \\</svg>
    ;
    var ref: Document.ImageRef = .{
        .source = .{ .data = light },
        .dark_source = .{ .data = dark },
        .alt = "logo",
        .height_hint = 48,
    };
    try testing.expectEqual(
        Document.Dims{ .width = 24, .height = 48 },
        probe(testing.allocator, testing.io, &ref, true).?,
    );
    try testing.expectEqual(
        Document.Dims{ .width = 96, .height = 48 },
        probe(testing.allocator, testing.io, &ref, false).?,
    );

    var dark_decoded = try decode(testing.allocator, testing.io, &ref, 0xffffffff, true);
    defer dark_decoded.deinit();
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, dark_decoded.pixels[0..4].*);
    var light_decoded = try decode(testing.allocator, testing.io, &ref, 0xffffffff, false);
    defer light_decoded.deinit();
    try testing.expectEqual([4]u8{ 0, 0, 255, 255 }, light_decoded.pixels[0..4].*);

    ref.width_hint = 50;
    ref.height_hint = 20;
    try testing.expectEqual(
        Document.Dims{ .width = 50, .height = 20 },
        probe(testing.allocator, testing.io, &ref, true).?,
    );
}
