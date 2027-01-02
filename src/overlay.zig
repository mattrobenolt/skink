//! The key reference and notifications share a surface above the current frame.

const std = @import("std");
const assert = std.debug.assert;
const math = std.math;
const mem = std.mem;
const testing = std.testing;

const vaxis = @import("vaxis");
const Color = vaxis.Color;
const Style = vaxis.Style;
const Window = vaxis.Window;

const Theme = @import("theme.zig").Theme;

pub const ToastKind = enum { warning, failure };

const Entry = struct { key: []const u8, action: []const u8, brief: []const u8 };
const Group = struct { title: []const u8, entries: []const Entry };
const shortcuts = [_]Group{
    .{ .title = "Navigate", .entries = &.{
        .{ .key = "j  k", .action = "Line down / up", .brief = "Scroll" },
        .{ .key = "Space  b", .action = "Page down / up", .brief = "Page" },
        .{ .key = "d  u", .action = "Half page down / up", .brief = "Half page" },
        .{ .key = "g  G", .action = "Top / bottom", .brief = "Top / end" },
        .{ .key = "!", .action = "Next diagram error", .brief = "Next error" },
    } },
    .{ .title = "Find & copy", .entries = &.{
        .{ .key = "/  f", .action = "Find text", .brief = "Find" },
        .{ .key = "n  N", .action = "Next / previous match", .brief = "Matches" },
        .{ .key = "Esc", .action = "Clear search or focus", .brief = "Clear" },
        .{ .key = "Drag", .action = "Copy selection", .brief = "Copy" },
        .{ .key = "Paste", .action = "Insert in search", .brief = "Into find" },
    } },
    .{ .title = "Links & images", .entries = &.{
        .{ .key = "Tab", .action = "Next link", .brief = "Next" },
        .{ .key = "Shift-Tab", .action = "Previous link", .brief = "Prev link" },
        .{ .key = "Enter", .action = "Follow link", .brief = "Follow" },
        .{ .key = "H  L", .action = "Back / forward", .brief = "History" },
        .{ .key = "z  Click", .action = "Zoom image", .brief = "Zoom" },
    } },
    .{ .title = "View", .entries = &.{
        .{ .key = "t", .action = "Toggle outline", .brief = "Outline" },
        .{ .key = "i", .action = "Toggle images", .brief = "Images" },
        .{ .key = "<  >  =", .action = "Narrow, widen, reset", .brief = "Width" },
        .{ .key = "r", .action = "Reload file", .brief = "Reload" },
        .{ .key = "?  q", .action = "Help / quit", .brief = "Help/quit" },
    } },
};

const column_width = 32;
const wide_width = 2 * column_width + 8;

fn entryCount(groups: []const Group) u16 {
    var count: u16 = 0;
    for (groups) |group| count += @intCast(group.entries.len);
    return count;
}

// Keep groups intact. Even a compact column needs the title and two margins.
fn groupsPerPage(win: Window) u16 {
    const columns: u16 = if (win.width >= wide_width) 2 else 1;
    if (win.height >= entryCount(&shortcuts) + 3) return shortcuts.len;
    if (win.height >= entryCount(shortcuts[0..2]) + 3) return 2 * columns;
    return columns;
}

pub fn helpFits(win: Window) bool {
    return win.width >= 24 and win.height >= 8;
}

pub fn nextHelpPage(win: Window, first: u16) ?u16 {
    const next = first + groupsPerPage(win);
    return if (next < shortcuts.len) next else null;
}

