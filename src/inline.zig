//! Inline markdown parser: emphasis, code spans, links, images, autolinks,
//! entities, math, and footnote references.

const std = @import("std");
const ascii = std.ascii;
const mem = std.mem;
const Allocator = mem.Allocator;
const StaticStringMap = std.StaticStringMap;
const testing = std.testing;

const html = @import("html");

const Document = @import("document.zig");
const Builder = Document.Builder;
const Inline = Document.Inline;

const max_depth = 48;

/// Parse one run of inline markdown.
pub fn parse(b: *Builder, text: []const u8) Allocator.Error![]const Inline {
    b.resetHtmlAlign();
    defer b.resetHtmlAlign();
    return parseSlice(b, text, 0, text.len, false, 0);
}

fn parseSlice(
    b: *Builder,
    src: []const u8,
    start: usize,
    end: usize,
    in_link: bool,
    depth: usize,
) Allocator.Error![]const Inline {
    var out: std.ArrayList(Inline) = .empty;
    defer out.deinit(b.scratch);
    if (depth >= max_depth) {
        try appendText(b.scratch, &out, src[start..end]);
        const result = try finishSlice(b, &out);
        return result;
    }
    var i = start;
    while (i < end) {
        const c = src[i];
        if (c == '\\') {
            i = try parseEscape(b.scratch, &out, src, i, end);
            continue;
        }
        if (c == '\n') {
            i = try parseNewline(b.scratch, &out, src, i, end);
            continue;
        }
        if (c == '`') {
            i = try parseCodeSpan(b, &out, src, i, end);
            continue;
        }
        if (c == '*' or c == '_') {
            i = try parseEmphasis(b, &out, src, i, end, in_link, depth);
            continue;
        }
        if (c == '~') {
            i = try parseStrike(b, &out, src, i, end, in_link, depth);
            continue;
        }
        if (c == '!' and i + 1 < end and src[i + 1] == '[') {
            if (try parseImage(b, &out, src, i, end, depth)) |next| {
                i = next;
                continue;
            }
            try appendText(b.scratch, &out, src[i .. i + 1]);
            i += 1;
            continue;
        }
        if (c == '[') {
            i = try parseBracket(b, &out, src, i, end, in_link, depth);
            continue;
        }
        if (c == '<') {
            i = try parseAngle(b, &out, src, i, end);
            continue;
        }
        if (c == '&') {
            i = try parseEntity(b, &out, src, i, end);
            continue;
        }
        if (c == '$') {
            i = try parseMath(b.scratch, &out, src, i, end);
            continue;
        }
        if ((c == 'h' or c == 'w') and !in_link and isUrlStart(src, i, start, end)) {
            if (try parseBareUrl(b, &out, src, i, end)) |next| {
                i = next;
                continue;
            }
        }
        var j = i + 1;
        while (j < end and !isSpecial(src[j])) : (j += 1) {
            if ((src[j] == 'h' or src[j] == 'w') and !in_link and
                isUrlStart(src, j, start, end)) break;
        }
        try appendText(b.scratch, &out, src[i..j]);
        i = j;
    }
    const result = try finishSlice(b, &out);
    return result;
}

fn finishSlice(b: *Builder, out: *std.ArrayList(Inline)) Allocator.Error![]const Inline {
    if (out.items.len == 0) return &.{};
    return b.allocator.dupe(Inline, out.items);
}

fn isSpecial(c: u8) bool {
    return switch (c) {
        '\\', '\n', '`', '*', '_', '~', '[', '!', '<', '&', '$' => true,
        else => false,
    };
}

fn isUrlStart(src: []const u8, index: usize, start: usize, end: usize) bool {
    if (index < start or index >= end) return false;
    if (index > start) {
        const prev = src[index - 1];
        if (!(ascii.isWhitespace(prev) or prev == '(' or prev == '[' or prev == '{' or
            prev == '"' or prev == '\'' or prev == '|' or prev == '>'))
            return false;
    }
    const rest = src[index..end];
    return mem.startsWith(u8, rest, "https://") or
        mem.startsWith(u8, rest, "http://") or
        mem.startsWith(u8, rest, "www.");
}

