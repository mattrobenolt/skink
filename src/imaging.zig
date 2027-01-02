//! Image header probing, decoding, and scaling for inline figures.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const image = @import("image");
const svg = @import("svg");

const Document = @import("document.zig");
const remote = @import("remote.zig");

const svg_bytes_max = 16 * 1024 * 1024;
const svg_side_max: u32 = 2048;

pub const Decoded = struct {
    pixels: []u8,
    width: u32,
    height: u32,
    allocator: Allocator,
    is_svg: bool,

    pub fn deinit(self: *Decoded) void {
        self.allocator.free(self.pixels);
        self.* = undefined;
    }
};

pub const AnimationFrame = struct {
    pixels: []const u8,
    width: u32,
    height: u32,
    index: u32,
    duration_ms: u32,
    changed: bool,
};

pub const AnimationInfo = struct {
    frame_count: u32,
    loop_count: u32,
};

pub const FrameCallback = *const fn (ctx: *anyopaque, frame: AnimationFrame) anyerror!void;

/// Read only the image header to learn its display dimensions.
pub fn probe(
    gpa: Allocator,
    io: Io,
    ref: *const Document.ImageRef,
    dark: bool,
    cache: ?*const remote.Cache,
) ?Document.Dims {
    const intrinsic = probeSource(gpa, io, ref.sourceFor(dark), cache) orelse return null;
    return applyDisplaySize(intrinsic, ref.width_hint, ref.height_hint);
}

