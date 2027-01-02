//! Terminal theme detection and the derived color palette.
//!
//! The viewer inherits the terminal's own foreground, background, and ANSI
//! palette. Surface colors (code blocks, quotes, tables, selections) are
//! derived by blending those probed colors, so the result sits inside any
//! light or dark theme instead of fighting it.

const std = @import("std");
const mem = std.mem;
const posix = std.posix;
const testing = std.testing;
const builtin = @import("builtin");

const vaxis = @import("vaxis");
const Color = vaxis.Color;
const Tty = vaxis.Tty;

pub const Rgb = [3]u8;

const fallback_fg: Rgb = .{ 230, 230, 230 };
const fallback_bg: Rgb = .{ 24, 24, 28 };

/// Rough xterm palette used only to tint surfaces when the terminal does not
/// answer OSC 4. Palette text colors still use ANSI indices, so the terminal
/// chooses what the user actually sees.
const fallback_palette: [16]Rgb = .{
    .{ 24, 24, 28 },    .{ 205, 49, 49 },   .{ 13, 188, 121 }, .{ 229, 229, 16 },
    .{ 36, 114, 200 },  .{ 188, 63, 188 },  .{ 17, 168, 205 }, .{ 229, 229, 229 },
    .{ 102, 102, 102 }, .{ 241, 76, 76 },   .{ 35, 209, 139 }, .{ 245, 245, 67 },
    .{ 59, 142, 234 },  .{ 214, 112, 214 }, .{ 41, 184, 219 }, .{ 255, 255, 255 },
};

// ast-grep-ignore: public-struct-field-default -- derived palette state
pub const ProbeResult = struct {
    fg: ?Rgb = null,
    bg: ?Rgb = null,
    palette: [16]?Rgb = @splat(null),

    pub fn complete(self: ProbeResult) bool {
        return self.fg != null and self.bg != null;
    }
};

pub const Alert = enum { note, tip, important, warning, caution };

