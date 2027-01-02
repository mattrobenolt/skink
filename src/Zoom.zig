//! One image at a time. Pan and zoom in source coordinates, then draw only the viewport.

const std = @import("std");
const math = std.math;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const image = @import("image");
const PixelBuffer = image.PixelBuffer;
const svg = @import("svg");
const vaxis = @import("vaxis");
const Key = vaxis.Key;
const Mouse = vaxis.Mouse;

const Imaging = @import("imaging.zig");

const Zoom = @This();
const Point = struct { x: f64, y: f64 };
const middle: Point = .{ .x = 0.5, .y = 0.5 };
const levels = [_]u16{
    100, 125, 150, 200, 250, 300, 400, 500, 600, 800, 1200, 1600, 2400, 3200, 4800, 6400,
};

pub const Source = union(enum) { vector: svg.Document, raster: PixelBuffer };

index: u32,
source: Source,
level: usize,
center: Point,
drag: ?Point,

pub fn init(index: u32, source: Source) Zoom {
    return .{ .index = index, .source = source, .level = 0, .center = middle, .drag = null };
}

pub const Screen = struct {
    cols: u16,
    rows: u16,
    cell_w: u16,
    cell_h: u16,

    fn width(self: Screen) f64 {
        return @floatFromInt(@as(u32, self.cols) * self.cell_w);
    }

    fn height(self: Screen) f64 {
        return @floatFromInt(@as(u32, self.rows) * self.cell_h);
    }

    fn pointer(self: Screen, mouse: Mouse, pixels: bool) Point {
        const x: f64 = @floatFromInt(mouse.col);
        const y: f64 = @floatFromInt(mouse.row);
        const dx = if (pixels) (number(mouse.xoffset) + 0.5) / number(self.cell_w) else 0.5;
        const dy = if (pixels) (number(mouse.yoffset) + 0.5) / number(self.cell_h) else 0.5;
        return .{ .x = (x + dx) / number(self.cols), .y = (y + dy) / number(self.rows) };
    }
};

fn number(value: u32) f64 {
    return @floatFromInt(value);
}

/// The raster belongs to the inline cache. Only the active vector needs a parse tree.
pub fn raster(index: u32, decoded: *const Imaging.Decoded) !Zoom {
    const buf: PixelBuffer = try .init(decoded.pixels, .rgba8, decoded.width, decoded.height);
    return .init(index, .{ .raster = buf });
}

pub fn deinit(self: *Zoom, gpa: Allocator) void {
    if (self.source == .vector) self.source.vector.deinit(gpa);
    self.* = undefined;
}

pub fn percent(self: *const Zoom) u16 {
    return levels[self.level];
}

/// Fractions of the image that span the viewport. Above one means there are margins.
fn span(self: *const Zoom, screen: Screen) Point {
    const aspect = switch (self.source) {
        .vector => |*doc| @as(f64, doc.width) / doc.height,
        .raster => |buf| number(buf.width) / number(buf.height),
    };
    const ratio = screen.width() / (screen.height() * aspect);
    const fit = 100 / number(self.percent());
    return .{ .x = fit * @max(1, ratio), .y = fit * @max(1, 1 / ratio) };
}

fn constrain(center: Point, visible: Point) Point {
    const x = @min(0.5, visible.x / 2);
    const y = @min(0.5, visible.y / 2);
    return .{ .x = math.clamp(center.x, x, 1 - x), .y = math.clamp(center.y, y, 1 - y) };
}

pub fn resize(self: *Zoom, screen: Screen) void {
    self.drag = null;
    self.center = constrain(self.center, self.span(screen));
}

fn step(self: *Zoom, screen: Screen, bigger: bool, anchor: Point) void {
    const before = self.span(screen);
    if (bigger) self.level = @min(levels.len - 1, self.level + 1) else self.level -|= 1;
    const after = self.span(screen);
    // Keep the source point under the pointer stationary unless an edge gets in the way.
    self.center = constrain(.{
        .x = self.center.x + (anchor.x - 0.5) * (before.x - after.x),
        .y = self.center.y + (anchor.y - 0.5) * (before.y - after.y),
    }, after);
}

fn pan(self: *Zoom, screen: Screen, dx: f64, dy: f64) void {
    const visible = self.span(screen);
    self.center = constrain(.{
        .x = self.center.x + dx * visible.x,
        .y = self.center.y + dy * visible.y,
    }, visible);
}

pub fn handleKey(self: *Zoom, screen: Screen, key: Key) void {
    if (key.matches('+', .{}) or key.matches('=', .{}) or key.matches(Key.kp_add, .{})) {
        return self.step(screen, true, middle);
    }
    if (key.matches('-', .{}) or key.matches(Key.kp_subtract, .{})) {
        return self.step(screen, false, middle);
    }
    if (key.matches('0', .{}) or key.matches(Key.kp_0, .{})) {
        self.level = 0;
        self.center = middle;
        return;
    }
    const stride = 0.15;
    if (key.matches('h', .{}) or key.matches(Key.left, .{})) self.pan(screen, -stride, 0);
    if (key.matches('l', .{}) or key.matches(Key.right, .{})) self.pan(screen, stride, 0);
    if (key.matches('j', .{}) or key.matches(Key.down, .{})) self.pan(screen, 0, stride);
    if (key.matches('k', .{}) or key.matches(Key.up, .{})) self.pan(screen, 0, -stride);
}