pub fn drawHelp(win: Window, theme: *const Theme, first: u16) void {
    assert(helpFits(win));
    const wide = win.width >= wide_width;
    const next = nextHelpPage(win, first);
    const groups = shortcuts[first .. next orelse shortcuts.len];
    const split = if (wide) groups.len / 2 else groups.len;
    const left = groups[0..split];
    const right = groups[split..];
    const rows = @max(entryCount(left), entryCount(right));
    const full_height: u16 = @intCast(3 + rows + 2 * left.len);
    const full_width: u16 = if (wide) 76 else 38;
    const margin = @min(2, win.height -| (rows + 4));
    const height = @min(win.height - margin, full_height);
    const width = @min(win.width - 2, full_width);
    const card = win.child(.{
        .x_off = (win.width - width) / 2,
        .y_off = (win.height - height) / 2,
        .width = width,
        .height = height,
    });
    drawPanel(card, theme, .help);
    const pad: u16 = if (width == full_width) 3 else if (width >= 35) 2 else 1;
    const body = card.child(.{
        .x_off = pad,
        .y_off = 1,
        .width = width - 2 * pad,
        .height = height - 2,
    });
    const compact = body.width < 27;
    const title: []const u8 = if (compact) "Keys" else "Shortcuts";
    const hint: []const u8 = if (next != null)
        "Space for more"
    else if (compact)
        "Any key closes"
    else
        "Any key to close";
    const hint_x: u16 = @intCast(body.width - hint.len);
    const bg = theme.overlay_bg;
    label(body, 0, 0, title, .{ .bold = true, .bg = bg });
    label(body, hint_x, 0, hint, .{ .dim = true, .bg = bg });
    if (body.height >= rows + 2) {
        body.child(.{ .y_off = 1, .height = 1 }).fill(.{
            .char = .{ .grapheme = "─" },
            .style = .{ .fg = theme.border, .bg = bg, .dim = !theme.has_bg },
        });
    }
    drawColumn(body.child(.{ .width = column_width }), theme, left, rows);
    if (wide) {
        drawColumn(body.child(.{ .x_off = body.width - column_width }), theme, right, rows);
    }
}

fn drawColumn(win: Window, theme: *const Theme, groups: []const Group, rows: u16) void {
    const bg = theme.overlay_bg;
    const fg = if (theme.has_fg) theme.blendSurface(theme.fg, 84) else Color.default;
    const key_width: u16 = if (win.width >= column_width) 11 else 10;
    const available = win.width - key_width;
    const headings = win.height >= 2 + rows + groups.len;
    const gaps = win.height >= 1 + rows + 2 * groups.len;
    var row: u16 = if (win.height >= rows + 2) 2 else 1;
    for (groups, 0..) |group, i| {
        if (i != 0 and gaps) row += 1;
        if (i == 1 and headings) row += rows - entryCount(groups);
        if (headings) {
            label(win, 0, row, group.title, .{ .bold = true, .bg = bg });
            row += 1;
        }
        for (group.entries) |entry| {
            const action = if (entry.action.len <= available) entry.action else entry.brief;
            label(win, 0, row, entry.key, .{ .fg = theme.accent, .bold = true, .bg = bg });
            label(win, key_width, row, action, .{ .fg = fg, .bg = bg });
            row += 1;
        }
    }
}

fn label(win: Window, x: u16, y: u16, text: []const u8, style: Style) void {
    _ = win.printSegment(.{ .text = text, .style = style }, .{
        .col_offset = x,
        .row_offset = y,
        .wrap = .none,
    });
}

pub fn toastWidth(win: Window, message: []const u8) u16 {
    return @min(win.width -| 4, 72, @max(20, win.gwidth(message) +| 6));
}

pub fn drawToast(
    win: Window,
    theme: *const Theme,
    kind: ToastKind,
    message: []const u8,
    filled: u16,
) void {
    if (win.width < 24 or win.height < 6) return;
    const width = toastWidth(win, message);
    const card = win.child(.{
        .x_off = win.width - width - 2,
        .y_off = win.height - 5,
        .width = width,
        .height = 3,
    });
    drawPanel(card, theme, .toast);
    const icon, const accent = switch (kind) {
        .warning => .{ "▲", theme.alertFg(.warning) },
        .failure => .{ "✗", theme.alertFg(.caution) },
    };
    const bg = theme.overlay_bg;
    const clip = win.gwidth(message) > width - 6;
    const limit = width - 6 - @as(u16, @intFromBool(clip));
    const text = vaxis.gwidth.truncate(message, limit, win.screen.width_method);
    label(card, 2, 1, icon, .{ .fg = accent, .bold = true, .bg = bg });
    label(card, 4, 1, text.text, .{ .bg = bg });
    if (clip) label(card, @intCast(4 + text.width), 1, "…", .{ .bg = bg });
    const inset: u16 = @intFromBool(!theme.has_bg);
    for (inset..math.clamp(filled, inset, width - inset)) |i| {
        card.writeCell(@intCast(i), 2, .{
            .char = .{ .grapheme = if (theme.has_bg) "▁" else "─" },
            .style = .{ .fg = accent, .bg = bg },
        });
    }
}