// ast-grep-ignore: public-struct-field-default -- derived palette state
pub const Theme = struct {
    fg: Rgb = fallback_fg,
    bg: Rgb = fallback_bg,
    has_fg: bool = false,
    has_bg: bool = false,
    dark: bool = true,
    palette: [16]Rgb = fallback_palette,
    palette_probed: [16]bool = @splat(false),

    // Surfaces.
    code_bg: Color = .default,
    inline_code_bg: Color = .default,
    quote_bg: Color = .default,
    table_header_bg: Color = .default,
    table_alt_bg: Color = .default,
    panel_bg: Color = .default,
    overlay_bg: Color = .default,
    border: Color = .default,
    title_bg: Color = .default,
    heading_rule: Color = .default,
    heading_rule_strong: Color = .default,

    // Foreground accents. ANSI indices inherit the terminal palette.
    accent: Color = .{ .index = 6 },
    link: Color = .{ .index = 4 },
    link_underline: Color = .{ .index = 4 },
    inline_code_fg: Color = .{ .index = 3 },
    task_done_fg: Color = .{ .index = 2 },
    quote_bar: Color = .default,
    match_bg: Color = .default,
    match_current_bg: Color = .default,
    selection_bg: Color = .default,
    link_bg: Color = .default,
    alert_bgs: [5]Color = @splat(.default),
    alert_fgs: [5]Color = .{
        .{ .index = 4 },
        .{ .index = 2 },
        .{ .index = 5 },
        .{ .index = 3 },
        .{ .index = 1 },
    },

    // Syntax highlighting.
    syn_keyword: Color = .{ .index = 5 },
    syn_string: Color = .{ .index = 2 },
    syn_number: Color = .{ .index = 3 },
    syn_type: Color = .{ .index = 6 },
    syn_function: Color = .{ .index = 4 },
    syn_comment: Color = .default,
    syn_add_fg: Color = .{ .index = 2 },
    syn_del_fg: Color = .{ .index = 1 },
    syn_add_bg: Color = .default,
    syn_del_bg: Color = .default,

    pub fn fromProbe(result: ProbeResult) Theme {
        var t: Theme = .{};
        if (result.fg) |fg| {
            t.fg = fg;
            t.has_fg = true;
        }
        if (result.bg) |bg| {
            t.bg = bg;
            t.has_bg = true;
        }
        for (result.palette, 0..) |entry, i| {
            if (entry) |rgb| {
                t.palette[i] = rgb;
                t.palette_probed[i] = true;
            }
        }
        // Some terminals (including Rex with OSC 10/11 unanswered) still
        // report the ANSI palette. In that case color 0 and color 7 are the
        // best available background and foreground.
        if (!t.has_bg and t.palette_probed[0]) {
            t.bg = t.palette[0];
            t.has_bg = true;
        }
        if (!t.has_fg and t.palette_probed[7]) {
            t.fg = t.palette[7];
            t.has_fg = true;
        }
        if (t.has_bg and t.has_fg) {
            t.dark = luminance(t.bg) <= luminance(t.fg);
        } else if (t.has_bg) {
            t.dark = luminance(t.bg) < 128;
        }
        t.derive();
        return t;
    }

    fn derive(t: *Theme) void {
        // Without a probed background, keep surfaces untinted: a guessed
        // dark tint on a light terminal is worse than no tint.
        if (t.has_bg) {
            const bg = t.bg;
            const fg = if (t.has_fg) t.fg else if (t.dark) fallback_fg else fallback_bg;
            t.code_bg = .{ .rgb = mix(bg, fg, 4) };
            t.inline_code_bg = .{ .rgb = mix(bg, fg, 9) };
            t.quote_bg = .{ .rgb = mix(bg, fg, 3) };
            t.table_header_bg = .{ .rgb = mix(bg, fg, 7) };
            t.table_alt_bg = .{ .rgb = mix(bg, fg, 2) };
            t.panel_bg = .{ .rgb = mix(bg, fg, 5) };
            t.overlay_bg = if (t.dark)
                .{ .rgb = mix(bg, fg, 7) }
            else
                .{ .rgb = mix(bg, .{ 255, 255, 255 }, 75) };
            t.border = .{ .rgb = mix(bg, fg, 24) };
            t.title_bg = .{ .rgb = mix(bg, t.palette[6], 16) };
            t.heading_rule = .{ .rgb = mix(bg, fg, 14) };
            t.heading_rule_strong = .{ .rgb = mix(bg, t.palette[6], 55) };
            t.quote_bar = .{ .rgb = mix(bg, t.palette[6], 55) };
            t.match_bg = .{ .rgb = mix(bg, t.palette[3], 38) };
            t.match_current_bg = .{ .rgb = mix(bg, t.palette[3], 70) };
            t.selection_bg = .{ .rgb = mix(bg, t.palette[4], 26) };
            t.link_bg = .{ .rgb = mix(bg, t.palette[4], 20) };
            t.syn_add_bg = .{ .rgb = mix(bg, t.palette[2], 10) };
            t.syn_del_bg = .{ .rgb = mix(bg, t.palette[1], 10) };
            inline for (0..5) |i| {
                const accent = switch (i) {
                    0 => t.palette[4],
                    1 => t.palette[2],
                    2 => t.palette[5],
                    3 => t.palette[3],
                    else => t.palette[1],
                };
                t.alert_bgs[i] = .{ .rgb = mix(bg, accent, 8) };
            }
        } else {
            t.quote_bar = t.accent;
        }
    }

    pub fn alertFg(self: Theme, alert: Alert) Color {
        return self.alert_fgs[alertIndex(alert)];
    }

    pub fn alertBg(self: Theme, alert: Alert) Color {
        return self.alert_bgs[alertIndex(alert)];
    }

    pub fn paletteColor(self: Theme, index: u8) Color {
        _ = self;
        return .{ .index = index };
    }

    pub fn blendSurface(self: Theme, rgb: Rgb, percent: u16) Color {
        if (!self.has_bg) return .default;
        return .{ .rgb = mix(self.bg, rgb, percent) };
    }

    /// Include the OSC 4 fallbacks when the terminal omits OSC 10 or 11.
    pub fn blendPalette(self: *const Theme) vaxis.Palette {
        var colors: vaxis.Palette = .{
            .fg = if (self.has_fg) self.fg else null,
            .bg = if (self.has_bg) self.bg else null,
        };
        for (self.palette, 0..) |rgb, i| colors.ansi[i] = rgb;
        return colors;
    }
};

fn alertIndex(alert: Alert) usize {
    return switch (alert) {
        .note => 0,
        .tip => 1,
        .important => 2,
        .warning => 3,
        .caution => 4,
    };
}