fn appendText(
    allocator: Allocator,
    out: *std.ArrayList(Inline),
    text: []const u8,
) Allocator.Error!void {
    if (text.len == 0) return;
    if (out.items.len > 0) {
        const last = &out.items[out.items.len - 1];
        if (last.* == .text) {
            const prev = last.text;
            if (prev.ptr + prev.len == text.ptr) {
                last.text = prev.ptr[0 .. prev.len + text.len];
                return;
            }
        }
    }
    try out.append(allocator, .{ .text = text });
}

fn appendNode(
    allocator: Allocator,
    out: *std.ArrayList(Inline),
    node: Inline,
) Allocator.Error!void {
    try out.append(allocator, node);
}

fn trimTrailingSpaces(out: *std.ArrayList(Inline)) usize {
    if (out.items.len == 0) return 0;
    const last = &out.items[out.items.len - 1];
    if (last.* != .text) return 0;
    const text = last.text;
    var n: usize = 0;
    while (n < text.len and text[text.len - 1 - n] == ' ') : (n += 1) {}
    if (n == 0) return 0;
    if (n == text.len) {
        _ = out.pop();
    } else {
        last.text = text[0 .. text.len - n];
    }
    return n;
}

fn parseEscape(
    allocator: Allocator,
    out: *std.ArrayList(Inline),
    src: []const u8,
    i: usize,
    end: usize,
) Allocator.Error!usize {
    if (i + 1 < end) {
        const next = src[i + 1];
        if (next == '\n') {
            try appendNode(allocator, out, .hard_break);
            return i + 2;
        }
        if (isEscapable(next)) {
            try appendText(allocator, out, src[i + 1 .. i + 2]);
            return i + 2;
        }
    }
    try appendText(allocator, out, src[i .. i + 1]);
    return i + 1;
}

fn isEscapable(c: u8) bool {
    return switch (c) {
        '!',
        '"',
        '#',
        '$',
        '%',
        '&',
        '\'',
        '(',
        ')',
        '*',
        '+',
        ',',
        '-',
        '.',
        '/',
        ':',
        ';',
        '<',
        '=',
        '>',
        '?',
        '@',
        '[',
        '\\',
        ']',
        '^',
        '_',
        '`',
        '{',
        '|',
        '}',
        '~',
        => true,
        else => false,
    };
}

fn parseNewline(
    allocator: Allocator,
    out: *std.ArrayList(Inline),
    src: []const u8,
    i: usize,
    end: usize,
) Allocator.Error!usize {
    const spaces = trimTrailingSpaces(out);
    try appendNode(allocator, out, if (spaces >= 2) .hard_break else .soft_break);
    var j = i + 1;
    while (j < end and (src[j] == ' ' or src[j] == '\t')) : (j += 1) {}
    return j;
}

fn parseCodeSpan(
    b: *Builder,
    out: *std.ArrayList(Inline),
    src: []const u8,
    i: usize,
    end: usize,
) Allocator.Error!usize {
    var run: usize = 0;
    while (i + run < end and src[i + run] == '`') : (run += 1) {}
    var j = i + run;
    var close: ?usize = null;
    while (j < end) {
        if (src[j] == '`') {
            var n: usize = 0;
            while (j + n < end and src[j + n] == '`') : (n += 1) {}
            if (n == run) {
                close = j;
                break;
            }
            j += n;
        } else {
            j += 1;
        }
    }
    if (close == null) {
        try appendText(b.scratch, out, src[i .. i + run]);
        return i + run;
    }
    const inner_start = i + run;
    const inner_end = close.?;
    var content = src[inner_start..inner_end];
    if (content.len >= 2 and content[0] == ' ' and
        content[content.len - 1] == ' ' and !allSpaces(content))
    {
        content = content[1 .. content.len - 1];
    }
    const buf = try b.allocator.alloc(u8, content.len);
    for (content, 0..) |c, idx| buf[idx] = if (c == '\n') ' ' else c;
    try appendNode(b.scratch, out, .{ .code = buf });
    return inner_end + run;
}

fn allSpaces(text: []const u8) bool {
    for (text) |c| {
        if (c != ' ') return false;
    }
    return true;
}