fn probeSource(
    gpa: Allocator,
    io: Io,
    source: Document.ImageSource,
    cache: ?*const remote.Cache,
) ?Document.Dims {
    return switch (source) {
        .path => |path| probePath(gpa, io, path),
        .data => |bytes| probeBytes(gpa, bytes),
        .remote => |url| probeBytes(gpa, (cache orelse return null).lookup(url) orelse return null),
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

/// Fit `aspect_width:aspect_height` inside a box, preserving the ratio.
pub fn fitDims(
    aspect_width: u64,
    aspect_height: u64,
    box_width: u32,
    box_height: u32,
) Document.Dims {
    if (aspect_width == 0 or aspect_height == 0 or box_width == 0 or box_height == 0) {
        return .{ .width = box_width, .height = box_height };
    }
    const by_width = scaledDimension(box_width, aspect_height, aspect_width);
    if (by_width <= box_height) return .{ .width = box_width, .height = by_width };
    const by_height = scaledDimension(box_height, aspect_width, aspect_height);
    return .{ .width = @min(by_height, box_width), .height = box_height };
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
    return svgDims(gpa, bytes);
}

fn probeBytes(gpa: Allocator, bytes: []const u8) ?Document.Dims {
    var reader: Io.Reader = .fixed(bytes);
    var decoder: image.Decoder = image.Decoder.initDetect(
        &reader,
        .{ .seeker = image.Seeker.fixed(&reader) },
    ) catch return svgDims(gpa, bytes);
    const config = decoder.decodeConfig() catch return null;
    if (config.width == 0 or config.height == 0) return null;
    return .{ .width = config.width, .height = config.height };
}

fn docSize(value: f32) u32 {
    if (!(value > 0 and std.math.isFinite(value))) return 0;
    const rounded = @ceil(value);
    if (rounded >= 0x1p32) return 0;
    return @intFromFloat(@max(1, rounded));
}

/// Decode the first frame of the image to RGBA8.
pub fn decode(
    allocator: Allocator,
    io: Io,
    ref: *const Document.ImageRef,
    current_color: u32,
    dark: bool,
    cache: ?*const remote.Cache,
) !Decoded {
    return switch (ref.sourceFor(dark)) {
        .path => |path| decodePath(allocator, io, path, current_color),
        .data => |bytes| decodeBytes(allocator, bytes, current_color),
        .remote => |url| decodeBytes(
            allocator,
            (cache orelse return error.ImageNotAvailable).lookup(url) orelse
                return error.ImageNotAvailable,
            current_color,
        ),
    };
}

pub fn isGif(
    io: Io,
    ref: *const Document.ImageRef,
    dark: bool,
    cache: ?*const remote.Cache,
) bool {
    return switch (ref.sourceFor(dark)) {
        .data => |bytes| isGifBytes(bytes),
        .path => |path| isGifPath(io, path),
        .remote => |url| isGifBytes(
            (cache orelse return false).lookup(url) orelse return false,
        ),
    };
}

fn isGifBytes(bytes: []const u8) bool {
    return bytes.len >= 6 and
        (mem.eql(u8, bytes[0..6], "GIF87a") or mem.eql(u8, bytes[0..6], "GIF89a"));
}

fn isGifPath(io: Io, path: []const u8) bool {
    var file = Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    defer file.close(io);
    var buf: [64]u8 = undefined;
    var reader = file.reader(io, &buf);
    var magic: [6]u8 = undefined;
    const n = reader.interface.readSliceShort(&magic) catch return false;
    return n >= 6 and isGifBytes(magic[0..6]);
}

const FrameRect = struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,
};

// ast-grep-ignore: public-struct-field-default -- streaming decoder state
pub const Animation = struct {
    gpa: Allocator,
    io: Io,
    input: ?Input = null,
    decoder: image.Decoder = undefined,
    config: image.Config = undefined,
    pixels: []u8 = &.{},
    work: []u8 = &.{},
    saved: ?[]u8 = null,
    pending: ?image.Frame = null,
    frame_index: u32 = 0,
    done: bool = false,

    const Input = union(enum) {
        file: struct {
            file: Io.File,
            reader: Io.File.Reader,
            buf: [8192]u8,
        },
        data: struct {
            reader: Io.Reader,
        },
    };

    pub fn open(
        gpa: Allocator,
        io: Io,
        ref: *const Document.ImageRef,
        dark: bool,
        cache: ?*const remote.Cache,
    ) !*Animation {
        const self = try gpa.create(Animation);
        self.* = .{ .gpa = gpa, .io = io };
        errdefer self.deinit();
        switch (ref.sourceFor(dark)) {
            .path => |path| {
                const file = try Io.Dir.cwd().openFile(io, path, .{});
                self.input = .{
                    .file = .{ .file = file, .reader = undefined, .buf = undefined },
                };
                const entry = &self.input.?.file;
                entry.reader = entry.file.reader(io, &entry.buf);
                const reader = &entry.reader.interface;
                const seeker: image.Seeker = .file(&entry.reader);
                self.decoder = try .initDetect(reader, .{ .seeker = seeker });
            },
            .data => |bytes| {
                if (bytes.len == 0) return error.EmptyImage;
                self.input = .{ .data = .{ .reader = .fixed(bytes) } };
                const entry = &self.input.?.data;
                self.decoder = try .initDetect(
                    &entry.reader,
                    .{ .seeker = image.Seeker.fixed(&entry.reader) },
                );
            },
            .remote => |url| {
                const bytes = (cache orelse return error.ImageNotAvailable).lookup(url) orelse
                    return error.ImageNotAvailable;
                if (bytes.len == 0) return error.EmptyImage;
                self.input = .{ .data = .{ .reader = .fixed(bytes) } };
                const entry = &self.input.?.data;
                self.decoder = try .initDetect(
                    &entry.reader,
                    .{ .seeker = image.Seeker.fixed(&entry.reader) },
                );
            },
        }
        self.config = try self.decoder.decodeConfig();
        const len = image.PixelBuffer.len(.rgba8, self.config.width, self.config.height) orelse
            return error.ImageTooLarge;
        self.pixels = try gpa.alloc(u8, len);
        self.work = try gpa.alloc(u8, self.config.work_len);
        return self;
    }

    pub fn deinit(self: *Animation) void {
        if (self.input) |*input| switch (input.*) {
            .file => |*file| file.file.close(self.io),
            .data => {},
        };
        if (self.saved) |saved| self.gpa.free(saved);
        if (self.pixels.len != 0) self.gpa.free(self.pixels);
        if (self.work.len != 0) self.gpa.free(self.work);
        self.gpa.destroy(self);
    }

    pub fn loopCount(self: *const Animation) u32 {
        return self.config.loop_count orelse 1;
    }

    pub fn next(self: *Animation) !?AnimationFrame {
        if (self.done) return null;
        const next_info = (try self.decoder.decodeFrameConfig()) orelse {
            self.done = true;
            return null;
        };
        var snapshot: ?[]u8 = null;
        defer if (snapshot) |buffer| self.gpa.free(buffer);
        var region_w: u32 = 0;
        var region_h: u32 = 0;
        var region_x: u32 = 0;
        var region_y: u32 = 0;
        if (self.pending) |previous| {
            var rects: [2]FrameRect = undefined;
            var count: usize = 0;
            if (previous.disposal != .none) {
                rects[count] = .{
                    .x = previous.x,
                    .y = previous.y,
                    .w = previous.width,
                    .h = previous.height,
                };
                count += 1;
            }
            rects[count] = .{
                .x = next_info.x,
                .y = next_info.y,
                .w = next_info.width,
                .h = next_info.height,
            };
            count += 1;
            var min_x: u32 = self.config.width;
            var min_y: u32 = self.config.height;
            var max_x: u32 = 0;
            var max_y: u32 = 0;
            for (rects[0..count]) |rect| {
                const x0: u32 = @min(rect.x, self.config.width);
                const y0: u32 = @min(rect.y, self.config.height);
                const x1: u32 = @intCast(@min(
                    @as(u64, rect.x) + rect.w,
                    self.config.width,
                ));
                const y1: u32 = @intCast(@min(
                    @as(u64, rect.y) + rect.h,
                    self.config.height,
                ));
                if (x0 >= x1 or y0 >= y1) continue;
                min_x = @min(min_x, x0);
                min_y = @min(min_y, y0);
                max_x = @max(max_x, x1);
                max_y = @max(max_y, y1);
            }
            if (min_x < max_x and min_y < max_y) {
                region_x = min_x;
                region_y = min_y;
                region_w = max_x - min_x;
                region_h = max_y - min_y;
                const len = @as(usize, region_w) * region_h * 4;
                const buffer = try self.gpa.alloc(u8, len);
                snapshot = buffer;
                var row: u32 = 0;
                while (row < region_h) : (row += 1) {
                    const source = (@as(usize, region_y + row) * self.config.width +
                        region_x) * 4;
                    const target = @as(usize, row) * region_w * 4;
                    const row_len = @as(usize, region_w) * 4;
                    @memcpy(buffer[target..][0..row_len], self.pixels[source..][0..row_len]);
                }
            }
            self.pending = null;
            applyDisposal(
                self.pixels,
                self.config.width,
                self.config.height,
                previous,
                self.config.background,
                self.saved,
            );
        }
        if (next_info.disposal == .previous) {
            if (self.saved == null) self.saved = try self.gpa.alloc(u8, self.pixels.len);
            @memcpy(self.saved.?, self.pixels);
        }
        const canvas: image.PixelBuffer = try .init(
            self.pixels,
            .rgba8,
            self.config.width,
            self.config.height,
        );
        const frame = (try self.decoder.decodeFrame(canvas, self.work)) orelse {
            self.done = true;
            return null;
        };
        var changed = snapshot == null;
        if (snapshot) |buffer| {
            var row: u32 = 0;
            while (row < region_h and !changed) : (row += 1) {
                const source = (@as(usize, region_y + row) * self.config.width +
                    region_x) * 4;
                const target = @as(usize, row) * region_w * 4;
                const length = @as(usize, region_w) * 4;
                if (!mem.eql(
                    u8,
                    buffer[target..][0..length],
                    self.pixels[source..][0..length],
                )) changed = true;
            }
        }
        self.pending = frame;
        const index = self.frame_index;
        self.frame_index += 1;
        return .{
            .pixels = self.pixels,
            .width = self.config.width,
            .height = self.config.height,
            .index = index,
            .duration_ms = frameDurationMs(frame.duration),
            .changed = changed,
        };
    }
};

pub fn decodeAnimation(
    gpa: Allocator,
    io: Io,
    ref: *const Document.ImageRef,
    dark: bool,
    cache: ?*const remote.Cache,
    ctx: *anyopaque,
    callback: FrameCallback,
) !AnimationInfo {
    const animation = try Animation.open(gpa, io, ref, dark, cache);
    defer animation.deinit();
    while (try animation.next()) |frame| try callback(ctx, frame);
    return .{
        .frame_count = animation.frame_index,
        .loop_count = animation.loopCount(),
    };
}

fn frameDurationMs(flicks: u64) u32 {
    if (flicks == 0) return 100;
    const ms = (flicks + 352_800) / 705_600;
    if (ms == 0) return 1;
    return @intCast(@min(ms, std.math.maxInt(u32)));
}

fn applyDisposal(
    pixels: []u8,
    width: u32,
    height: u32,
    frame: image.Frame,
    background: ?[4]u8,
    saved: ?[]u8,
) void {
    switch (frame.disposal) {
        .none => {},
        .background => {
            const color: [4]u8 = background orelse .{ 0, 0, 0, 0 };
            const x0: u32 = @min(frame.x, width);
            const y0: u32 = @min(frame.y, height);
            const x1: u32 = @intCast(@min(@as(u64, frame.x) + frame.width, width));
            const y1: u32 = @intCast(@min(@as(u64, frame.y) + frame.height, height));
            var y = y0;
            while (y < y1) : (y += 1) {
                var x = x0;
                while (x < x1) : (x += 1) {
                    const at = (@as(usize, y) * width + x) * 4;
                    pixels[at..][0..4].* = color;
                }
            }
        },
        .previous => if (saved) |buffer| @memcpy(pixels, buffer),
    }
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
    ) catch return rasterize(allocator, try parseSvgPath(allocator, io, path, current_color));
    return decodeFrom(allocator, &decoder);
}

