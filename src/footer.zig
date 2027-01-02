//! Reserve space for the file and problem badge before the optional status text.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const vaxis = @import("vaxis");
const Window = vaxis.Window;

const Theme = @import("theme.zig").Theme;

pub const State = struct {
    name: []const u8,
    section: ?[]const u8,
    problems: u32,
    scroll: u32,
    max_scroll: u32,
    context: ?vaxis.Segment,
    hint: []const u8,
};

pub const Badge = struct {
    start: u16,
    end: u16,

    pub fn contains(self: Badge, col: i32) bool {
        return col >= self.start and col < self.end;
    }
};

fn position(frame: Allocator, scroll: u32, max_scroll: u32) Allocator.Error![]const u8 {
    if (max_scroll == 0) return "";
    if (scroll == 0) return "Top";
    if (scroll >= max_scroll) return "End";
    const pct = @as(u64, scroll) * 100 / max_scroll;
    return frame.print("{d}%", .{@max(1, pct)});
}

pub fn clip(
    win: Window,
    frame: Allocator,
    text: []const u8,
    width: u16,
) Allocator.Error![]const u8 {
    if (width == 0) return "";
    const method = win.screen.width_method;
    if (vaxis.gwidth.truncate(text, width, method).text.len == text.len) return text;
    const prefix = vaxis.gwidth.truncate(text, width - 1, method);
    return frame.print("{s}…", .{prefix.text});
}

fn label(win: Window, col: u16, text: []const u8, style: vaxis.Style) u16 {
    const result = win.printSegment(.{ .text = text, .style = style }, .{
        .col_offset = col,
        .wrap = .none,
    });
    return result.col;
}

/// Keep the counter at the same column in the document, search and image views.
/// The rest of the footer gets a smaller window so it cannot overwrite the rate.
pub fn prepare(
    win: Window,
    frame: Allocator,
    theme: *const Theme,
    fps: ?u32,
) Allocator.Error!Window {
    const bg = theme.panel_bg;
    if (!vaxis.Color.eql(bg, .default)) {
        win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .bg = bg } });
    }
    const rate = fps orelse return win;
    const text = try frame.print("{d:>3} FPS", .{rate});
    const reserve: u16 = @intCast(text.len + 2);
    if (win.width < " document  Top ".len + reserve) return win;
    const width = win.width - reserve;
    _ = label(win, width + 1, text, .{ .dim = true, .bg = bg });
    return win.child(.{ .width = width });
}

pub fn drawImage(
    win: Window,
    frame: Allocator,
    theme: *const Theme,
    percent: u16,
    multiple: bool,
) Allocator.Error!void {
    if (win.width < 5) return;
    const bg = theme.panel_bg;
    const scale = if (percent == 100) "Fit" else try frame.print("{d}%", .{percent});
    const left = label(win, 1, scale, .{ .fg = theme.accent, .bg = bg, .bold = true });
    var right = win.width - 1;
    const hints = [_][]const u8{
        "Esc back",
        "+/- zoom",
        if (percent > 100) "hjkl pan" else "",
        if (percent > 100) "0 fit" else "",
        if (multiple) "Tab next" else "",
    };
    for (hints) |hint| {
        if (hint.len == 0 or right < left + 2 + hint.len) continue;
        right -= @intCast(hint.len);
        _ = label(win, right, hint, .{ .dim = true, .bg = bg });
        right -= 2;
    }
}