fn parseEmphasis(
    b: *Builder,
    out: *std.ArrayList(Inline),
    src: []const u8,
    i: usize,
    end: usize,
    in_link: bool,
    depth: usize,
) Allocator.Error!usize {
    const ch = src[i];
    var run: usize = 0;
    while (i + run < end and src[i + run] == ch) : (run += 1) {}
    if (run > 3) {
        try appendText(b.scratch, out, src[i .. i + run]);
        return i + run;
    }
    const prev = if (i > 0) src[i - 1] else '\n';
    const next_idx = i + run;
    if (next_idx >= end or ascii.isWhitespace(src[next_idx])) {
        try appendText(b.scratch, out, src[i .. i + run]);
        return i + run;
    }
    const next = src[next_idx];
    if (ch == '_' and isWordByte(prev) and isWordByte(next)) {
        try appendText(b.scratch, out, src[i .. i + run]);
        return i + run;
    }
    const need = run;
    const closer = findCloser(src, next_idx, end, ch, need);
    if (closer == null and run > 1) {
        // Fall back to a shorter delimiter, e.g. `**a*` has no pair.
        try appendText(b.scratch, out, src[i .. i + need]);
        return i + need;
    }
    const close_start = closer orelse {
        try appendText(b.scratch, out, src[i .. i + run]);
        return i + run;
    };
    const children = try parseSlice(b, src, i + need, close_start, in_link, depth + 1);
    const node: Inline = switch (need) {
        1 => .{ .emphasis = children },
        2 => .{ .strong = children },
        3 => blk: {
            const inner = try b.allocator.alloc(Inline, 1);
            inner[0] = .{ .emphasis = children };
            break :blk .{ .strong = inner };
        },
        else => unreachable,
    };
    try appendNode(b.scratch, out, node);
    return close_start + need;
}

fn isWordByte(c: u8) bool {
    return ascii.isAlphanumeric(c);
}

fn findCloser(src: []const u8, from: usize, end: usize, ch: u8, need: usize) ?usize {
    var j = from;
    while (j < end) {
        const c = src[j];
        if (c == '\\') {
            j += 2;
            continue;
        }
        if (c == '`') {
            var run: usize = 0;
            while (j + run < end and src[j + run] == '`') : (run += 1) {}
            var k = j + run;
            var found: ?usize = null;
            while (k < end) {
                if (src[k] == '`') {
                    var n: usize = 0;
                    while (k + n < end and src[k + n] == '`') : (n += 1) {}
                    if (n == run) {
                        found = k + n;
                        break;
                    }
                    k += n;
                } else {
                    k += 1;
                }
            }
            j = found orelse (j + run);
            continue;
        }
        if (c == ch) {
            var run: usize = 0;
            while (j + run < end and src[j + run] == ch) : (run += 1) {}
            const before = if (j > 0) src[j - 1] else '\n';
            const after = if (j + run < end) src[j + run] else '\n';
            const closes = !ascii.isWhitespace(before) and
                !(ch == '_' and isWordByte(before) and isWordByte(after));
            if (closes and run >= need) return j;
            j += run;
            continue;
        }
        j += 1;
    }
    return null;
}

fn parseStrike(
    b: *Builder,
    out: *std.ArrayList(Inline),
    src: []const u8,
    i: usize,
    end: usize,
    in_link: bool,
    depth: usize,
) Allocator.Error!usize {
    if (i + 1 >= end or src[i + 1] != '~') {
        try appendText(b.scratch, out, src[i .. i + 1]);
        return i + 1;
    }
    const next_idx = i + 2;
    if (next_idx >= end or ascii.isWhitespace(src[next_idx])) {
        try appendText(b.scratch, out, src[i .. i + 2]);
        return i + 2;
    }
    var j = next_idx;
    var close: ?usize = null;
    while (j + 1 < end) : (j += 1) {
        if (src[j] == '\\') {
            j += 1;
            continue;
        }
        if (src[j] == '~' and src[j + 1] == '~' and j > 0 and !ascii.isWhitespace(src[j - 1])) {
            close = j;
            break;
        }
    }
    const close_start = close orelse {
        try appendText(b.scratch, out, src[i .. i + 2]);
        return i + 2;
    };
    const children = try parseSlice(b, src, next_idx, close_start, in_link, depth + 1);
    try appendNode(b.scratch, out, .{ .strike = children });
    return close_start + 2;
}