fn decodeBytes(
    allocator: Allocator,
    bytes: []const u8,
    current_color: u32,
) !Decoded {
    if (bytes.len == 0) return error.EmptyImage;
    var reader: Io.Reader = .fixed(bytes);
    var decoder: image.Decoder = image.Decoder.initDetect(
        &reader,
        .{ .seeker = image.Seeker.fixed(&reader) },
    ) catch return rasterize(allocator, try parseSvg(allocator, bytes, current_color));
    return decodeFrom(allocator, &decoder);
}

/// Reopen the vector source only for the active image view. Inline images keep pixels only.
pub fn openSvg(
    allocator: Allocator,
    io: Io,
    ref: *const Document.ImageRef,
    current_color: u32,
    dark: bool,
    cache: *const remote.Cache,
) !svg.Document {
    const bytes = switch (ref.sourceFor(dark)) {
        .path => |path| return parseSvgPath(allocator, io, path, current_color),
        .data => |bytes| bytes,
        .remote => |url| cache.lookup(url) orelse return error.ImageNotAvailable,
    };
    return parseSvg(allocator, bytes, current_color);
}

fn parseSvgPath(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    current_color: u32,
) !svg.Document {
    const bytes = try Io.Dir.cwd().readFileAlloc(
        io,
        path,
        allocator,
        .limited(svg_bytes_max),
    );
    defer allocator.free(bytes);
    return parseSvg(allocator, bytes, current_color);
}