fn drawPanel(card: Window, theme: *const Theme, kind: enum { help, toast }) void {
    const screen = card.screen;
    const left: u16 = @intCast(card.x_off);
    const top: u16 = @intCast(card.y_off);
    const right = left + card.width;
    const bottom = top + card.height;
    const colors = theme.blendPalette();
    const veil: Color = if (theme.dark) .default else theme.blendSurface(theme.fg, 12);
    const shadow: Color = .{ .rgb = .{ 0, 0, 0 } };
    const first = if (kind == .help) 0 else top -| 1;
    const end = if (kind == .help) screen.height else bottom + 1;
    // Tint in place. A write to a shadow cell hides the image below it.
    for (first..end) |y| {
        const row = screen.buf[y * screen.width ..][0..screen.width];
        for (row, 0..) |*cell, x| {
            if (y >= top and y < bottom and x >= left and x < right) continue;
            // Vaxis skips cells under wide glyphs and double-height H1s.
            const scale: u16 = cell.scale.scale;
            const crosses = x + cell.char.width * scale > left and y + scale > top;
            if (x < right and y < bottom and crosses) {
                cell.* = .{ .style = .{ .bg = cell.style.bg } };
            }
            if (kind == .help and (!cell.default or !theme.dark)) fade(cell, &colors, veil, 0.25);
            if (y >= top and y < bottom and (x + 1 == left or x == right)) {
                cell.style.dim = true;
            }
            if (x > left and x <= right and y > top and y <= bottom and colors.canBlend()) {
                fade(cell, &colors, shadow, if (theme.dark) 0.88 else 0.96);
            }
        }
    }
    card.fill(.{ .style = .{ .bg = theme.overlay_bg } });
    if (!theme.has_bg) {
        _ = card.child(.{ .border = .{ .where = .all, .style = .{ .dim = true } } });
    }
}

fn fade(cell: *vaxis.Cell, colors: *const vaxis.Palette, base: Color, opacity: f32) void {
    cell.style = colors.fade(cell.style, base, opacity) orelse {
        cell.style.dim = true;
        return;
    };
    cell.default = false;
}

fn testWindow(screen: *vaxis.Screen) Window {
    return .{
        .screen = screen,
        .width = screen.width,
        .height = screen.height,
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
    };
}

test "help dims the document without erasing text, code backgrounds or links" {
    var cells: [80 * 24]vaxis.Cell = undefined;
    var screen: vaxis.Screen = .{ .width = 80, .height = 24, .buf = &cells };
    const win = testWindow(&screen);
    const theme: Theme = .fromProbe(.{ .fg = .{ 240, 240, 240 }, .bg = .{ 25, 26, 35 } });
    const style: Style = .{ .fg = theme.inline_code_fg, .bg = theme.inline_code_bg };
    win.fill(.{ .char = .{ .grapheme = "x" }, .style = style, .link = .{ .uri = "#target" } });
    drawHelp(win, &theme, 0);

    // The 76 by 17 panel occupies columns 2..78 and rows 3..20.
    for (cells, 0..) |cell, i| {
        const x = i % 80;
        const y = i / 80;
        if (x >= 2 and x < 78 and y >= 3 and y < 20) {
            try testing.expect(cell.style.bg.eql(theme.overlay_bg));
            try testing.expectEqualStrings("", cell.link.uri);
        } else {
            try testing.expectEqualStrings("x", cell.char.grapheme);
            try testing.expectEqualStrings("#target", cell.link.uri);
            try testing.expect(!cell.style.fg.eql(style.fg));
        }
    }
    const above = win.readCell(8, 2).?;
    const below = win.readCell(8, 20).?;
    try testing.expect(above.style.bg.rgb[0] > theme.bg[0]);
    try testing.expect(above.style.bg.rgb[0] < style.bg.rgb[0]);
    try testing.expect(below.style.bg.rgb[0] < above.style.bg.rgb[0]);
}