pub fn handleMouse(self: *Zoom, screen: Screen, mouse: Mouse, pixels: bool) void {
    const at = screen.pointer(mouse, pixels);
    if (mouse.type == .release) {
        self.drag = null;
    } else if (mouse.type == .drag) {
        const prev = self.drag orelse return;
        self.pan(screen, prev.x - at.x, prev.y - at.y);
        self.drag = at;
    } else if (mouse.type == .press and mouse.row >= 0 and mouse.row < screen.rows) {
        switch (mouse.button) {
            .left => self.drag = at,
            .wheel_up, .wheel_down => self.step(screen, mouse.button == .wheel_up, at),
            else => {},
        }
    }
}

pub const Frame = struct {
    width: u16,
    height: u16,
    center: Point,
    visible: Point,
    kitty: bool,
};

pub fn frame(self: *const Zoom, screen: Screen, kitty: bool, budget: u64) !Frame {
    const w = screen.width();
    const h = screen.height();
    const pixels: f64 = @floatFromInt(budget / 4);
    const ratio = @min(1, 4096 / @max(w, h), @sqrt(pixels / (w * h)));
    if (kitty and (w * ratio < 1 or h * ratio < 1)) return error.ImageTooLarge;
    if (!kitty and (screen.cols > 4096 or screen.rows > 2048)) return error.ImageTooLarge;
    return .{
        .width = if (kitty) @intFromFloat(w * ratio) else screen.cols,
        .height = if (kitty) @intFromFloat(h * ratio) else screen.rows * 2,
        .center = self.center,
        .visible = self.span(screen),
        .kitty = kitty,
    };
}

/// An integer window into either the input pixels or the output canvas.
const Range = struct {
    start: u32,
    len: u32,

    fn init(total: u32, center: f64, fraction: f64) Range {
        if (fraction >= 1) return .{ .start = 0, .len = total };
        const len: u32 = @intFromFloat(@max(1, @round(fraction * number(total))));
        const start = @round(number(total) * center - number(len) / 2);
        return .{ .start = @intFromFloat(math.clamp(start, 0, number(total - len))), .len = len };
    }
};

pub fn render(self: *const Zoom, gpa: Allocator, target: Frame) ![]u8 {
    const pixels = try gpa.alloc(u8, @as(usize, target.width) * target.height * 4);
    errdefer gpa.free(pixels);
    const canvas: PixelBuffer = try .init(pixels, .rgba8, target.width, target.height);
    const x: Range = .init(canvas.width, 0.5, 1 / target.visible.x);
    const y: Range = .init(canvas.height, 0.5, 1 / target.visible.y);
    if (x.len < canvas.width or y.len < canvas.height) @memset(pixels, 0);
    const dst = canvas.sub(x.start, y.start, x.len, y.len);
    switch (self.source) {
        .vector => |*doc| try drawSvg(gpa, doc, dst, target),
        .raster => |src| try drawRaster(gpa, src, dst, target),
    }
    return pixels;
}

fn drawSvg(gpa: Allocator, doc: *const svg.Document, dst: PixelBuffer, target: Frame) !void {
    // svg 0.1 fits the entire document to its target. Give a shallow copy a 1:1 canvas
    // and prepend the viewport transform. The shared nodes and original viewBox stay intact.
    var tile = doc.*;
    tile.width = @floatFromInt(dst.width);
    tile.height = @floatFromInt(dst.height);
    const width = number(dst.width) / @min(1, target.visible.x);
    const height = number(dst.height) / @min(1, target.visible.y);
    const transform: @TypeOf(tile.tree.root.transform) = .{
        .a = width / doc.width,
        .d = height / doc.height,
        .e = number(dst.width) / 2 - width * target.center.x,
        .f = number(dst.height) / 2 - height * target.center.y,
    };
    tile.tree.root.transform = try transform.compose(doc.tree.root.transform);
    try tile.render(gpa, .{
        .pixels = dst.pixels,
        .width = dst.width,
        .height = dst.height,
        .stride = dst.stride,
        .format = .rgba8,
    });
}

fn drawRaster(gpa: Allocator, src: PixelBuffer, dst: PixelBuffer, target: Frame) !void {
    const x: Range = .init(src.width, target.center.x, target.visible.x);
    const y: Range = .init(src.height, target.center.y, target.visible.y);
    const crop = src.sub(x.start, y.start, x.len, y.len);
    const len = image.resize.workLen(
        .rgba8,
        dst.width,
        dst.height,
        .rgba8,
        x.len,
        y.len,
        .{},
    ) orelse return error.ImageTooLarge;
    const work = try gpa.alloc(u8, len);
    defer gpa.free(work);
    try image.resize.resize(dst, crop, work, .{});
}