const svg_regular = @embedFile("fonts/LiberationSans-Regular.ttf");
const svg_bold = @embedFile("fonts/LiberationSans-Bold.ttf");

const SvgFont = struct {
    fn select(
        _: ?*anyopaque,
        _: Allocator,
        request: *const svg.Document.Fonts.Request,
    ) Allocator.Error!?svg.Document.Fonts.Face {
        const bytes: []const u8 = if (request.weight >= 600) svg_bold else svg_regular;
        return .{ .bytes = bytes };
    }
};

const svg_fonts: svg.Document.Fonts = .{ .select = SvgFont.select };

/// Parse an SVG once with the embedded fonts, reject features Skink cannot
/// draw, and return its display dimensions. Mermaid output travels through
/// this check before it becomes an image, so unsupported output can fall back
/// to source without a separate probe pass.
pub fn inspectSvg(gpa: Allocator, bytes: []const u8) ?Document.Dims {
    if (bytes.len == 0 or bytes.len > svg_bytes_max) return null;
    var doc: svg.Document = svg.Document.parse(
        gpa,
        bytes,
        .{ .fonts = svg_fonts },
    ) catch return null;
    defer doc.deinit(gpa);
    if (doc.unsupported.count() != 0) return null;
    const width = docSize(doc.width);
    const height = docSize(doc.height);
    if (width == 0 or height == 0) return null;
    return .{ .width = width, .height = height };
}

