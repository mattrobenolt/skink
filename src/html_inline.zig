//! Raw HTML fragment handling for skink.
//!
//! Markdown leaves HTML uninterpreted. Skink turns the image, picture,
//! alignment, and line-break tags it understands into inline nodes and drops
//! the rest of the tags while keeping their text.

const std = @import("std");
const ascii = std.ascii;
const mem = std.mem;
const Allocator = mem.Allocator;

const html = @import("html");

const document = @import("document.zig");
const Builder = document.Builder;
const Inline = document.Inline;

pub fn parseInto(b: *Builder, out: *std.ArrayList(Inline), src: []const u8) Allocator.Error!void {
    var i: usize = 0;
    var start: usize = 0;
    while (i < src.len) {
        if (src[i] == '<') {
            try appendText(b, out, src[start..i]);
            const next = try parseAngle(b, out, src, i, src.len);
            i = if (next > i) next else i + 1;
            start = i;
        } else {
            i += 1;
        }
    }
    try appendText(b, out, src[start..]);
}

pub fn parseFragment(b: *Builder, src: []const u8) Allocator.Error![]const Inline {
    var out: std.ArrayList(Inline) = .empty;
    defer out.deinit(b.scratch);
    try parseInto(b, &out, src);
    return b.allocator.dupe(Inline, out.items);
}

fn appendText(b: *Builder, out: *std.ArrayList(Inline), text: []const u8) Allocator.Error!void {
    var i: usize = 0;
    var start: usize = 0;
    while (i < text.len) {
        if (text[i] != '\n') {
            i += 1;
            continue;
        }
        var end = i;
        while (end > start and (text[end - 1] == ' ' or text[end - 1] == '\t')) end -= 1;
        try appendRun(b, out, text[start..end]);
        try out.append(b.scratch, .soft_break);
        i += 1;
        while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
        start = i;
    }
    try appendRun(b, out, text[start..]);
}

fn appendRun(b: *Builder, out: *std.ArrayList(Inline), text: []const u8) Allocator.Error!void {
    if (text.len == 0) return;
    const owned = try b.dupe(text);
    try out.append(b.scratch, .{ .text = owned });
}

fn appendNode(
    allocator: Allocator,
    out: *std.ArrayList(Inline),
    node: Inline,
) Allocator.Error!void {
    try out.append(allocator, node);
}

fn parseAngle(
    b: *Builder,
    out: *std.ArrayList(Inline),
    src: []const u8,
    i: usize,
    end: usize,
) Allocator.Error!usize {
    if (end - i >= 4 and mem.startsWith(u8, src[i..end], "<!--")) {
        const close = mem.findPos(u8, src, i + 4, "-->") orelse end;
        return @min(close + 3, end);
    }
    const close = mem.findScalarPos(u8, src, i + 1, '>') orelse {
        try appendText(b, out, src[i .. i + 1]);
        return i + 1;
    };
    const inner = src[i + 1 .. close];
    const trimmed = mem.trim(u8, inner, " \t");
    if (trimmed.len > 0 and mem.findAny(u8, trimmed, " \t\n<>") == null) {
        if (document.hasScheme(trimmed)) {
            const link = try b.addLinkFromUrl(trimmed);
            const child = try b.allocator.alloc(Inline, 1);
            child[0] = .{ .text = trimmed };
            try appendNode(b.scratch, out, .{ .link = .{ .children = child, .link = link } });
            return close + 1;
        }
        if (isEmail(trimmed)) {
            const url = try b.fmt("mailto:{s}", .{trimmed});
            const link = try b.addLinkFromUrl(url);
            const child = try b.allocator.alloc(Inline, 1);
            child[0] = .{ .text = trimmed };
            try appendNode(b.scratch, out, .{ .link = .{ .children = child, .link = link } });
            return close + 1;
        }
    }
    if (trimmed.len > 0 and
        (ascii.isAlphabetic(trimmed[0]) or trimmed[0] == '/' or trimmed[0] == '!'))
    {
        var lower: [16]u8 = undefined;
        const n = @min(trimmed.len, lower.len);
        for (trimmed[0..n], 0..) |c, idx| lower[idx] = ascii.toLower(c);
        const tag = lower[0..n];
        if (trimmed[0] == '/') {
            const name = mem.trim(u8, trimmed[1..], " \t\r\n");
            if (tagEquals(name, "p") or tagEquals(name, "div") or
                tagEquals(name, "center"))
            {
                b.popHtmlAlign();
            }
            return close + 1;
        }
        if (tagEquals(trimmed, "p") or tagEquals(trimmed, "div") or
            tagEquals(trimmed, "center"))
        {
            const attrs = htmlAttrs(inner);
            const explicit: ?document.Align = if (tagEquals(trimmed, "center"))
                document.Align.center
            else
                htmlAlign(attrs);
            b.pushHtmlAlign(explicit orelse b.html_align);
            return close + 1;
        }
        if (mem.startsWith(u8, tag, "br")) {
            try appendNode(b.scratch, out, .hard_break);
            return close + 1;
        }
        if (tagEquals(trimmed, "picture")) {
            if (try parsePicture(b, out, src, close + 1, end)) |next| return next;
        }
        if (tagEquals(trimmed, "img")) {
            const attrs = inner[3..];
            const img_src = findHtmlAttribute(attrs, "src");
            const img_alt = findHtmlAttribute(attrs, "alt") orelse "";
            if (img_src) |source| {
                const width = if (findHtmlAttribute(attrs, "width")) |value|
                    parseHtmlDim(value)
                else
                    null;
                const height = if (findHtmlAttribute(attrs, "height")) |value|
                    parseHtmlDim(value)
                else
                    null;
                const image_align = htmlAlign(attrs) orelse b.html_align;
                const image_index = try b.addImageWithOptions(
                    source,
                    null,
                    null,
                    img_alt,
                    width,
                    height,
                );
                try appendNode(b.scratch, out, .{
                    .image = .{
                        .index = image_index,
                        .alt = img_alt,
                        .alignment = image_align,
                    },
                });
                return close + 1;
            }
        }
        return close + 1;
    }
    try appendText(b, out, src[i .. i + 1]);
    return i + 1;
}