fn parseBracket(
    b: *Builder,
    out: *std.ArrayList(Inline),
    src: []const u8,
    i: usize,
    end: usize,
    in_link: bool,
    depth: usize,
) Allocator.Error!usize {
    if (i + 1 < end and src[i + 1] == '^') {
        const close = findCloseBracket(src, i + 2, end);
        if (close) |close_idx| {
            const id = src[i + 2 .. close_idx];
            if (id.len > 0 and mem.findAny(u8, id, " \t\n[]") == null) {
                const ref = try b.footnoteRef(id);
                try appendNode(b.scratch, out, .{ .footnote_ref = ref });
                return close_idx + 1;
            }
        }
    }
    if (in_link) {
        try appendText(b.scratch, out, src[i .. i + 1]);
        return i + 1;
    }
    if (try parseLinkAt(b, src, i, end)) |parsed| {
        const children = try parseSlice(
            b,
            src,
            parsed.text_start,
            parsed.text_end,
            true,
            depth + 1,
        );
        const link = try b.addLinkFromUrl(parsed.dest);
        try appendNode(b.scratch, out, .{ .link = .{ .children = children, .link = link } });
        return parsed.end;
    }
    try appendText(b.scratch, out, src[i .. i + 1]);
    return i + 1;
}

fn parseImage(
    b: *Builder,
    out: *std.ArrayList(Inline),
    src: []const u8,
    bang: usize,
    end: usize,
    depth: usize,
) Allocator.Error!?usize {
    const open = bang + 1;
    const parsed = (try parseLinkAt(b, src, open, end)) orelse return null;
    const alt_nodes = try parseSlice(b, src, parsed.text_start, parsed.text_end, true, depth + 1);
    const alt = try Document.inlinePlainText(b.allocator, b.scratch, alt_nodes);
    const image_index = try b.addImage(parsed.dest, alt);
    try appendNode(b.scratch, out, .{
        .image = .{ .index = image_index, .alt = alt, .alignment = b.html_align },
    });
    return parsed.end;
}

const ParsedLink = struct {
    end: usize,
    text_start: usize,
    text_end: usize,
    dest: []const u8,
};

fn findCloseBracket(src: []const u8, from: usize, end: usize) ?usize {
    var j = from;
    var depth: usize = 0;
    while (j < end) {
        const c = src[j];
        if (c == '\\') {
            j += 2;
            continue;
        }
        if (c == '`') {
            var run: usize = 0;
            while (j + run < end and src[j + run] == '`') : (run += 1) {}
            var k = j + run;
            var found: ?usize = null;
            while (k < end) {
                if (src[k] == '`') {
                    var n: usize = 0;
                    while (k + n < end and src[k + n] == '`') : (n += 1) {}
                    if (n == run) {
                        found = k + n;
                        break;
                    }
                    k += n;
                } else {
                    k += 1;
                }
            }
            j = found orelse (j + run);
            continue;
        }
        if (c == '[') {
            depth += 1;
            j += 1;
            continue;
        }
        if (c == ']') {
            if (depth == 0) return j;
            depth -= 1;
            j += 1;
            continue;
        }
        j += 1;
    }
    return null;
}

fn parseLinkAt(b: *Builder, src: []const u8, open: usize, end: usize) Allocator.Error!?ParsedLink {
    const close = findCloseBracket(src, open + 1, end) orelse return null;
    const text_start = open + 1;
    const text_end = close;
    const i = close + 1;
    if (i < end and src[i] == '(') {
        const dest_parsed = parseDestAndTitle(src, i, end) orelse return null;
        return .{
            .end = dest_parsed.end,
            .text_start = text_start,
            .text_end = text_end,
            .dest = dest_parsed.dest,
        };
    }
    if (i < end and src[i] == '[') {
        const label_close = findCloseBracket(src, i + 1, end) orelse return null;
        const explicit = src[i + 1 .. label_close];
        const label = if (explicit.len > 0) explicit else src[text_start..text_end];
        const def = b.refLookup(label) orelse return null;
        return .{
            .end = label_close + 1,
            .text_start = text_start,
            .text_end = text_end,
            .dest = def.dest,
        };
    }
    const def = b.refLookup(src[text_start..text_end]) orelse return null;
    return .{
        .end = close + 1,
        .text_start = text_start,
        .text_end = text_end,
        .dest = def.dest,
    };
}

const DestParsed = struct {
    end: usize,
    dest: []const u8,
};