fn parseSvg(allocator: Allocator, bytes: []const u8, current_color: u32) !svg.Document {
    if (bytes.len > svg_bytes_max) return error.ImageTooLarge;
    var doc: svg.Document = try .parse(allocator, bytes, .{
        .current_color = current_color,
        .fonts = svg_fonts,
    });
    errdefer doc.deinit(allocator);
    if (docSize(doc.width) == 0 or docSize(doc.height) == 0) return error.InvalidSvg;
    return doc;
}

fn rasterize(allocator: Allocator, document: svg.Document) !Decoded {
    var doc = document;
    defer doc.deinit(allocator);
    const target = svgRenderSize(docSize(doc.width), docSize(doc.height));
    const len = target.width * target.height * 4;
    const pixels = try allocator.alloc(u8, len);
    errdefer allocator.free(pixels);
    try doc.render(allocator, .{
        .pixels = pixels,
        .width = target.width,
        .height = target.height,
        .format = .rgba8,
    });
    return .{
        .pixels = pixels,
        .width = @intCast(target.width),
        .height = @intCast(target.height),
        .allocator = allocator,
        .is_svg = true,
    };
}

const RenderSize = struct {
    width: usize,
    height: usize,
};

fn svgRenderSize(width: u32, height: u32) RenderSize {
    const max_dim = @max(width, height);
    if (max_dim <= svg_side_max) {
        return .{ .width = width, .height = height };
    }
    const factor = @as(f64, @floatFromInt(svg_side_max)) / @as(f64, @floatFromInt(max_dim));
    const w = @max(@as(f64, 1), @round(@as(f64, @floatFromInt(width)) * factor));
    const h = @max(@as(f64, 1), @round(@as(f64, @floatFromInt(height)) * factor));
    return .{ .width = @intFromFloat(w), .height = @intFromFloat(h) };
}

fn svgDims(gpa: Allocator, bytes: []const u8) ?Document.Dims {
    var doc: svg.Document = svg.Document.parse(gpa, bytes, .{}) catch return null;
    defer doc.deinit(gpa);
    const width = docSize(doc.width);
    const height = docSize(doc.height);
    if (width == 0 or height == 0) return null;
    return .{ .width = width, .height = height };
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
        .is_svg = false,
    };
}

/// Resize RGBA8 pixels to fit inside a pixel box. The result keeps the source
/// aspect ratio and pads the rest of the box with the terminal background.
pub fn scaleFit(
    allocator: Allocator,
    pixels: []const u8,
    src_width: u32,
    src_height: u32,
    box_width: u32,
    box_height: u32,
    background: [3]u8,
) ![]u8 {
    return scaleFitAspect(
        allocator,
        pixels,
        src_width,
        src_height,
        box_width,
        box_height,
        src_width,
        src_height,
        background,
    );
}

/// Like `scaleFit`, with an explicit display aspect ratio for the box.
pub fn scaleFitAspect(
    allocator: Allocator,
    pixels: []const u8,
    src_width: u32,
    src_height: u32,
    box_width: u32,
    box_height: u32,
    aspect_width: u64,
    aspect_height: u64,
    background: [3]u8,
) ![]u8 {
    if (box_width == 0 or box_height == 0) return &.{};
    const dst_len = image.PixelBuffer.len(.rgba8, box_width, box_height) orelse
        return error.ImageTooLarge;
    const dst = try allocator.alloc(u8, dst_len);
    errdefer allocator.free(dst);
    fillBackground(dst, background);
    const fit = fitDims(aspect_width, aspect_height, box_width, box_height);
    if (fit.width == 0 or fit.height == 0) return dst;
    if (fit.width == src_width and fit.height == src_height) {
        copyFit(dst, box_width, pixels, fit.width, fit.height);
        return dst;
    }
    const scaled = try scalePixels(
        allocator,
        pixels,
        src_width,
        src_height,
        fit.width,
        fit.height,
    );
    defer allocator.free(scaled);
    copyFit(dst, box_width, scaled, fit.width, fit.height);
    return dst;
}

fn fillBackground(pixels: []u8, background: [3]u8) void {
    var at: usize = 0;
    while (at < pixels.len) : (at += 4) {
        pixels[at..][0..4].* = .{ background[0], background[1], background[2], 255 };
    }
}

