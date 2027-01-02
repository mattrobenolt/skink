//! A short, interruptible scroll. Sample elapsed time rather than replay late frames.

const std = @import("std");
const testing = std.testing;

const Scroll = @This();

from: u32,
to: u32,
started: i64,

pub fn start(current: u32, pending: ?Scroll, delta: i32, limit: u32, now: i64) Scroll {
    // Repeated page keys add up, but the next frame always starts at the displayed row.
    const base: i64 = if (pending) |motion| motion.to else current;
    return .{
        .from = current,
        .to = @intCast(std.math.clamp(base + delta, 0, limit)),
        .started = now,
    };
}

/// A trackpad already sends a stream of small steps. Finish the last notch on repeats,
/// but reverse from the displayed row and never carry a page jump into a wheel gesture.
pub fn wheel(current: u32, pending: ?Scroll, down: bool, limit: u32, now: i64) Scroll {
    const delta: i32 = if (down) 3 else -3;
    const target = if (pending) |motion| motion.to else current;
    const left = @as(i64, target) - current;
    if (@abs(left) >= @abs(delta)) return start(current, null, delta, limit, now);
    const from = if ((left > 0) == down) target else current;
    return start(from, pending, delta, limit, now);
}

pub fn row(self: Scroll, now: i64) u32 {
    const distance = @abs(@as(i64, self.to) - self.from);
    if (distance <= 1) return self.to;
    const duration: u64 = @min(160, 12 * distance);
    const t: u64 = @intCast(@max(0, now - self.started));
    if (t >= duration) return self.to;

    // Move one row immediately. Ease the rest in and out with 3t² - 2t³.
    const weight = t * t * (3 * duration - 2 * t);
    const scale = duration * duration * duration;
    const step: u32 = @intCast(1 + ((distance - 1) * weight + scale / 2) / scale);
    return if (self.to > self.from) self.from + step else self.from - step;
}

test "scroll takes one row immediately, never overshoots and skips missed frames" {
    for ([_]u32{ 0, 1, 2, 3, 12, 39, 200, std.math.maxInt(u32) }) |distance| {
        const down: Scroll = .{ .from = 0, .to = distance, .started = 100 };
        const up: Scroll = .{ .from = distance, .to = 0, .started = 100 };
        try testing.expectEqual(@min(1, distance), down.row(100));
        var last: u32 = 0;
        for (100..261) |now| {
            const next = down.row(@intCast(now));
            try testing.expect(next >= last and next <= distance);
            try testing.expectEqual(distance - next, up.row(@intCast(now)));
            last = next;
        }
        try testing.expectEqual(distance, last);
        try testing.expectEqual(distance, down.row(500));
    }
}

test "a wheel burst does not build up a backlog or coast after a reversal" {
    var scroll: u32 = 0;
    var pending: ?Scroll = null;
    for (0..18) |i| {
        const now: i64 = @intCast(i * 10);
        const next = wheel(scroll, pending, true, 300, now);
        scroll = next.row(now);
        try testing.expectEqual((i + 1) * 3, next.to);
        try testing.expect(next.to - scroll <= 2);
        pending = next;
    }
    const back = wheel(scroll, pending, false, 300, 180);
    try testing.expect(back.row(180) < scroll);
    try testing.expectEqual(51, back.to);
    const page = start(0, null, 20, 300, 0);
    try testing.expectEqual(2, wheel(5, page, false, 300, 16).to);
}

test "repeat, reverse, and clamp against the destination, not the intermediate frame" {
    const first = start(0, null, 20, 50, 0);
    const next = start(first.row(32), first, 20, 50, 32);
    try testing.expectEqual(40, next.to);
    try testing.expectEqual(first.row(32), next.from);
    try testing.expectEqual(50, start(next.row(48), next, 20, 50, 48).to);
    try testing.expectEqual(0, start(next.row(48), next, -40, 50, 48).to);
}