/// The hit target comes from the same cells as the label, even for a wide filename.
pub fn draw(
    win: Window,
    frame: Allocator,
    theme: *const Theme,
    state: State,
) Allocator.Error!?Badge {
    if (win.width < 3) return null;
    const bg = theme.panel_bg;
    const quiet: vaxis.Style = .{ .dim = true, .bg = bg };
    const badge = if (state.problems > 0) try frame.print("▲{d}", .{state.problems}) else "";
    const badge_width = win.gwidth(badge);
    const reserve: u16 = if (badge_width > 0 and badge_width + 1 < win.width - 2)
        badge_width + 1
    else
        0;
    const name_min = @min(if (state.context != null) @as(u16, 5) else 8, win.gwidth(state.name));
    const left_min = 1 + reserve + name_min;
    var right = win.width - 1;
    const pos = try position(frame, state.scroll, state.max_scroll);
    const message_min: u16 = if (state.context) |ctx| @min(8, win.gwidth(ctx.text)) + 2 else 0;
    if (pos.len > 0 and right >= left_min + 2 + pos.len + message_min) {
        right -= @intCast(pos.len);
        _ = label(win, right, pos, quiet);
        right -= 2;
    }
    const room = right -| (left_min + 2);
    if (state.context) |ctx| {
        const text = try clip(win, frame, ctx.text, room);
        if (text.len > 0) {
            right -= win.gwidth(text);
            _ = label(win, right, text, ctx.style);
            right -= 2;
        }
    } else if (state.hint.len > 0 and room >= state.hint.len) {
        right -= @intCast(state.hint.len);
        _ = label(win, right, state.hint, quiet);
        right -= 2;
    }

    const name = try clip(win, frame, state.name, right - 1 - reserve);
    var left = label(win, 1, name, .{ .bg = bg, .bold = true });
    var target: ?Badge = null;
    if (reserve > 0) {
        const start = left + 1;
        const style: vaxis.Style = .{ .bold = true, .fg = theme.alertFg(.caution), .bg = bg };
        left = label(win, start, badge, style);
        target = .{ .start = start, .end = left };
    }
    if (state.section) |section| {
        const gap = "  ·  ";
        const available = right -| left -| win.gwidth(gap);
        if (available >= @min(10, win.gwidth(section))) {
            left = label(win, left, gap, quiet);
            _ = label(win, left, try clip(win, frame, section, available), quiet);
        }
    }
    return target;
}

test "position reports the scroll range and omits pages without scroll" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const frame = arena.allocator();
    try testing.expectEqualStrings("", try position(frame, 0, 0));
    try testing.expectEqualStrings("Top", try position(frame, 0, 500));
    try testing.expectEqualStrings("1%", try position(frame, 1, 500));
    try testing.expectEqualStrings("40%", try position(frame, 200, 500));
    try testing.expectEqualStrings("99%", try position(frame, 499, 500));
    try testing.expectEqualStrings("End", try position(frame, 500, 500));
}

test "the clickable badge tracks the rendered cells across widths and a wide name" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var cells: [100]vaxis.Cell = undefined;
    for (1..cells.len + 1) |cols| {
        _ = arena.reset(.retain_capacity);
        const width: u16 = @intCast(cols);
        var screen: vaxis.Screen = .{ .width = width, .height = 1, .buf = cells[0..cols] };
        const win: Window = .{
            .screen = &screen,
            .width = width,
            .height = 1,
            .x_off = 0,
            .y_off = 0,
            .parent_x_off = 0,
            .parent_y_off = 0,
        };
        win.clear();
        const frame = arena.allocator();
        const plain = try prepare(win, frame, &.{}, null);
        try testing.expectEqual(cols, plain.width);
        const row = try prepare(win, frame, &.{}, 60);
        const result = try draw(row, frame, &.{}, .{
            .name = "界-very-long-document.md",
            .section = "A section with a long name",
            .problems = 12,
            .scroll = 2,
            .max_scroll = 4,
            .context = .{ .text = "Copied" },
            .hint = "? keys",
        });
        if (cols < 7) {
            try testing.expect(result == null);
            continue;
        }
        const badge = result.?;
        try testing.expect(!badge.contains(badge.start - 1));
        try testing.expect(!badge.contains(badge.end));
        for ([_][]const u8{ "▲", "1", "2" }, badge.start..) |expected, x| {
            try testing.expect(badge.contains(@intCast(x)));
            try testing.expectEqualStrings(expected, cells[x].char.grapheme);
        }
        if (cols >= 24) {
            for (" 60 FPS", cols - 8..) |c, x| {
                try testing.expectEqual(c, cells[x].char.grapheme[0]);
            }
        } else {
            try testing.expectEqual(cols, row.width);
        }
        if (row.width >= 24) {
            for ("Copied", row.width - 12..) |c, x| {
                try testing.expectEqual(c, cells[x].char.grapheme[0]);
            }
        }
    }
}