fn copyFit(
    dst: []u8,
    dst_width: u32,
    src: []const u8,
    fit_width: u32,
    fit_height: u32,
) void {
    const row_bytes: usize = @as(usize, fit_width) * 4;
    var row: u32 = 0;
    while (row < fit_height) : (row += 1) {
        const dst_at = @as(usize, row) * dst_width * 4;
        const src_at = @as(usize, row) * fit_width * 4;
        @memcpy(dst[dst_at..][0..row_bytes], src[src_at..][0..row_bytes]);
    }
}

/// Resize RGBA8 pixels to fit a target cell grid. The caller owns the result.
pub fn scale(
    allocator: Allocator,
    src: *const Decoded,
    width: u32,
    height: u32,
) ![]u8 {
    return scalePixels(allocator, src.pixels, src.width, src.height, width, height);
}

pub fn scalePixels(
    allocator: Allocator,
    pixels: []const u8,
    src_width: u32,
    src_height: u32,
    width: u32,
    height: u32,
) ![]u8 {
    if (width == 0 or height == 0) return &.{};
    const dst_len = image.PixelBuffer.len(.rgba8, width, height) orelse return error.ImageTooLarge;
    const dst_pixels = try allocator.alloc(u8, dst_len);
    errdefer allocator.free(dst_pixels);
    const src_buf: image.PixelBuffer = try .init(
        @constCast(pixels),
        .rgba8,
        src_width,
        src_height,
    );
    const dst_buf: image.PixelBuffer = try .init(dst_pixels, .rgba8, width, height);
    const opts: image.resize.Options = .{ .filter = .default, .colorspace = .linear };
    const work_len = image.resize.workLen(
        .rgba8,
        width,
        height,
        .rgba8,
        src_width,
        src_height,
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
    const dims = probe(testing.allocator, testing.io, &ref, true, null).?;
    try testing.expectEqual(@as(u32, 8), dims.width);
    try testing.expectEqual(@as(u32, 8), dims.height);

    var decoded = try decode(testing.allocator, testing.io, &ref, 0xff000000, true, null);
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
    const dims = probe(testing.allocator, testing.io, &ref, true, null).?;
    try testing.expectEqual(@as(u32, 2), dims.width);
    try testing.expectEqual(@as(u32, 2), dims.height);

    var decoded = try decode(testing.allocator, testing.io, &ref, 0xff000000, true, null);
    defer decoded.deinit();
    try testing.expectEqual(@as(u32, 2), decoded.width);
    try testing.expectEqual(@as(u32, 2), decoded.height);
    try testing.expectEqual([4]u8{ 0x12, 0x34, 0x56, 0xff }, decoded.pixels[0..4].*);
    const corner = (1 * 2 + 1) * 4;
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
    const dims = probe(testing.allocator, testing.io, &ref, true, null).?;
    try testing.expectEqual(@as(u32, 8), dims.width);
    try testing.expectEqual(@as(u32, 4), dims.height);

    var decoded = try decode(testing.allocator, testing.io, &ref, 0xff00ff00, true, null);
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
        probe(testing.allocator, testing.io, &ref, true, null).?,
    );
    try testing.expectEqual(
        Document.Dims{ .width = 96, .height = 48 },
        probe(testing.allocator, testing.io, &ref, false, null).?,
    );

    var dark_decoded = try decode(testing.allocator, testing.io, &ref, 0xffffffff, true, null);
    defer dark_decoded.deinit();
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, dark_decoded.pixels[0..4].*);
    var light_decoded = try decode(testing.allocator, testing.io, &ref, 0xffffffff, false, null);
    defer light_decoded.deinit();
    try testing.expectEqual([4]u8{ 0, 0, 255, 255 }, light_decoded.pixels[0..4].*);

    ref.width_hint = 50;
    ref.height_hint = 20;
    try testing.expectEqual(
        Document.Dims{ .width = 50, .height = 20 },
        probe(testing.allocator, testing.io, &ref, true, null).?,
    );
}