fn tagEquals(text: []const u8, wanted: []const u8) bool {
    if (text.len < wanted.len or !ascii.eqlIgnoreCase(text[0..wanted.len], wanted)) {
        return false;
    }
    if (text.len == wanted.len) return true;
    const next = text[wanted.len];
    return ascii.isWhitespace(next) or next == '/' or next == '>';
}

fn parsePicture(
    b: *Builder,
    out: *std.ArrayList(Inline),
    src: []const u8,
    start: usize,
    end: usize,
) Allocator.Error!?usize {
    const closing = findClosingTag(src, start, end, "picture") orelse return null;
    var tokenizer: html.Tokenizer = .init(b.scratch, .{});
    defer tokenizer.deinit();
    tokenizer.feed(src[start..closing]) catch |err| return switch (err) {
        error.InputTooLarge, error.OutOfMemory => error.OutOfMemory,
    };
    tokenizer.finish();

    var dark_src: ?[]const u8 = null;
    var light_src: ?[]const u8 = null;
    var img_src: ?[]const u8 = null;
    var alt: []const u8 = "";
    var width: ?u32 = null;
    var height: ?u32 = null;
    while (try tokenizer.next()) |token| switch (token) {
        .start_tag => |tag| {
            if (mem.eql(u8, tag.name, "source")) {
                const srcset = htmlAttribute(tag.attributes, "srcset") orelse continue;
                const media = htmlAttribute(tag.attributes, "media") orelse continue;
                const url = srcsetUrl(srcset);
                if (url.len == 0) continue;
                if (mediaScheme(media)) |dark| {
                    if (dark) {
                        if (dark_src == null) dark_src = try b.dupe(url);
                    } else if (light_src == null) {
                        light_src = try b.dupe(url);
                    }
                }
            } else if (mem.eql(u8, tag.name, "img")) {
                if (htmlAttribute(tag.attributes, "src")) |source| {
                    img_src = try b.dupe(source);
                }
                if (htmlAttribute(tag.attributes, "alt")) |value| {
                    alt = try b.dupe(value);
                }
                if (htmlAttribute(tag.attributes, "width")) |value| {
                    width = parseHtmlDim(value);
                }
                if (htmlAttribute(tag.attributes, "height")) |value| {
                    height = parseHtmlDim(value);
                }
            }
        },
        .end_tag => |tag| {
            if (mem.eql(u8, tag.name, "picture")) break;
        },
        .eof => break,
        else => {},
    };
    const base = img_src orelse light_src orelse dark_src orelse return closing;
    const image_index = try b.addImageWithOptions(
        base,
        dark_src,
        light_src,
        alt,
        width,
        height,
    );
    const image_alt = b.images.items[image_index].alt;
    try appendNode(b.scratch, out, .{
        .image = .{
            .index = image_index,
            .alt = image_alt,
            .alignment = b.html_align,
        },
    });
    return closing;
}

fn htmlAttribute(
    attributes: []const html.Tokenizer.Attribute,
    name: []const u8,
) ?[]const u8 {
    for (attributes) |attribute| {
        if (mem.eql(u8, attribute.name, name)) return attribute.value;
    }
    return null;
}

fn srcsetUrl(srcset: []const u8) []const u8 {
    var rest = mem.trimStart(u8, srcset, " \t\r\n");
    if (rest.len > 0 and rest[0] == ',') rest = mem.trimStart(u8, rest[1..], " \t\r\n");
    var stop: usize = 0;
    while (stop < rest.len and !ascii.isWhitespace(rest[stop]) and
        rest[stop] != ',') : (stop += 1)
    {}
    return rest[0..stop];
}

fn mediaScheme(media: []const u8) ?bool {
    const key = "prefers-color-scheme";
    const at = findIgnoreCase(media, key) orelse return null;
    var rest = mem.trimStart(u8, media[at + key.len ..], " \t\r\n");
    if (rest.len == 0 or rest[0] != ':') return null;
    rest = mem.trimStart(u8, rest[1..], " \t\r\n");
    if (startsWithIgnoreCase(rest, "dark")) return true;
    if (startsWithIgnoreCase(rest, "light")) return false;
    return null;
}