fn parseDestAndTitle(src: []const u8, lparen: usize, end: usize) ?DestParsed {
    var i = lparen + 1;
    while (i < end and (src[i] == ' ' or src[i] == '\t' or src[i] == '\n')) : (i += 1) {}
    if (i < end and src[i] == ')') return .{ .end = i + 1, .dest = "" };
    var dest: []const u8 = undefined;
    if (i < end and src[i] == '<') {
        i += 1;
        const start = i;
        while (i < end and src[i] != '>' and src[i] != '\n') : (i += 1) {
            if (src[i] == '\\' and i + 1 < end) i += 1;
        }
        if (i >= end or src[i] != '>') return null;
        dest = src[start..i];
        i += 1;
    } else {
        const start = i;
        var depth: usize = 0;
        while (i < end) : (i += 1) {
            const c = src[i];
            if (c == '\\' and i + 1 < end) {
                i += 1;
                continue;
            }
            if (c == '(') {
                depth += 1;
                continue;
            }
            if (c == ')') {
                if (depth == 0) break;
                depth -= 1;
                continue;
            }
            if (ascii.isWhitespace(c)) break;
        }
        dest = src[start..i];
    }
    while (i < end and (src[i] == ' ' or src[i] == '\t' or src[i] == '\n')) : (i += 1) {}
    if (i < end and src[i] != ')') {
        const quote = src[i];
        const close_quote: u8 = switch (quote) {
            '"' => '"',
            '\'' => '\'',
            '(' => ')',
            else => return null,
        };
        i += 1;
        while (i < end and src[i] != close_quote) : (i += 1) {
            if (src[i] == '\\' and i + 1 < end) i += 1;
        }
        if (i >= end) return null;
        i += 1;
        while (i < end and (src[i] == ' ' or src[i] == '\t' or src[i] == '\n')) : (i += 1) {}
    }
    if (i >= end or src[i] != ')') return null;
    return .{ .end = i + 1, .dest = dest };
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
        try appendText(b.scratch, out, src[i .. i + 1]);
        return i + 1;
    };
    const inner = src[i + 1 .. close];
    const trimmed = mem.trim(u8, inner, " \t");
    if (trimmed.len > 0 and mem.findAny(u8, trimmed, " \t\n<>") == null) {
        if (Document.hasScheme(trimmed)) {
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
            const explicit: ?Document.Align = if (tagEquals(trimmed, "center"))
                Document.Align.center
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
    try appendText(b.scratch, out, src[i .. i + 1]);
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

fn htmlAlign(attrs: []const u8) ?Document.Align {
    if (findHtmlAttribute(attrs, "align")) |value| {
        if (parseAlignValue(value)) |placement| return placement;
    }
    if (findHtmlAttribute(attrs, "style")) |style| return parseTextAlign(style);
    return null;
}

fn parseAlignValue(text: []const u8) ?Document.Align {
    const value = mem.trim(u8, text, " \t\r\n");
    if (ascii.eqlIgnoreCase(value, "center")) return .center;
    if (ascii.eqlIgnoreCase(value, "right")) return .right;
    if (ascii.eqlIgnoreCase(value, "left")) return .left;
    return null;
}

fn parseTextAlign(style: []const u8) ?Document.Align {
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

const named_entities = StaticStringMap([]const u8).initComptime(.{
    .{ "amp", "&" },
    .{ "lt", "<" },
    .{ "gt", ">" },
    .{ "quot", "\"" },
    .{ "apos", "'" },
    .{ "nbsp", "\xc2\xa0" },
    .{ "mdash", "\xe2\x80\x94" },
    .{ "ndash", "\xe2\x80\x93" },
    .{ "hellip", "\xe2\x80\xa6" },
    .{ "rarr", "\xe2\x86\x92" },
    .{ "larr", "\xe2\x86\x90" },
    .{ "bull", "\xe2\x80\xa2" },
    .{ "middot", "\xc2\xb7" },
    .{ "copy", "\xc2\xa9" },
    .{ "reg", "\xc2\xae" },
    .{ "trade", "\xe2\x84\xa2" },
    .{ "times", "\xc3\x97" },
    .{ "deg", "\xc2\xb0" },
    .{ "laquo", "\xc2\xab" },
    .{ "raquo", "\xc2\xbb" },
    .{ "check", "\xe2\x9c\x93" },
    .{ "euro", "\xe2\x82\xac" },
    .{ "pound", "\xc2\xa3" },
    .{ "yen", "\xc2\xa5" },
});

fn parseEntity(
    b: *Builder,
    out: *std.ArrayList(Inline),
    src: []const u8,
    i: usize,
    end: usize,
) Allocator.Error!usize {
    const semi = mem.findScalarPos(u8, src, i + 1, ';') orelse {
        try appendText(b.scratch, out, src[i .. i + 1]);
        return i + 1;
    };
    if (semi - i > 12 or semi >= end) {
        try appendText(b.scratch, out, src[i .. i + 1]);
        return i + 1;
    }
    const body = src[i + 1 .. semi];
    if (body.len > 1 and body[0] == '#') {
        const cp_opt: ?u21 = blk: {
            if (body.len > 2 and (body[1] == 'x' or body[1] == 'X')) {
                const value = std.fmt.parseInt(u32, body[2..], 16) catch break :blk null;
                if (value > 0x10FFFF) break :blk null;
                break :blk @intCast(value);
            }
            const value = std.fmt.parseInt(u32, body[1..], 10) catch break :blk null;
            if (value > 0x10FFFF) break :blk null;
            break :blk @intCast(value);
        };
        if (cp_opt) |cp| {
            const buf = try b.allocator.alloc(u8, 4);
            const n = std.unicode.utf8Encode(cp, buf) catch {
                try appendText(b.scratch, out, src[i .. semi + 1]);
                return semi + 1;
            };
            try appendText(b.scratch, out, buf[0..n]);
            return semi + 1;
        }
    } else if (named_entities.get(body)) |replacement| {
        try appendText(b.scratch, out, replacement);
        return semi + 1;
    }
    try appendText(b.scratch, out, src[i .. i + 1]);
    return i + 1;
}

fn parseMath(
    allocator: Allocator,
    out: *std.ArrayList(Inline),
    src: []const u8,
    i: usize,
    end: usize,
) Allocator.Error!usize {
    if (i + 1 < end and src[i + 1] == '$') {
        const close = mem.findPos(u8, src, i + 2, "$$");
        if (close) |c| {
            if (c + 2 <= end and c > i + 2) {
                try appendNode(allocator, out, .{ .math = src[i + 2 .. c] });
                return c + 2;
            }
        }
        try appendText(allocator, out, src[i .. i + 2]);
        return i + 2;
    }
    if (i + 1 >= end or ascii.isWhitespace(src[i + 1])) {
        try appendText(allocator, out, src[i .. i + 1]);
        return i + 1;
    }
    var j = i + 1;
    while (j < end and src[j] != '\n') : (j += 1) {
        if (src[j] == '\\' and j + 1 < end) {
            j += 1;
            continue;
        }
        if (src[j] == '$' and !ascii.isWhitespace(src[j - 1]) and j > i + 1) {
            try appendNode(allocator, out, .{ .math = src[i + 1 .. j] });
            return j + 1;
        }
    }
    try appendText(allocator, out, src[i .. i + 1]);
    return i + 1;
}

fn parseBareUrl(
    b: *Builder,
    out: *std.ArrayList(Inline),
    src: []const u8,
    i: usize,
    end: usize,
) Allocator.Error!?usize {
    var j = i;
    while (j < end) : (j += 1) {
        const c = src[j];
        if (ascii.isWhitespace(c) or c == '<' or c == '>' or c == '"' or c == '`') break;
    }
    var raw_end = j;
    while (raw_end > i and isTrailingUrlPunct(src[raw_end - 1])) raw_end -= 1;
    while (raw_end > i and src[raw_end - 1] == ')') {
        const span = src[i..raw_end];
        const opens = mem.count(u8, span, "(");
        const closes = mem.count(u8, span, ")");
        if (closes > opens) raw_end -= 1 else break;
    }
    const raw = src[i..raw_end];
    const is_www = mem.startsWith(u8, raw, "www.");
    if (raw.len <= (if (is_www) @as(usize, 4) else @as(usize, 7))) return null;
    if (is_www and mem.findScalarPos(u8, raw, 4, '.') == null) return null;
    const url = if (is_www) try b.fmt("https://{s}", .{raw}) else raw;
    const link = try b.addLinkFromUrl(url);
    const child = try b.allocator.alloc(Inline, 1);
    child[0] = .{ .text = raw };
    try appendNode(b.scratch, out, .{ .link = .{ .children = child, .link = link } });
    return raw_end;
}

fn isTrailingUrlPunct(c: u8) bool {
    return switch (c) {
        '.', ',', ';', ':', '!', '?', '\'', '"' => true,
        else => false,
    };
}

test "parse plain text, code spans, and entities" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var b: Builder = .{
        .allocator = arena.allocator(),
        .scratch = testing.allocator,
        .dir = "/tmp",
    };
    defer b.deinit();
    const nodes = try parse(&b, "hello `a  b` &amp; &#65;");
    var text: std.ArrayList(u8) = .empty;
    for (nodes) |node| switch (node) {
        .text => |t| try text.appendSlice(arena.allocator(), t),
        .code => |t| try text.appendSlice(arena.allocator(), t),
        else => {},
    };
    try testing.expectEqualStrings("hello a  b & A", text.items);
}

test "parse emphasis, strong, strikethrough, and nested styles" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var b: Builder = .{
        .allocator = arena.allocator(),
        .scratch = testing.allocator,
        .dir = "/tmp",
    };
    defer b.deinit();
    const nodes = try parse(&b, "*em* **strong** ~~gone~~ ***both***");
    try testing.expectEqual(7, nodes.len);
    try testing.expect(nodes[0] == .emphasis);
    try testing.expect(nodes[2] == .strong);
    try testing.expect(nodes[4] == .strike);
    try testing.expect(nodes[6] == .strong);
    try testing.expect(nodes[6].strong[0] == .emphasis);
}

test "parse links, images, reference links, and autolinks" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var b: Builder = .{
        .allocator = arena.allocator(),
        .scratch = testing.allocator,
        .dir = "/docs",
    };
    defer b.deinit();
    try b.addRef("site", .{ .dest = "https://example.com" });
    const src = "[a](https://x.test/1) ![alt](pic.png) [b][site] " ++
        "<https://auto.test> https://bare.test/x.";
    const nodes = try parse(&b, src);
    var links: usize = 0;
    var images: usize = 0;
    for (nodes) |node| {
        switch (node) {
            .link => links += 1,
            .image => images += 1,
            else => {},
        }
    }
    try testing.expectEqual(@as(usize, 4), links);
    try testing.expectEqual(@as(usize, 1), images);
    try testing.expectEqualStrings("/docs/pic.png", b.images.items[0].source.path);
    try testing.expectEqualStrings("alt", b.images.items[0].alt);
    const ext = b.links.items[b.links.items.len - 1];
    try testing.expectEqualStrings("https://bare.test/x", ext.url);
}