test "decode animated gif frames" {
    const gpa = testing.allocator;
    const width: u32 = 2;
    const height: u32 = 2;
    var red: [width * height * 4]u8 = undefined;
    var blue: [width * height * 4]u8 = undefined;
    for (0..width * height) |i| {
        red[i * 4 ..][0..4].* = .{ 255, 0, 0, 255 };
        blue[i * 4 ..][0..4].* = .{ 0, 0, 255, 255 };
    }
    const centi = image.flicks_per_second / 100;
    const frames = [_]image.gif.AnimationFrame{
        .{
            .pixels = try image.PixelBuffer.init(&red, .rgba8, width, height),
            .x = 0,
            .y = 0,
            .duration = 2 * centi,
            .disposal = .none,
        },
        .{
            .pixels = try image.PixelBuffer.init(&blue, .rgba8, width, height),
            .x = 0,
            .y = 0,
            .duration = 3 * centi,
            .disposal = .none,
        },
    };
    const options: image.gif.EncodeOptions = .{ .loop_count = 3 };
    const work = try gpa.alloc(u8, image.gif.workLen(options, width, height).?);
    defer gpa.free(work);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try image.gif.encodeAnimation(
        &out.writer,
        width,
        height,
        &frames,
        options,
        work,
    );
    const bytes = out.written();
    try testing.expect(isGifBytes(bytes));

    const ref: Document.ImageRef = .{
        .source = .{ .data = bytes },
        .alt = "animation",
    };
    var capture: AnimCapture = .{};
    const info = try decodeAnimation(
        gpa,
        testing.io,
        &ref,
        true,
        null,
        &capture,
        AnimCapture.callback,
    );
    try testing.expectEqual(@as(u32, 2), info.frame_count);
    try testing.expectEqual(@as(u32, 3), info.loop_count);
    try testing.expectEqual(@as(u32, 2), capture.count);
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, capture.first[0..4].*);
    try testing.expectEqual([4]u8{ 0, 0, 255, 255 }, capture.second[0..4].*);
    try testing.expectEqual(@as(u32, 20), capture.first_ms);
    try testing.expectEqual(@as(u32, 30), capture.second_ms);
}

const AnimCapture = struct {
    count: u32 = 0,
    first: [4]u8 = .{ 0, 0, 0, 0 },
    second: [4]u8 = .{ 0, 0, 0, 0 },
    first_ms: u32 = 0,
    second_ms: u32 = 0,

    fn callback(ctx: *anyopaque, frame: AnimationFrame) anyerror!void {
        const self: *AnimCapture = @ptrCast(@alignCast(ctx));
        if (frame.index == 0) {
            self.first = frame.pixels[0..4].*;
            self.first_ms = frame.duration_ms;
        } else if (frame.index == 1) {
            self.second = frame.pixels[0..4].*;
            self.second_ms = frame.duration_ms;
        }
        self.count += 1;
    }
};

test "animation marks an unchanged frame" {
    const gpa = testing.allocator;
    const width: u32 = 2;
    const height: u32 = 2;
    var red: [width * height * 4]u8 = undefined;
    for (0..width * height) |i| red[i * 4 ..][0..4].* = .{ 255, 0, 0, 255 };
    const pixel: image.PixelBuffer = try .init(&red, .rgba8, width, height);
    const frames = [_]image.gif.AnimationFrame{
        .{ .pixels = pixel, .x = 0, .y = 0, .duration = 0, .disposal = .none },
        .{ .pixels = pixel, .x = 0, .y = 0, .duration = 0, .disposal = .none },
    };
    const options: image.gif.EncodeOptions = .{};
    const work = try gpa.alloc(u8, image.gif.workLen(options, width, height).?);
    defer gpa.free(work);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try image.gif.encodeAnimation(&out.writer, width, height, &frames, options, work);
    const ref: Document.ImageRef = .{
        .source = .{ .data = out.written() },
        .alt = "duplicate",
    };
    var capture: AnimChangeCapture = .{};
    _ = try decodeAnimation(
        gpa,
        testing.io,
        &ref,
        true,
        null,
        &capture,
        AnimChangeCapture.callback,
    );
    try testing.expect(capture.count >= 2);
    try testing.expect(capture.first);
    try testing.expect(!capture.second);
}

const AnimChangeCapture = struct {
    count: u32 = 0,
    first: bool = false,
    second: bool = false,

    fn callback(ctx: *anyopaque, frame: AnimationFrame) anyerror!void {
        const self: *AnimChangeCapture = @ptrCast(@alignCast(ctx));
        if (frame.index == 0) self.first = frame.changed;
        if (frame.index == 1) self.second = frame.changed;
        self.count += 1;
    }
};