test "toast shades the original cells once and leaves the footer alone" {
    var cells: [40 * 12]vaxis.Cell = undefined;
    var screen: vaxis.Screen = .{ .width = 40, .height = 12, .buf = &cells };
    const win = testWindow(&screen);
    const theme: Theme = .fromProbe(.{ .fg = .{ 20, 20, 20 }, .bg = .{ 240, 240, 240 } });
    win.fill(.{ .char = .{ .grapheme = "z" } });
    drawToast(win, &theme, .failure, "Reload failed", 5);
    try testing.expectEqualStrings("✗", win.readCell(20, 8).?.char.grapheme);
    try testing.expectEqualStrings("▁", win.readCell(22, 9).?.char.grapheme);
    try testing.expectEqualStrings(" ", win.readCell(23, 9).?.char.grapheme);
    const bottom = win.readCell(36, 10).?;
    const corner = win.readCell(38, 10).?;
    try testing.expectEqualStrings("z", corner.char.grapheme);
    try testing.expect(bottom.style.bg.eql(corner.style.bg));
    try testing.expect(bottom.style.bg.rgb[0] < theme.bg[0]);
    for (cells[11 * 40 ..]) |cell| {
        try testing.expectEqualStrings("z", cell.char.grapheme);
        try testing.expect(cell.style.eql(.{}));
    }
}

test "a narrow toast puts the ellipsis after the last complete grapheme" {
    var cells: [24 * 8]vaxis.Cell = undefined;
    var screen: vaxis.Screen = .{ .width = 24, .height = 8, .buf = &cells };
    const win = testWindow(&screen);
    win.clear();
    drawToast(win, &.{}, .warning, "12345678901e\u{301}界abc", 0);
    try testing.expectEqualStrings("e\u{301}", win.readCell(17, 4).?.char.grapheme);
    try testing.expectEqualStrings("…", win.readCell(18, 4).?.char.grapheme);
    try testing.expectEqualStrings(" ", win.readCell(19, 4).?.char.grapheme);
}

test "an unprobed panel clips only glyphs that extend into its border" {
    var cells: [40 * 12]vaxis.Cell = undefined;
    var screen: vaxis.Screen = .{ .width = 40, .height = 12, .buf = &cells };
    const win = testWindow(&screen);
    win.fill(.{ .char = .{ .grapheme = "a" } });
    win.writeCell(17, 8, .{ .char = .{ .grapheme = "界", .width = 2 } });
    win.writeCell(24, 6, .{ .char = .{ .grapheme = "H" }, .scale = .{ .scale = 2 } });
    drawToast(win, &.{}, .warning, "Failed", 20);
    try testing.expectEqualStrings("a", win.readCell(17, 7).?.char.grapheme);
    try testing.expectEqualStrings(" ", win.readCell(17, 8).?.char.grapheme);
    try testing.expectEqualStrings(" ", win.readCell(24, 6).?.char.grapheme);
    try testing.expectEqualStrings("╰", win.readCell(18, 9).?.char.grapheme);
    try testing.expectEqualStrings("╯", win.readCell(37, 9).?.char.grapheme);
}

test "every shortcut has a complete label on wide, split and short screens" {
    var cells: [80 * 32]vaxis.Cell = undefined;
    var text: [cells.len]u8 = undefined;
    const sizes = [_][3]u16{
        // Columns, rows, expected pages.
        .{ 80, 24, 1 }, .{ 72, 13, 1 }, .{ 72, 12, 2 }, .{ 40, 32, 1 },
        .{ 40, 23, 1 }, .{ 37, 22, 2 }, .{ 30, 16, 2 }, .{ 24, 8, 4 },
    };
    for (sizes) |size| {
        const cols, const rows, const pages = size;
        var screen: vaxis.Screen = .{
            .width = cols,
            .height = rows,
            .buf = cells[0 .. cols * rows],
        };
        const win = testWindow(&screen);
        var first: u16 = 0;
        for (0..pages) |page| {
            win.clear();
            drawHelp(win, &.{}, first);
            const page_text = text[0..screen.buf.len];
            for (page_text, screen.buf) |*byte, cell| byte.* = cell.char.grapheme[0];
            const next = nextHelpPage(win, first);
            try testing.expectEqual(page + 1 < pages, next != null);
            const hint = if (next != null) "Space for more" else "Any key";
            try testing.expect(mem.find(u8, page_text, hint) != null);
            for (shortcuts[first .. next orelse shortcuts.len]) |group| {
                for (group.entries) |entry| {
                    try testing.expect(mem.find(u8, page_text, entry.key) != null);
                    try testing.expect(mem.find(u8, page_text, entry.action) != null or
                        mem.find(u8, page_text, entry.brief) != null);
                }
            }
            first = next orelse break;
        }
    }
}
