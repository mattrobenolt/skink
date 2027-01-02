//! Average the last eight frame intervals, about one page scroll at 60 FPS.

const std = @import("std");
const testing = std.testing;
const time = std.time;

const FrameRate = @This();

const window = 8;
const idle_us = 100 * time.us_per_ms;

frames_us: [window]i64,
count: u8,
fps: u32,

pub const empty: FrameRate = .{ .frames_us = @splat(0), .count = 0, .fps = 0 };

pub fn record(self: *FrameRate, now_us: i64) void {
    // Start a new sample after a pause, but keep the last rate until we have a new one.
    if (self.count > 0 and now_us - self.frames_us[0] >= idle_us) self.count = 0;
    if (self.count > 0) {
        const elapsed_us = now_us - self.frames_us[self.count - 1];
        // Back-to-back terminal reports at startup do not give a useful rate.
        if (elapsed_us >= 10 * time.us_per_ms) {
            const scaled = @as(i64, self.count) * time.us_per_s;
            self.fps = @intCast(@divTrunc(scaled + @divTrunc(elapsed_us, 2), elapsed_us));
        }
    }
    @memmove(self.frames_us[1..], self.frames_us[0 .. window - 1]);
    self.frames_us[0] = now_us;
    self.count = @min(self.count + 1, window);
}

test "frame rate counts actual frames and ages out a missed frame" {
    var rate: FrameRate = .empty;
    rate.record(0);
    rate.record(16_667);
    try testing.expectEqual(60, rate.fps);
    rate.record(50_000);
    try testing.expectEqual(40, rate.fps);
    for (1..window + 1) |i| rate.record(50_000 + @as(i64, @intCast(i)) * 20_000);
    try testing.expectEqual(50, rate.fps);
}

test "idle gaps and a burst of startup frames do not distort the next sample" {
    var rate: FrameRate = .empty;
    rate.record(0);
    rate.record(100);
    try testing.expectEqual(0, rate.fps);
    rate.record(500_000);
    rate.record(540_000);
    try testing.expectEqual(25, rate.fps);
    rate.record(5_000_000);
    try testing.expectEqual(25, rate.fps);
    rate.record(5_016_250);
    try testing.expectEqual(62, rate.fps);
}