test "footnote references allocate ordered numbers and links" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var b: Builder = .{
        .allocator = arena.allocator(),
        .scratch = testing.allocator,
        .dir = "/tmp",
    };
    defer b.deinit();
    const nodes = try parse(&b, "a[^one] b[^two] c[^one]");
    var refs: usize = 0;
    for (nodes) |node| {
        if (node == .footnote_ref) {
            refs += 1;
            if (refs == 1 or refs == 3) {
                try testing.expectEqual(@as(u32, 1), node.footnote_ref.number);
            }
            if (refs == 2) try testing.expectEqual(@as(u32, 2), node.footnote_ref.number);
        }
    }
    try testing.expectEqual(@as(usize, 3), refs);
    try testing.expectEqual(@as(usize, 2), b.footnotes.items.len);
    try testing.expect(b.footnotes.items[0].referenced);
}

test "hard breaks from two trailing spaces preserve the line break" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var b: Builder = .{
        .allocator = arena.allocator(),
        .scratch = testing.allocator,
        .dir = "/tmp",
    };
    defer b.deinit();
    const nodes = try parse(&b, "line one  \nline two\\\nline three");
    var hard: usize = 0;
    for (nodes) |node| {
        if (node == .hard_break) hard += 1;
    }
    try testing.expectEqual(@as(usize, 2), hard);
}

test "inline math is kept as source" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var b: Builder = .{
        .allocator = arena.allocator(),
        .scratch = testing.allocator,
        .dir = "/tmp",
    };
    defer b.deinit();
    const nodes = try parse(&b, "energy $E = mc^2$ and $$x^2$$");
    var math: usize = 0;
    for (nodes) |node| {
        if (node == .math) math += 1;
    }
    try testing.expectEqual(@as(usize, 2), math);
}