const square: Screen = .{ .cols = 64, .rows = 32, .cell_w = 8, .cell_h = 16 };

test "wheel zoom pins the cursor, drag pans the image, and fit recenters" {
    var pixels: [4]u8 = @splat(255);
    var zoom: Zoom = .init(0, .{ .raster = try .init(&pixels, .rgba8, 1, 1) });
    const wheel: Mouse = .{ .button = .wheel_up, .mods = .{}, .type = .press, .col = 47, .row = 7 };
    const at = square.pointer(wheel, false);
    for (0..3) |_| zoom.handleMouse(square, wheel, false);
    try testing.expectEqual(200, zoom.percent());
    const visible = zoom.span(square);
    try testing.expectApproxEqAbs(at.x, zoom.center.x + (at.x - 0.5) * visible.x, 1e-10);
    try testing.expectApproxEqAbs(at.y, zoom.center.y + (at.y - 0.5) * visible.y, 1e-10);
    const before = zoom.center;
    var mouse: Mouse = .{ .button = .left, .mods = .{}, .type = .press, .col = 20, .row = 10 };
    zoom.handleMouse(square, mouse, true);
    mouse.type = .drag;
    mouse.col += 8;
    mouse.yoffset += 8;
    zoom.handleMouse(square, mouse, true);
    try testing.expectApproxEqAbs(before.x - 0.0625, zoom.center.x, 1e-10);
    try testing.expectApproxEqAbs(before.y - 0.0078125, zoom.center.y, 1e-10);
    mouse.type = .release;
    zoom.handleMouse(square, mouse, true);
    try testing.expectEqual(null, zoom.drag);
    zoom.pan(square, 12, -12);
    try testing.expectEqual(Point{ .x = 0.75, .y = 0.25 }, zoom.center);
    zoom.handleKey(square, .{ .codepoint = '0' });
    try testing.expectEqual(middle, zoom.center);
    try testing.expectEqual(100, zoom.percent());
}

test "64x vector zoom resolves subpixel detail inside a nonzero viewBox" {
    const source =
        \\<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8" viewBox="10 20 8 8">
        \\  <rect x="14" y="20" width="0.0625" height="8" fill="#ff0000"/>
        \\</svg>
    ;
    const gpa = testing.allocator;
    var zoom: Zoom = .init(0, .{ .vector = try .parse(gpa, source, .{}) });
    defer zoom.deinit(gpa);
    const before = try zoom.frame(square, false, 0);
    const original = try zoom.render(gpa, before);
    defer gpa.free(original);
    for (0..20) |_| zoom.step(square, true, middle);
    try testing.expectEqual(6400, zoom.percent());
    const after = try zoom.frame(square, false, 0);
    const pixels = try zoom.render(gpa, after);
    defer gpa.free(pixels);
    try testing.expectEqual(original.len, pixels.len);
    for (0..64) |x| {
        const alpha: u8 = if (x < 32) 0 else 255;
        try testing.expectEqual(alpha, pixels[x * 4 + 3]);
    }
    const again = try zoom.render(gpa, before);
    defer gpa.free(again);
    try testing.expectEqualSlices(u8, original, again);
}

test "wide raster has centered margins, edge crops and bounded output on resize" {
    var src: [8 * 4 * 4]u8 = undefined;
    for (0..32) |i| {
        const red: u8 = if (i % 8 < 4) 0 else 255;
        src[i * 4 ..][0..4].* = .{ red, 0, 0, 255 };
    }
    var zoom: Zoom = .init(0, .{ .raster = try .init(&src, .rgba8, 8, 4) });
    const gpa = testing.allocator;
    const fit = try zoom.render(gpa, try zoom.frame(square, false, 0));
    defer gpa.free(fit);
    try testing.expectEqual(0, fit[3]);
    try testing.expectEqual(255, fit[16 * 64 * 4 + 3]);
    try testing.expectEqual(0, fit[48 * 64 * 4 + 3]);
    for (0..3) |_| zoom.step(square, true, middle);
    zoom.pan(square, 1, 1);
    try testing.expectEqual(Point{ .x = 0.75, .y = 0.5 }, zoom.center);
    const right = try zoom.render(gpa, try zoom.frame(square, true, 512 * 512 * 4));
    defer gpa.free(right);
    try testing.expectEqual(255, right[0]);
    try testing.expectEqual(255, right[right.len - 4]);
    const wide: Screen = .{ .cols = 512, .rows = 64, .cell_w = 12, .cell_h = 24 };
    zoom.resize(wide);
    try testing.expectEqual(middle, zoom.center);
    const budget = 10_000_000;
    const sized = try zoom.frame(wide, true, budget);
    try testing.expect(@as(u64, sized.width) * sized.height * 4 <= budget);
    try testing.expectError(error.ImageTooLarge, zoom.frame(wide, true, 3));
}