pub fn mix(a: Rgb, b: Rgb, percent: u16) Rgb {
    const p: u32 = @min(percent, 100);
    var out: Rgb = undefined;
    for (0..3) |i| {
        const av: u32 = a[i];
        const bv: u32 = b[i];
        out[i] = @intCast((av * (100 - p) + bv * p) / 100);
    }
    return out;
}

pub fn luminance(c: Rgb) u32 {
    return (2126 * @as(u32, c[0]) + 7152 * @as(u32, c[1]) + 722 * @as(u32, c[2])) / 10000;
}

/// Parse OSC 10/11/4 replies out of a raw probe buffer.
pub fn parseProbe(buf: []const u8) ProbeResult {
    var result: ProbeResult = .{};
    var i: usize = 0;
    while (i + 2 < buf.len) {
        const esc = mem.findScalarPos(u8, buf, i, 0x1b) orelse break;
        if (buf[esc + 1] != ']') {
            i = esc + 1;
            continue;
        }
        const start = esc + 2;
        const end = blk: {
            const bel = mem.findScalarPos(u8, buf, start, 0x07);
            const st = mem.findPos(u8, buf, start, "\x1b\\");
            if (bel) |b| {
                if (st) |s| break :blk @min(b, s);
                break :blk b;
            }
            break :blk st orelse buf.len;
        };
        const payload = buf[start..end];
        applyOsc(&result, payload);
        i = end + if (end < buf.len and buf[end] == 0x1b) @as(usize, 2) else @as(usize, 1);
    }
    return result;
}

fn applyOsc(result: *ProbeResult, payload: []const u8) void {
    var fields = mem.splitScalar(u8, payload, ';');
    const code = fields.next() orelse return;
    if (mem.eql(u8, code, "10")) {
        if (fields.next()) |spec| result.fg = parseColorSpec(spec) orelse result.fg;
    } else if (mem.eql(u8, code, "11")) {
        if (fields.next()) |spec| result.bg = parseColorSpec(spec) orelse result.bg;
    } else if (mem.eql(u8, code, "4")) {
        while (fields.next()) |index_text| {
            const spec = fields.next() orelse return;
            const index = std.fmt.parseInt(u8, index_text, 10) catch return;
            if (index >= 16) continue;
            result.palette[index] = parseColorSpec(spec);
        }
    }
}

pub fn parseColorSpec(spec: []const u8) ?Rgb {
    if (spec.len == 0) return null;
    if (spec[0] == '#') {
        const hex = spec[1..];
        if (hex.len != 6) return null;
        return .{
            hexByte(hex[0..2]) orelse return null,
            hexByte(hex[2..4]) orelse return null,
            hexByte(hex[4..6]) orelse return null,
        };
    }
    const rgb_prefix = "rgb:";
    if (!mem.startsWith(u8, spec, rgb_prefix)) return null;
    const body = spec[rgb_prefix.len..];
    var parts = mem.splitScalar(u8, body, '/');
    const r = parts.next() orelse return null;
    const g = parts.next() orelse return null;
    const b = parts.next() orelse return null;
    return .{
        hexChannel(r) orelse return null,
        hexChannel(g) orelse return null,
        hexChannel(b) orelse return null,
    };
}

fn hexByte(hex: []const u8) ?u8 {
    return std.fmt.parseInt(u8, hex, 16) catch null;
}

fn hexChannel(text: []const u8) ?u8 {
    if (text.len == 0 or text.len > 4) return null;
    var value: u32 = 0;
    for (text) |c| {
        const digit = std.fmt.charToDigit(c, 16) catch return null;
        value = (value << 4) | digit;
    }
    return switch (text.len) {
        1 => @intCast(value * 17),
        2 => @intCast(value),
        3 => @intCast(value >> 4),
        4 => @intCast(value >> 8),
        else => null,
    };
}

/// Synchronously ask the terminal for its colors, with a short deadline so
/// terminals that do not answer cost only a few milliseconds at startup.
pub fn probe(tty: *Tty) Theme {
    return .fromProbe(probeResult(tty));
}