fn findIgnoreCase(text: []const u8, needle: []const u8) ?usize {
    if (needle.len > text.len) return null;
    var i: usize = 0;
    while (i + needle.len <= text.len) : (i += 1) {
        if (ascii.eqlIgnoreCase(text[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn startsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and ascii.eqlIgnoreCase(text[0..prefix.len], prefix);
}

fn findClosingTag(src: []const u8, start: usize, end: usize, name: []const u8) ?usize {
    var i = start;
    while (i + 2 + name.len <= end) : (i += 1) {
        if (src[i] != '<' or src[i + 1] != '/') continue;
        if (!ascii.eqlIgnoreCase(src[i + 2 .. i + 2 + name.len], name)) continue;
        var j = i + 2 + name.len;
        while (j < end and ascii.isWhitespace(src[j])) : (j += 1) {}
        if (j < end and src[j] == '>') return j + 1;
    }
    return null;
}

fn parseHtmlDim(text: []const u8) ?u32 {
    var rest = mem.trim(u8, text, " \t\r\n");
    if (mem.endsWith(u8, rest, "px")) {
        rest = mem.trimEnd(u8, rest[0 .. rest.len - 2], " \t\r\n");
    }
    if (rest.len == 0) return null;
    var value: u64 = 0;
    for (rest) |c| {
        if (!ascii.isDigit(c)) return null;
        value = value * 10 + (c - '0');
        if (value > std.math.maxInt(u32)) return null;
    }
    if (value == 0) return null;
    return @intCast(value);
}

fn htmlAttrs(inner: []const u8) []const u8 {
    var i: usize = 0;
    while (i < inner.len and ascii.isWhitespace(inner[i])) : (i += 1) {}
    while (i < inner.len and !ascii.isWhitespace(inner[i]) and inner[i] != '/') : (i += 1) {}
    return inner[i..];
}

fn htmlAlign(attrs: []const u8) ?document.Align {
    if (findHtmlAttribute(attrs, "align")) |value| {
        if (parseAlignValue(value)) |placement| return placement;
    }
    if (findHtmlAttribute(attrs, "style")) |style| return parseTextAlign(style);
    return null;
}

fn parseAlignValue(text: []const u8) ?document.Align {
    const value = mem.trim(u8, text, " \t\r\n");
    if (ascii.eqlIgnoreCase(value, "center")) return .center;
    if (ascii.eqlIgnoreCase(value, "right")) return .right;
    if (ascii.eqlIgnoreCase(value, "left")) return .left;
    return null;
}

fn parseTextAlign(style: []const u8) ?document.Align {
    const key = "text-align";
    const at = findIgnoreCase(style, key) orelse return null;
    var rest = mem.trimStart(u8, style[at + key.len ..], " \t\r\n");
    if (rest.len == 0 or rest[0] != ':') return null;
    rest = mem.trimStart(u8, rest[1..], " \t\r\n");
    var end: usize = 0;
    while (end < rest.len and rest[end] != ';') : (end += 1) {}
    const value = mem.trim(u8, rest[0..end], " \t\r\n");
    if (parseAlignValue(value)) |placement| return placement;
    var stop: usize = 0;
    while (stop < value.len and !ascii.isWhitespace(value[stop])) : (stop += 1) {}
    return parseAlignValue(value[0..stop]);
}

fn isEmail(text: []const u8) bool {
    const at = mem.findScalar(u8, text, '@') orelse return false;
    if (at == 0 or at + 1 >= text.len) return false;
    if (mem.findScalarPos(u8, text, at + 1, '@') != null) return false;
    const domain = text[at + 1 ..];
    return mem.findScalar(u8, domain, '.') != null;
}

fn findHtmlAttribute(attrs: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < attrs.len) {
        while (i < attrs.len and (ascii.isWhitespace(attrs[i]) or attrs[i] == '/')) : (i += 1) {}
        const key_start = i;
        while (i < attrs.len) : (i += 1) {
            const c = attrs[i];
            if (ascii.isWhitespace(c) or c == '=' or c == '/') break;
        }
        const key = attrs[key_start..i];
        while (i < attrs.len and ascii.isWhitespace(attrs[i])) : (i += 1) {}
        var value: ?[]const u8 = null;
        if (i < attrs.len and attrs[i] == '=') {
            i += 1;
            while (i < attrs.len and ascii.isWhitespace(attrs[i])) : (i += 1) {}
            if (i < attrs.len and (attrs[i] == '"' or attrs[i] == '\'')) {
                const quote = attrs[i];
                i += 1;
                const start = i;
                while (i < attrs.len and attrs[i] != quote) : (i += 1) {}
                value = attrs[start..i];
                if (i < attrs.len) i += 1;
            } else {
                const start = i;
                while (i < attrs.len) : (i += 1) {
                    const c = attrs[i];
                    if (ascii.isWhitespace(c) or c == '>') break;
                }
                value = attrs[start..i];
            }
        }
        if (ascii.eqlIgnoreCase(key, name)) return value;
    }
    return null;
}
