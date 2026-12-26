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

pub fn isGif(io: Io, ref: *const Document.ImageRef, dark: bool) bool {
    return switch (ref.sourceFor(dark)) {
        .data => |bytes| isGifBytes(bytes),
        .path => |path| isGifPath(io, path),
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
    ctx: *anyopaque,
    callback: FrameCallback,
) !AnimationInfo {
    const animation = try Animation.open(gpa, io, ref, dark);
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
    _ = try decodeAnimation(gpa, testing.io, &ref, true, &capture, AnimChangeCapture.callback);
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