pub fn probeResult(tty: *Tty) ProbeResult {
    if (builtin.is_test) return .{};
    const w = tty.writer();
    var query_buf: [512]u8 = undefined;
    var q: usize = 0;
    const head = "\x1b]10;?\x1b\\\x1b]11;?\x1b\\";
    @memcpy(query_buf[q..][0..head.len], head);
    q += head.len;
    for (0..16) |idx| {
        q += (mem.print(query_buf[q..], "\x1b]4;{d};?\x1b\\", .{idx}) catch break).len;
    }
    w.writeAll(query_buf[0..q]) catch return .{};
    w.flush() catch return .{};

    var buf: [4096]u8 = undefined;
    var len: usize = 0;
    var result: ProbeResult = .{};
    var polls: usize = 0;
    while (polls < 8 and len < buf.len) : (polls += 1) {
        var fds = [1]posix.pollfd{.{
            .fd = tty.fd.handle,
            .events = posix.POLL.IN,
            .revents = 0,
        }};
        const wait_ms: i32 = if (polls == 0) 12 else 2;
        const ready = posix.poll(&fds, wait_ms) catch break;
        if (ready == 0) {
            if (polls > 0 and len > 0) break;
            if (polls > 0) break;
            continue;
        }
        const n = tty.read(buf[len..]) catch break;
        if (n == 0) break;
        len += n;
        result = parseProbe(buf[0..len]);
        if (result.complete() and allPaletteKnown(result)) break;
    }
    return result;
}

fn allPaletteKnown(result: ProbeResult) bool {
    for (result.palette) |entry| {
        if (entry == null) return false;
    }
    return true;
}

test "parse OSC 10 and 11 replies in rgb and hex forms" {
    const raw = "\x1b]10;rgb:cdd6/f4f4/f4f4\x1b\\\x1b]11;#1e1e2e\x07";
    const probe_result = parseProbe(raw);
    try testing.expectEqual([3]u8{ 0xcd, 0xf4, 0xf4 }, probe_result.fg.?);
    try testing.expectEqual([3]u8{ 0x1e, 0x1e, 0x2e }, probe_result.bg.?);
}

test "parse OSC 4 palette replies" {
    const raw = "\x1b]4;1;rgb:ffff/0000/1010\x1b\\\x1b]4;6;rgb:2aa1/9898/a1a1\x1b\\";
    const probe_result = parseProbe(raw);
    try testing.expectEqual([3]u8{ 0xff, 0x00, 0x10 }, probe_result.palette[1].?);
    try testing.expectEqual([3]u8{ 0x2a, 0x98, 0xa1 }, probe_result.palette[6].?);
    try testing.expectEqual(@as(?[3]u8, null), probe_result.palette[2]);
}

test "derived surfaces sit between the background and foreground" {
    const t: Theme = .fromProbe(.{
        .fg = .{ 230, 230, 230 },
        .bg = .{ 20, 20, 30 },
        .palette = @splat(null),
    });
    try testing.expect(t.has_bg);
    try testing.expect(t.dark);
    const code = t.code_bg.rgb;
    try testing.expect(code[0] > 20 and code[0] < 230);
    try testing.expect(luminance(t.match_current_bg.rgb) > luminance(t.match_bg.rgb));
    const light: Theme = .fromProbe(.{
        .fg = .{ 30, 30, 40 },
        .bg = .{ 245, 245, 240 },
        .palette = @splat(null),
    });
    try testing.expect(!light.dark);
    try testing.expect(luminance(light.code_bg.rgb) < luminance(light.bg));
}

test "no background probe leaves surfaces untinted" {
    const t: Theme = .fromProbe(.{});
    try testing.expect(!t.has_bg);
    try testing.expectEqual(Color.default, t.code_bg);
    try testing.expectEqual(Color.default, t.match_bg);
    try testing.expectEqual(Color{ .index = 6 }, t.accent);
}

test "palette fallback supplies background and foreground without OSC 10 and 11" {
    var probe_result: ProbeResult = .{};
    probe_result.palette[0] = .{ 0x1d, 0x1f, 0x21 };
    probe_result.palette[7] = .{ 0xc5, 0xc8, 0xc6 };
    const t: Theme = .fromProbe(probe_result);
    try testing.expect(t.has_bg);
    try testing.expect(t.has_fg);
    try testing.expectEqual([3]u8{ 0x1d, 0x1f, 0x21 }, t.bg);
    try testing.expectEqual([3]u8{ 0xc5, 0xc8, 0xc6 }, t.fg);
    try testing.expect(t.dark);
}