test "svg text renders with the embedded font" {
    const source =
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 80 24">
        \\  <rect width="80" height="24" fill="#000000"/>
        \\  <text x="4" y="18" font-size="16" fill="#ffffff">Hi</text>
        \\</svg>
    ;
    const ref: Document.ImageRef = .{
        .source = .{ .data = source },
        .alt = "text",
    };
    const dims = probe(testing.allocator, testing.io, &ref, true, null).?;
    try testing.expectEqual(@as(u32, 80), dims.width);
    try testing.expectEqual(@as(u32, 24), dims.height);
    var decoded = try decode(testing.allocator, testing.io, &ref, 0xffffffff, true, null);
    defer decoded.deinit();
    var bright = false;
    var at: usize = 0;
    while (at + 4 <= decoded.pixels.len) : (at += 4) {
        if (decoded.pixels[at] > 128) {
            bright = true;
            break;
        }
    }
    try testing.expect(bright);
}
test "inspectSvg accepts text and rejects unsupported features" {
    const ok =
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 80 24">
        \\  <text x="4" y="18" font-size="16">Hi</text>
        \\</svg>
    ;
    const dims = inspectSvg(testing.allocator, ok) orelse return error.MissingDims;
    try testing.expectEqual(@as(u32, 80), dims.width);
    try testing.expectEqual(@as(u32, 24), dims.height);
    const unsupported =
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 80 24">
        \\  <foreignObject width="80" height="24"></foreignObject>
        \\</svg>
    ;
    try testing.expect(inspectSvg(testing.allocator, unsupported) == null);
}

test "fitDims keeps the source aspect ratio inside a tall cell box" {
    const fit = fitDims(840, 132, 846, 164);
    try testing.expectEqual(@as(u32, 846), fit.width);
    try testing.expectEqual(@as(u32, 133), fit.height);
}

test "fitDims keeps the aspect ratio for half-block cell geometry" {
    const fit = fitDims(840 * 41, 132 * 18 * 2, 47, 8);
    try testing.expectEqual(@as(u32, 47), fit.width);
    try testing.expectEqual(@as(u32, 6), fit.height);
}

test "scaleFit pads the bottom with the background color" {
    var pixels: [4 * 2 * 4]u8 = undefined;
    var i: usize = 0;
    while (i < pixels.len) : (i += 4) {
        pixels[i..][0..4].* = .{ 220, 40, 10, 255 };
    }
    const scaled = try scaleFit(testing.allocator, &pixels, 4, 2, 8, 8, .{ 10, 20, 30 });
    defer testing.allocator.free(scaled);
    try testing.expectEqual(@as(usize, 8 * 8 * 4), scaled.len);
    try testing.expectEqualSlices(u8, &.{ 220, 40, 10, 255 }, scaled[0..4]);
    const last_image_row = 3 * 8 * 4;
    try testing.expectEqualSlices(u8, &.{ 220, 40, 10, 255 }, scaled[last_image_row..][0..4]);
    const first_pad_row = 4 * 8 * 4;
    try testing.expectEqualSlices(u8, &.{ 10, 20, 30, 255 }, scaled[first_pad_row..][0..4]);
}
test "remote source probes and decodes through the cache" {
    var cache: remote.Cache = .init(testing.allocator);
    defer cache.deinit();
    const url = "https://example.com/chart.svg";
    const svg_bytes = try testing.allocator.dupe(
        u8,
        "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"10\" height=\"20\">" ++
            "<rect width=\"10\" height=\"20\" fill=\"#ff0000\"/></svg>",
    );
    try testing.expect(cache.request(url));
    cache.complete(url, svg_bytes);
    const ref: Document.ImageRef = .{
        .source = .{ .remote = url },
        .alt = "chart",
    };
    const dims = probe(testing.allocator, testing.io, &ref, true, &cache).?;
    try testing.expectEqual(@as(u32, 10), dims.width);
    try testing.expectEqual(@as(u32, 20), dims.height);
    var decoded = try decode(testing.allocator, testing.io, &ref, 0xffffffff, true, &cache);
    defer decoded.deinit();
    try testing.expectEqual(@as(u32, 10), decoded.width);
    try testing.expectEqual(@as(u32, 20), decoded.height);
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, decoded.pixels[0..4].*);
}
