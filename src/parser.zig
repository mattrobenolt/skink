//! Block-level markdown parser: front matter, headings, lists, quotes,
//! tables, fenced and indented code, reference and footnote definitions,
//! and HTML blocks.

const std = @import("std");
const ascii = std.ascii;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const document = @import("document.zig");
const Alert = document.Alert;
const Align = document.Align;
const Block = document.Block;
const Builder = document.Builder;
const CodeBlock = document.CodeBlock;
const Document = document.Document;
const Heading = document.Heading;
const List = document.List;
const ListItem = document.ListItem;
const Quote = document.Quote;
const Table = document.Table;
const highlight = @import("highlight.zig");
const Inline = @import("inline.zig");

pub const ParseError = Allocator.Error;

/// Parse markdown source into an owned document. "path" and "dir" are stored
/// for link and image resolution; "path" is also used as the title fallback.
pub fn parse(
    gpa: Allocator,
    source: []const u8,
    path: []const u8,
    dir: []const u8,
) ParseError!Document {
    var doc: Document = .{ .arena = .init(gpa) };
    errdefer doc.arena.deinit();
    const arena = doc.arena.allocator();

    doc.path = try arena.dupe(u8, path);
    doc.dir = try arena.dupe(u8, dir);

    var b: Builder = .{ .allocator = arena, .scratch = gpa, .dir = doc.dir };
    defer b.deinit();

    const normalized = try normalizeSource(arena, source);
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(gpa);
    try splitLines(&lines, gpa, normalized);

    var start_line: usize = 0;
    var front_title: ?[]const u8 = null;
    if (try parseFrontMatter(lines.items, &front_title)) |after| start_line = after;
    const body_lines = lines.items[start_line..];

    try collectRefs(&b, body_lines);
    doc.blocks = try parseBlocks(&b, body_lines);
    doc.title = front_title orelse firstHeadingText(doc.blocks);

    doc.links = try arena.dupe(document.Link, b.links.items);
    doc.images = try arena.dupe(document.ImageRef, b.images.items);
    doc.footnotes = try arena.dupe(document.Footnote, b.footnotes.items);
    return doc;
}

fn firstHeadingText(blocks: []const Block) ?[]const u8 {
    for (blocks) |block| {
        switch (block) {
            .heading => |h| {
                if (h.level == 1 and h.text.len > 0) return h.text;
            },
            else => {},
        }
    }
    for (blocks) |block| {
        switch (block) {
            .heading => |h| {
                if (h.text.len > 0) return h.text;
            },
            else => {},
        }
    }
    return null;
}

fn normalizeSource(arena: Allocator, source: []const u8) ParseError![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, source.len + 64);
    var i: usize = 0;
    if (source.len >= 3 and source[0] == 0xef and source[1] == 0xbb and source[2] == 0xbf) i = 3;
    var column: usize = 0;
    while (i < source.len) : (i += 1) {
        const c = source[i];
        if (c == '\r') {
            if (i + 1 < source.len and source[i + 1] == '\n') continue;
            out.appendAssumeCapacity('\n');
            column = 0;
            continue;
        }
        if (c == '\t') {
            const spaces = 4 - (column % 4);
            for (0..spaces) |_| out.appendAssumeCapacity(' ');
            column += spaces;
            continue;
        }
        out.appendAssumeCapacity(c);
        column = if (c == '\n') 0 else column + 1;
    }
    return out.items;
}

fn splitLines(
    out: *std.ArrayList([]const u8),
    allocator: Allocator,
    text: []const u8,
) ParseError!void {
    var start: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\n') {
            try out.append(allocator, text[start..i]);
            start = i + 1;
        }
    }
    if (start < text.len) try out.append(allocator, text[start..]);
}

fn parseFrontMatter(lines: []const []const u8, title: *?[]const u8) ParseError!?usize {
    if (lines.len == 0) return null;
    const first = mem.trim(u8, lines[0], " \t");
    const yaml = mem.eql(u8, first, "---");
    const toml = mem.eql(u8, first, "+++");
    if (!yaml and !toml) return null;
    var close: ?usize = null;
    var i: usize = 1;
    while (i < lines.len and i < 256) : (i += 1) {
        const t = mem.trim(u8, lines[i], " \t");
        if ((yaml and (mem.eql(u8, t, "---") or mem.eql(u8, t, "..."))) or
            (toml and mem.eql(u8, t, "+++")))
        {
            close = i;
            break;
        }
    }
    const close_idx = close orelse return null;
    for (lines[1..close_idx]) |line| {
        const t = mem.trim(u8, line, " \t");
        if (!yaml and mem.startsWith(u8, t, "title")) {
            if (mem.findScalar(u8, t, '=')) |eq| {
                const value = mem.trim(u8, t[eq + 1 ..], " \t\"'");
                if (value.len > 0) title.* = value;
            }
        } else if (yaml and mem.startsWith(u8, t, "title:")) {
            const value = mem.trim(u8, t[6..], " \t\"'");
            if (value.len > 0) title.* = value;
        }
    }
    return close_idx + 1;
}

const Fence = struct {
    ch: u8,
    len: usize,
    indent: usize,
    info: []const u8,
};

fn leadingSpaces(line: []const u8) usize {
    var n: usize = 0;
    while (n < line.len and line[n] == ' ') : (n += 1) {}
    return n;
}

fn isBlank(line: []const u8) bool {
    for (line) |c| {
        if (c != ' ' and c != '\t') return false;
    }
    return true;
}

fn trimLine(line: []const u8) []const u8 {
    return mem.trim(u8, line, " \t");
}

const AtxHeading = struct {
    level: u8,
    content: []const u8,
};

fn atxHeading(line: []const u8) ?AtxHeading {
    const indent = leadingSpaces(line);
    if (indent > 3 or indent >= line.len or line[indent] != '#') return null;
    var level: usize = 0;
    while (indent + level < line.len and line[indent + level] == '#') : (level += 1) {}
    if (level == 0 or level > 6) return null;
    const after = indent + level;
    if (after < line.len and line[after] != ' ' and line[after] != '\t') return null;
    var content = mem.trim(u8, line[after..], " \t");
    while (content.len > 0 and content[content.len - 1] == '#') {
        if (content.len == 1 or content[content.len - 2] == ' ' or
            content[content.len - 2] == '\t')
        {
            content = mem.trimEnd(u8, content[0 .. content.len - 1], " \t");
        } else break;
    }
    return .{ .level = @intCast(level), .content = content };
}

fn setextLevel(line: []const u8) ?u8 {
    const indent = leadingSpaces(line);
    if (indent > 3 or indent >= line.len) return null;
    const c = line[indent];
    if (c != '=' and c != '-') return null;
    var i = indent;
    while (i < line.len and line[i] == c) : (i += 1) {}
    while (i < line.len) : (i += 1) {
        if (line[i] != ' ' and line[i] != '\t') return null;
    }
    return if (c == '=') 1 else 2;
}

fn fenceStart(line: []const u8) ?Fence {
    const indent = leadingSpaces(line);
    if (indent > 3 or indent >= line.len) return null;
    const ch = line[indent];
    if (ch != '`' and ch != '~') return null;
    var len: usize = 0;
    while (indent + len < line.len and line[indent + len] == ch) : (len += 1) {}
    if (len < 3) return null;
    const info = mem.trim(u8, line[indent + len ..], " \t");
    if (ch == '`' and mem.findScalar(u8, info, '`') != null) return null;
    return .{ .ch = ch, .len = len, .indent = indent, .info = info };
}

fn isFenceClose(line: []const u8, fence: Fence) bool {
    const indent = leadingSpaces(line);
    if (indent > 3 or indent >= line.len or line[indent] != fence.ch) return false;
    var run: usize = 0;
    while (indent + run < line.len and line[indent + run] == fence.ch) : (run += 1) {}
    if (run < fence.len) return false;
    for (line[indent + run ..]) |c| {
        if (c != ' ' and c != '\t') return false;
    }
    return true;
}

fn thematicBreak(line: []const u8) bool {
    const indent = leadingSpaces(line);
    if (indent > 3 or indent >= line.len) return false;
    const c = line[indent];
    if (c != '-' and c != '*' and c != '_') return false;
    var count: usize = 0;
    for (line[indent..]) |ch| {
        if (ch == c) {
            count += 1;
        } else if (ch != ' ' and ch != '\t') {
            return false;
        }
    }
    return count >= 3;
}

fn quoteLine(line: []const u8) ?[]const u8 {
    const indent = leadingSpaces(line);
    if (indent > 3 or indent >= line.len or line[indent] != '>') return null;
    const rest = line[indent + 1 ..];
    if (rest.len > 0 and rest[0] == ' ') return rest[1..];
    return rest;
}

const ListMarker = struct {
    indent: usize,
    ordered: bool,
    start: u32,
    bullet: u8,
    content_col: usize,
    content: []const u8,
};

fn matchListMarker(line: []const u8) ?ListMarker {
    const indent = leadingSpaces(line);
    if (indent > 3 or indent >= line.len) return null;
    var i = indent;
    const c = line[i];
    var ordered = false;
    var start: u32 = 0;
    var bullet: u8 = c;
    if (c == '-' or c == '*' or c == '+') {
        i += 1;
    } else if (ascii.isDigit(c)) {
        const digits_start = i;
        while (i < line.len and ascii.isDigit(line[i]) and i - digits_start < 9) : (i += 1) {}
        if (i == digits_start or i >= line.len) return null;
        if (line[i] != '.' and line[i] != ')') return null;
        start = std.fmt.parseInt(u32, line[digits_start..i], 10) catch return null;
        ordered = true;
        bullet = line[i];
        i += 1;
    } else return null;
    const marker_end = i;
    if (i >= line.len) {
        return .{
            .indent = indent,
            .ordered = ordered,
            .start = start,
            .bullet = bullet,
            .content_col = marker_end + 1,
            .content = "",
        };
    }
    if (line[i] != ' ' and line[i] != '\t') return null;
    var spaces: usize = 0;
    while (i < line.len and line[i] == ' ') : (i += 1) spaces += 1;
    var content_start: usize = undefined;
    if (spaces == 0 or spaces > 4) {
        content_start = marker_end + 1;
    } else {
        content_start = marker_end + spaces;
    }
    return .{
        .indent = indent,
        .ordered = ordered,
        .start = start,
        .bullet = bullet,
        .content_col = content_start,
        .content = line[@min(content_start, line.len)..],
    };
}

const RefDefParsed = struct {
    label: []const u8,
    dest: []const u8,
    title: ?[]const u8 = null,
};

fn parseRefDef(line: []const u8) ?RefDefParsed {
    const indent = leadingSpaces(line);
    if (indent > 3 or indent >= line.len or line[indent] != '[') return null;
    var close = indent + 1;
    while (close < line.len and line[close] != ']') : (close += 1) {
        if (line[close] == '[') return null;
    }
    if (close + 1 >= line.len or line[close + 1] != ':') return null;
    const label = line[indent + 1 .. close];
    if (label.len == 0 or label[0] == '^') return null;
    var i = close + 2;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    if (i >= line.len) return null;
    var dest: []const u8 = undefined;
    if (line[i] == '<') {
        const start = i + 1;
        i = start;
        while (i < line.len and line[i] != '>') : (i += 1) {}
        if (i >= line.len) return null;
        dest = line[start..i];
        i += 1;
    } else {
        const start = i;
        while (i < line.len and line[i] != ' ' and line[i] != '\t') : (i += 1) {}
        dest = line[start..i];
    }
    if (dest.len == 0) return null;
    const rest = mem.trim(u8, line[i..], " \t");
    if (rest.len == 0) return .{ .label = label, .dest = dest };
    const quote = rest[0];
    const close_quote: u8 = switch (quote) {
        '"' => '"',
        '\'' => '\'',
        '(' => ')',
        else => return null,
    };
    var j: usize = 1;
    while (j < rest.len and rest[j] != close_quote) : (j += 1) {}
    if (j >= rest.len) return null;
    if (mem.trim(u8, rest[j + 1 ..], " \t").len != 0) return null;
    return .{ .label = label, .dest = dest, .title = rest[1..j] };
}

fn collectRefs(b: *Builder, lines: []const []const u8) ParseError!void {
    var fence: ?Fence = null;
    for (lines) |line| {
        if (fence) |f| {
            if (isFenceClose(line, f)) fence = null;
            continue;
        }
        if (fenceStart(line)) |f| {
            fence = f;
            continue;
        }
        if (parseRefDef(line)) |def| {
            try b.addRef(def.label, .{ .dest = def.dest, .title = def.title });
        }
    }
}

fn isFootnoteDef(line: []const u8) ?struct { id: []const u8, rest: []const u8 } {
    const indent = leadingSpaces(line);
    if (indent > 3) return null;
    if (indent + 2 >= line.len) return null;
    if (line[indent] != '[' or line[indent + 1] != '^') return null;
    var i = indent + 2;
    while (i < line.len and line[i] != ']') : (i += 1) {
        if (line[i] == '[' or ascii.isWhitespace(line[i])) return null;
    }
    if (i + 1 >= line.len or line[i] != ']' or line[i + 1] != ':') return null;
    const id = line[indent + 2 .. i];
    if (id.len == 0) return null;
    var rest = line[i + 2 ..];
    if (rest.len > 0 and rest[0] == ' ') rest = rest[1..];
    return .{ .id = id, .rest = rest };
}

fn parseBlocks(b: *Builder, lines: []const []const u8) ParseError![]const Block {
    var blocks: std.ArrayList(Block) = .empty;
    defer blocks.deinit(b.scratch);
    var i: usize = 0;
    while (i < lines.len) {
        const line = lines[i];
        if (isBlank(line)) {
            i += 1;
            continue;
        }
        if (parseRefDef(line)) |_| {
            i += 1;
            continue;
        }
        if (isFootnoteDef(line)) |def| {
            const consumed = try parseFootnoteDef(b, def.id, def.rest, lines, i);
            i = consumed;
            continue;
        }
        if (atxHeading(line)) |h| {
            try appendHeading(b, &blocks, h.level, h.content);
            i += 1;
            continue;
        }
        if (fenceStart(line)) |f| {
            const res = try parseFence(b, lines, i, f);
            try blocks.append(b.scratch, .{ .code = res.block });
            i = res.next;
            continue;
        }
        if (thematicBreak(line)) {
            try blocks.append(b.scratch, .rule);
            i += 1;
            continue;
        }
        if (try parseHtmlBlock(b, &blocks, lines, i)) |next| {
            i = next;
            continue;
        }
        if (quoteLine(line) != null) {
            const res = try parseQuote(b, lines, i);
            try blocks.append(b.scratch, .{ .quote = res.quote });
            i = res.next;
            continue;
        }
        if (matchListMarker(line) != null) {
            const res = try parseList(b, lines, i);
            try blocks.append(b.scratch, .{ .list = res.list });
            i = res.next;
            continue;
        }
        if (try parseTableBlock(b, lines, i)) |res| {
            try blocks.append(b.scratch, .{ .table = res.table });
            i = res.next;
            continue;
        }
        const indent = leadingSpaces(line);
        if (indent >= 4) {
            const res = try parseIndentedCode(b, lines, i);
            try blocks.append(b.scratch, .{ .code = res.block });
            i = res.next;
            continue;
        }
        const res = try parseParagraph(b, &blocks, lines, i);
        i = res;
    }
    return b.allocator.dupe(Block, blocks.items);
}

fn appendHeading(
    b: *Builder,
    blocks: *std.ArrayList(Block),
    level: u8,
    content: []const u8,
) ParseError!void {
    const inlines = try Inline.parse(b, content);
    const text = try document.inlinePlainText(b.allocator, b.scratch, inlines);
    const id = try b.slug(text);
    try blocks.append(b.scratch, .{ .heading = .{
        .level = level,
        .inlines = inlines,
        .id = id,
        .text = text,
    } });
}

fn parseFootnoteDef(
    b: *Builder,
    id: []const u8,
    rest: []const u8,
    lines: []const []const u8,
    start: usize,
) ParseError!usize {
    var content: std.ArrayList([]const u8) = .empty;
    defer content.deinit(b.scratch);
    const trimmed_rest = mem.trimStart(u8, rest, " \t");
    try content.append(b.scratch, trimmed_rest);
    var i = start + 1;
    while (i < lines.len) {
        const line = lines[i];
        if (isBlank(line)) {
            var j = i + 1;
            while (j < lines.len and isBlank(lines[j])) : (j += 1) {}
            if (j < lines.len and leadingSpaces(lines[j]) >= 2) {
                try content.append(b.scratch, "");
                i += 1;
                continue;
            }
            break;
        }
        const indent = leadingSpaces(line);
        if (indent < 2) break;
        const strip = @min(indent, 4);
        try content.append(b.scratch, line[strip..]);
        i += 1;
    }
    const parsed = try parseBlocks(b, content.items);
    try b.footnoteDefine(id, parsed);
    return i;
}

const FenceResult = struct {
    block: CodeBlock,
    next: usize,
};

fn parseFence(
    b: *Builder,
    lines: []const []const u8,
    start: usize,
    fence: Fence,
) ParseError!FenceResult {
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(b.scratch);
    var i = start + 1;
    while (i < lines.len) : (i += 1) {
        if (isFenceClose(lines[i], fence)) {
            i += 1;
            break;
        }
        if (content.items.len > 0) try content.append(b.scratch, '\n');
        const line = lines[i];
        const indent = @min(leadingSpaces(line), fence.indent);
        try content.appendSlice(b.scratch, line[indent..]);
    }
    const lang_name = firstWord(fence.info);
    const lang: highlight.Language = .fromInfo(lang_name);
    const text: []const u8 = if (content.items.len == 0)
        ""
    else
        try b.allocator.dupe(u8, content.items);
    const tokens_scratch = try highlight.tokenize(b.scratch, text, lang);
    defer if (tokens_scratch.len > 0) b.scratch.free(tokens_scratch);
    const tokens: []const highlight.Token = if (tokens_scratch.len == 0)
        &.{}
    else
        try b.allocator.dupe(highlight.Token, tokens_scratch);
    return .{
        .block = .{
            .lang = lang,
            .lang_name = lang_name,
            .text = text,
            .tokens = tokens,
        },
        .next = i,
    };
}

fn firstWord(info: []const u8) ?[]const u8 {
    const trimmed = mem.trim(u8, info, " \t");
    if (trimmed.len == 0) return null;
    var end: usize = 0;
    while (end < trimmed.len) : (end += 1) {
        const c = trimmed[end];
        if (ascii.isWhitespace(c) or c == ',') break;
    }
    if (end == 0) return null;
    return trimmed[0..end];
}

const IndentedCodeResult = struct {
    block: CodeBlock,
    next: usize,
};

fn parseIndentedCode(
    b: *Builder,
    lines: []const []const u8,
    start: usize,
) ParseError!IndentedCodeResult {
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(b.scratch);
    var i = start;
    var pending_blank: usize = 0;
    while (i < lines.len) {
        const line = lines[i];
        if (isBlank(line)) {
            pending_blank += 1;
            i += 1;
            continue;
        }
        if (leadingSpaces(line) < 4) break;
        while (pending_blank > 0) : (pending_blank -= 1) {
            try content.append(b.scratch, '\n');
        }
        if (content.items.len > 0) try content.append(b.scratch, '\n');
        try content.appendSlice(b.scratch, line[4..]);
        i += 1;
    }
    const text: []const u8 = if (content.items.len == 0)
        ""
    else
        try b.allocator.dupe(u8, content.items);
    const tokens_scratch = try highlight.tokenize(b.scratch, text, .plain);
    defer if (tokens_scratch.len > 0) b.scratch.free(tokens_scratch);
    const tokens: []const highlight.Token = if (tokens_scratch.len == 0)
        &.{}
    else
        try b.allocator.dupe(highlight.Token, tokens_scratch);
    return .{
        .block = .{ .lang = .plain, .text = text, .tokens = tokens },
        .next = i,
    };
}

fn parseHtmlBlock(
    b: *Builder,
    blocks: *std.ArrayList(Block),
    lines: []const []const u8,
    start: usize,
) ParseError!?usize {
    const line = lines[start];
    const indent = leadingSpaces(line);
    if (indent > 3 or indent >= line.len or line[indent] != '<') return null;
    const first = line[indent..];
    if (first.len <= 1) return null;
    const second = first[1];
    if (!(ascii.isAlphabetic(second) or second == '/' or second == '!')) return null;
    if (mem.startsWith(u8, first, "<!--")) {
        var i = start;
        while (i < lines.len) : (i += 1) {
            if (mem.findPos(u8, lines[i], 0, "-->") != null) return i + 1;
        }
        return lines.len;
    }
    var end = start;
    while (end < lines.len and !isBlank(lines[end])) : (end += 1) {}
    const block_lines = lines[start..end];
    if (htmlHeadingLevel(block_lines)) |info| {
        const inner = extractHtmlHeadingContent(block_lines, info.level) orelse {
            const joined = try joinLines(b.allocator, block_lines);
            const inlines = try Inline.parse(b, joined);
            if (inlines.len > 0) try blocks.append(b.scratch, .{ .paragraph = inlines });
            return end;
        };
        try appendHeading(b, blocks, info.level, mem.trim(u8, inner, " \t\r\n"));
        return end;
    }
    const joined = try joinLines(b.allocator, block_lines);
    const inlines = try Inline.parse(b, joined);
    if (inlines.len > 0) try blocks.append(b.scratch, .{ .paragraph = inlines });
    return end;
}

const HtmlHeadingInfo = struct { level: u8 };

fn htmlHeadingLevel(block_lines: []const []const u8) ?HtmlHeadingInfo {
    if (block_lines.len == 0) return null;
    const first = mem.trimStart(u8, block_lines[0], " \t");
    if (first.len < 3 or first[0] != '<' or first[1] != 'h' and first[1] != 'H') return null;
    const digit = first[2];
    if (digit < '1' or digit > '6') return null;
    if (first.len > 3 and first[3] != '>' and first[3] != ' ') return null;
    return .{ .level = digit - '0' };
}

fn extractHtmlHeadingContent(block_lines: []const []const u8, level: u8) ?[]const u8 {
    const first = mem.trimStart(u8, block_lines[0], " \t");
    const open_end = mem.findScalar(u8, first, '>') orelse return null;
    var close_tag_buf: [8]u8 = undefined;
    const close_tag = mem.print(&close_tag_buf, "</h{d}>", .{level}) catch return null;
    if (block_lines.len == 1) {
        const lower_search = mem.findPos(u8, first, open_end + 1, close_tag) orelse
            findCaseInsensitive(first, open_end + 1, close_tag) orelse return null;
        return first[open_end + 1 .. lower_search];
    }
    return null;
}

fn findCaseInsensitive(haystack: []const u8, start: usize, needle: []const u8) ?usize {
    if (needle.len > haystack.len) return null;
    var i = start;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn joinLines(allocator: Allocator, lines: []const []const u8) ParseError![]const u8 {
    var total: usize = 0;
    for (lines, 0..) |line, idx| {
        total += line.len;
        if (idx + 1 < lines.len) total += 1;
    }
    const buf = try allocator.alloc(u8, total);
    var at: usize = 0;
    for (lines, 0..) |line, idx| {
        @memcpy(buf[at..][0..line.len], line);
        at += line.len;
        if (idx + 1 < lines.len) {
            buf[at] = '\n';
            at += 1;
        }
    }
    return buf;
}

const QuoteResult = struct {
    quote: Quote,
    next: usize,
};

fn parseQuote(b: *Builder, lines: []const []const u8, start: usize) ParseError!QuoteResult {
    var quote_lines: std.ArrayList([]const u8) = .empty;
    defer quote_lines.deinit(b.scratch);
    var i = start;
    while (i < lines.len) : (i += 1) {
        const rest = quoteLine(lines[i]) orelse break;
        try quote_lines.append(b.scratch, rest);
    }
    var alert: ?Alert = null;
    for (quote_lines.items, 0..) |line, idx| {
        const trimmed = trimLine(line);
        if (trimmed.len == 0) continue;
        alert = parseAlertMarker(trimmed);
        if (alert != null) {
            _ = quote_lines.orderedRemove(idx);
        }
        break;
    }
    var content = quote_lines.items;
    while (content.len > 0 and isBlank(content[0])) content = content[1..];
    const blocks = try parseBlocks(b, content);
    return .{
        .quote = .{ .blocks = blocks, .alert = alert },
        .next = i,
    };
}

fn parseAlertMarker(trimmed: []const u8) ?Alert {
    if (trimmed.len < 4 or trimmed[0] != '[' or trimmed[1] != '!' or
        trimmed[trimmed.len - 1] != ']') return null;
    const name = trimmed[2 .. trimmed.len - 1];
    if (ascii.eqlIgnoreCase(name, "NOTE")) return .note;
    if (ascii.eqlIgnoreCase(name, "TIP")) return .tip;
    if (ascii.eqlIgnoreCase(name, "IMPORTANT")) return .important;
    if (ascii.eqlIgnoreCase(name, "WARNING")) return .warning;
    if (ascii.eqlIgnoreCase(name, "CAUTION")) return .caution;
    return null;
}

const ListResult = struct {
    list: List,
    next: usize,
};

fn parseList(b: *Builder, lines: []const []const u8, start: usize) ParseError!ListResult {
    const first = matchListMarker(lines[start]).?;
    var items: std.ArrayList(ListItem) = .empty;
    defer items.deinit(b.scratch);
    var loose = false;
    var i = start;
    while (i < lines.len) {
        const marker = matchListMarker(lines[i]) orelse break;
        if (marker.ordered != first.ordered or marker.bullet != first.bullet) break;
        if (marker.indent != first.indent) break;
        const content_indent = marker.content_col;
        var item_lines: std.ArrayList([]const u8) = .empty;
        defer item_lines.deinit(b.scratch);
        var task: ?bool = null;
        var first_content = marker.content;
        if (parseTaskMarker(first_content)) |t| {
            task = t.checked;
            first_content = t.rest;
        }
        try item_lines.append(b.scratch, first_content);
        i += 1;
        var saw_blank = false;
        while (i < lines.len) {
            const line = lines[i];
            if (isBlank(line)) {
                var j = i + 1;
                while (j < lines.len and isBlank(lines[j])) : (j += 1) {}
                if (j >= lines.len) {
                    i = j;
                    break;
                }
                const next_marker = matchListMarker(lines[j]);
                if (next_marker != null and next_marker.?.indent < content_indent) {
                    const sibling = next_marker.?.ordered == first.ordered and
                        next_marker.?.bullet == first.bullet and
                        next_marker.?.indent == first.indent;
                    if (sibling) loose = true;
                    i = j;
                    break;
                }
                if (leadingSpaces(lines[j]) >= content_indent) {
                    saw_blank = true;
                    try item_lines.append(b.scratch, "");
                    i += 1;
                    continue;
                }
                i = j;
                break;
            }
            const nested_marker = matchListMarker(line);
            if (nested_marker != null and nested_marker.?.indent <= marker.indent) break;
            const indent = leadingSpaces(line);
            if (indent >= content_indent) {
                try item_lines.append(b.scratch, line[content_indent..]);
                i += 1;
                continue;
            }
            if (nested_marker == null and !isInterruptLine(line)) {
                try item_lines.append(b.scratch, mem.trimStart(u8, line, " \t"));
                i += 1;
                continue;
            }
            break;
        }
        if (saw_blank) loose = true;
        while (item_lines.items.len > 0 and isBlank(item_lines.items[item_lines.items.len - 1])) {
            _ = item_lines.pop();
        }
        const blocks = try parseBlocks(b, item_lines.items);
        try items.append(b.scratch, .{ .blocks = blocks, .task = task });
    }
    return .{
        .list = .{
            .ordered = first.ordered,
            .start = if (first.ordered) first.start else 0,
            .loose = loose,
            .items = try b.allocator.dupe(ListItem, items.items),
        },
        .next = i,
    };
}

fn parseTaskMarker(content: []const u8) ?struct { checked: bool, rest: []const u8 } {
    if (content.len < 3 or content[0] != '[' or content[2] != ']') return null;
    if (content.len > 3 and content[3] != ' ' and content[3] != '\t') return null;
    const check = content[1];
    if (check != ' ' and check != 'x' and check != 'X') return null;
    var rest = content[3..];
    if (rest.len > 0 and (rest[0] == ' ' or rest[0] == '\t')) rest = rest[1..];
    return .{ .checked = check == 'x' or check == 'X', .rest = rest };
}

fn isInterruptLine(line: []const u8) bool {
    if (atxHeading(line) != null) return true;
    if (fenceStart(line) != null) return true;
    if (thematicBreak(line)) return true;
    if (quoteLine(line) != null) return true;
    if (parseRefDef(line) != null) return true;
    if (isFootnoteDef(line) != null) return true;
    return false;
}

const TableResult = struct {
    table: Table,
    next: usize,
};

fn parseTableBlock(b: *Builder, lines: []const []const u8, start: usize) ParseError!?TableResult {
    if (start + 1 >= lines.len) return null;
    const header_line = lines[start];
    if (mem.findScalar(u8, header_line, '|') == null) return null;
    const delimiter_line = lines[start + 1];
    const maybe_aligns = parseDelimiterRow(b.scratch, delimiter_line) catch return null;
    const aligns_scratch = maybe_aligns orelse return null;
    defer b.scratch.free(aligns_scratch);
    const aligns = try b.allocator.dupe(Align, aligns_scratch);
    const header_cells_text = try splitTableCells(b.scratch, header_line);
    defer b.scratch.free(header_cells_text);
    if (header_cells_text.len != aligns.len) return null;
    var header: std.ArrayList(document.Cell) = .empty;
    defer header.deinit(b.scratch);
    for (header_cells_text) |cell| {
        try header.append(b.scratch, try Inline.parse(b, mem.trim(u8, cell, " \t")));
    }
    var rows: std.ArrayList([]const document.Cell) = .empty;
    defer rows.deinit(b.scratch);
    var i = start + 2;
    while (i < lines.len) {
        const line = lines[i];
        if (isBlank(line)) break;
        if (isInterruptLine(line)) break;
        if (mem.findScalar(u8, line, '|') == null) break;
        const cell_texts = try splitTableCells(b.scratch, line);
        defer b.scratch.free(cell_texts);
        const cells = try b.allocator.alloc(document.Cell, aligns.len);
        for (0..aligns.len) |c| {
            const text = if (c < cell_texts.len) mem.trim(u8, cell_texts[c], " \t") else "";
            cells[c] = try Inline.parse(b, text);
        }
        try rows.append(b.scratch, cells);
        i += 1;
    }
    return .{
        .table = .{
            .alignment = aligns,
            .header = try b.allocator.dupe(document.Cell, header.items),
            .rows = try b.allocator.dupe([]const document.Cell, rows.items),
        },
        .next = i,
    };
}

fn parseDelimiterRow(allocator: Allocator, line: []const u8) ParseError!?[]const Align {
    const trimmed = mem.trim(u8, line, " \t");
    if (mem.findScalar(u8, trimmed, '|') == null) return null;
    var cells: std.ArrayList([]const u8) = .empty;
    defer cells.deinit(allocator);
    try splitTableCellsInto(allocator, trimmed, &cells);
    if (cells.items.len == 0) return null;
    var aligns: std.ArrayList(Align) = .empty;
    for (cells.items) |raw| {
        const cell = mem.trim(u8, raw, " \t");
        if (cell.len == 0) return null;
        const left = cell[0] == ':';
        const right = cell[cell.len - 1] == ':';
        const body = cell[@intFromBool(left) .. cell.len - @intFromBool(right)];
        if (body.len == 0) return null;
        for (body) |c| {
            if (c != '-') return null;
        }
        const alignment: Align = if (left and right)
            .center
        else if (right)
            .right
        else if (left)
            .left
        else
            .none;
        try aligns.append(allocator, alignment);
    }
    const list = try aligns.toOwnedSlice(allocator);
    return list;
}

fn splitTableCells(allocator: Allocator, line: []const u8) ParseError![][]const u8 {
    var cells: std.ArrayList([]const u8) = .empty;
    try splitTableCellsInto(allocator, mem.trim(u8, line, " \t"), &cells);
    return cells.toOwnedSlice(allocator);
}

fn splitTableCellsInto(
    allocator: Allocator,
    trimmed: []const u8,
    cells: *std.ArrayList([]const u8),
) ParseError!void {
    var start: usize = 0;
    if (trimmed.len > 0 and trimmed[0] == '|') start = 1;
    var end = trimmed.len;
    if (end > start and trimmed[end - 1] == '|' and
        !(end >= 2 and trimmed[end - 2] == '\\')) end -= 1;
    var cell_start = start;
    var i = start;
    var tick_run: usize = 0;
    while (i < end) : (i += 1) {
        const c = trimmed[i];
        if (c == '\\' and i + 1 < end) {
            i += 1;
            continue;
        }
        if (c == '`') {
            var run: usize = 0;
            while (i + run < end and trimmed[i + run] == '`') : (run += 1) {}
            tick_run = if (tick_run == 0) run else if (tick_run == run) 0 else tick_run;
            i += run - 1;
            continue;
        }
        if (c == '|' and tick_run == 0) {
            try cells.append(allocator, trimmed[cell_start..i]);
            cell_start = i + 1;
        }
    }
    try cells.append(allocator, trimmed[cell_start..end]);
}

fn parseParagraph(
    b: *Builder,
    blocks: *std.ArrayList(Block),
    lines: []const []const u8,
    start: usize,
) ParseError!usize {
    var para_lines: std.ArrayList([]const u8) = .empty;
    defer para_lines.deinit(b.scratch);
    var i = start;
    while (i < lines.len) {
        const line = lines[i];
        if (isBlank(line)) break;
        if (para_lines.items.len > 0) {
            if (setextLevel(line)) |level| {
                const joined = try joinLines(b.allocator, para_lines.items);
                try appendHeading(b, blocks, level, mem.trim(u8, joined, " \t"));
                return i + 1;
            }
            if (isInterruptLine(line)) break;
            if (matchListMarker(line) != null) break;
        }
        try para_lines.append(b.scratch, line);
        i += 1;
    }
    const joined = try joinLines(b.allocator, para_lines.items);
    const inlines = try Inline.parse(b, joined);
    if (inlines.len > 0) try blocks.append(b.scratch, .{ .paragraph = inlines });
    return i;
}

test "parse headings, paragraphs, and front matter" {
    const src =
        \\---
        \\title: Demo
        \\---
        \\# Hello *world*
        \\
        \\A paragraph with **bold** text.
    ;
    var doc = try parse(testing.allocator, src, "/tmp/demo.md", "/tmp");
    defer doc.deinit();
    try testing.expectEqualStrings("Demo", doc.title.?);
    try testing.expectEqual(@as(usize, 2), doc.blocks.len);
    try testing.expectEqual(@as(u8, 1), doc.blocks[0].heading.level);
    try testing.expectEqualStrings("Hello world", doc.blocks[0].heading.text);
    try testing.expectEqualStrings("hello-world", doc.blocks[0].heading.id);
    try testing.expect(doc.blocks[1] == .paragraph);
}

test "parse fenced code with language and tokens" {
    const src =
        \\```zig
        \\const x = 42;
        \\```
    ;
    var doc = try parse(testing.allocator, src, "/tmp/code.md", "/tmp");
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 1), doc.blocks.len);
    const code = doc.blocks[0].code;
    try testing.expectEqual(highlight.Language.zig, code.lang);
    try testing.expectEqualStrings("const x = 42;", code.text);
    try testing.expect(code.tokens.len >= 2);
}

test "parse lists with nesting, ordering, and tasks" {
    const src =
        \\- one
        \\  - nested
        \\- [x] done
        \\
        \\1. first
        \\2. second
    ;
    var doc = try parse(testing.allocator, src, "/tmp/list.md", "/tmp");
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 2), doc.blocks.len);
    const list = doc.blocks[0].list;
    try testing.expectEqual(@as(usize, 2), list.items.len);
    try testing.expect(list.items[0].blocks[1] == .list);
    try testing.expectEqual(true, list.items[1].task.?);
    const ordered = doc.blocks[1].list;
    try testing.expect(ordered.ordered);
    try testing.expectEqual(@as(u32, 1), ordered.start);
    try testing.expectEqual(@as(usize, 2), ordered.items.len);
}

test "parse tables with alignments" {
    const src =
        \\| Name | Count | Note |
        \\|:-----|------:|:----:|
        \\| a    | 1     | x    |
        \\| b    | 22    | y    |
    ;
    var doc = try parse(testing.allocator, src, "/tmp/table.md", "/tmp");
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 1), doc.blocks.len);
    const table = doc.blocks[0].table;
    try testing.expectEqual(@as(usize, 3), table.header.len);
    try testing.expectEqual(Align.left, table.alignment[0]);
    try testing.expectEqual(Align.right, table.alignment[1]);
    try testing.expectEqual(Align.center, table.alignment[2]);
    try testing.expectEqual(@as(usize, 2), table.rows.len);
}

test "parse quotes, alerts, rules, and footnotes" {
    const src =
        \\> [!NOTE]
        \\> quoted text
        \\
        \\---
        \\
        \\Body[^a] text.
        \\
        \\[^a]: Footnote body.
    ;
    var doc = try parse(testing.allocator, src, "/tmp/q.md", "/tmp");
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 3), doc.blocks.len);
    try testing.expectEqual(Alert.note, doc.blocks[0].quote.alert.?);
    try testing.expect(doc.blocks[1] == .rule);
    try testing.expectEqual(@as(usize, 1), doc.footnotes.len);
    try testing.expect(doc.footnotes[0].referenced);
    try testing.expectEqual(@as(usize, 1), doc.footnotes[0].blocks.len);
}

test "parse html blocks as images, links, and headings" {
    const src =
        \\<p align="center">
        \\  <img src="logo.png" alt="logo">
        \\</p>
        \\
        \\<h2>Centered Heading</h2>
    ;
    var doc = try parse(testing.allocator, src, "/tmp/readme.md", "/tmp");
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 2), doc.blocks.len);
    try testing.expect(doc.blocks[0] == .paragraph);
    try testing.expectEqual(@as(usize, 1), doc.images.len);
    try testing.expectEqualStrings("/tmp/logo.png", doc.images[0].source.path);
    try testing.expectEqualStrings("Centered Heading", doc.blocks[1].heading.text);
}

test "picture picks theme sources and image size hints" {
    const src =
        \\<p>
        \\  <picture>
        \\    <source media="(prefers-color-scheme: dark)" srcset="dark.svg" />
        \\    <source media="(prefers-color-scheme: light)" srcset="light.svg" />
        \\    <img alt="Kiba" src="fallback.svg" height="48" />
        \\  </picture>
        \\</p>
        \\
        \\<img src="chart.svg" width="840px" height="132" alt="chart">
    ;
    var doc = try parse(testing.allocator, src, "/tmp/readme.md", "/tmp");
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 2), doc.images.len);
    const logo = doc.images[0];
    try testing.expectEqualStrings("/tmp/fallback.svg", logo.source.path);
    try testing.expectEqualStrings("/tmp/dark.svg", logo.sourceFor(true).path);
    try testing.expectEqualStrings("/tmp/light.svg", logo.sourceFor(false).path);
    try testing.expectEqualStrings("Kiba", logo.alt);
    try testing.expectEqual(@as(?u32, null), logo.width_hint);
    try testing.expectEqual(@as(?u32, 48), logo.height_hint);
    const chart = doc.images[1];
    try testing.expectEqual(@as(?u32, 840), chart.width_hint);
    try testing.expectEqual(@as(?u32, 132), chart.height_hint);
    try testing.expectEqualStrings("chart", chart.alt);
}

test "html alignment applies to images" {
    const src =
        \\<p align="center"><img src="center.png" alt="c"></p>
        \\
        \\<p style="text-align: right"><img src="right.png" alt="r"></p>
        \\
        \\<p><img src="left.png" alt="l"></p>
        \\
        \\<center><img src="center2.png" alt="c2"></center>
    ;
    var doc = try parse(testing.allocator, src, "/tmp/align.md", "/tmp");
    defer doc.deinit();
    const expected = [_]Align{ .center, .right, .none, .center };
    try testing.expectEqual(expected.len, doc.blocks.len);
    for (doc.blocks, expected) |block, want| {
        try testing.expect(block == .paragraph);
        var found = false;
        for (block.paragraph) |node| {
            if (node == .image) {
                try testing.expectEqual(want, node.image.alignment);
                found = true;
            }
        }
        try testing.expect(found);
    }
}

test "indented continuation lines inside list items do not loop" {
    const src =
        \\ - python: added `Decompressor::can_accept_more_data` method and optional
        \\           `output_buffer_limit` argument `Decompressor::process`;
    ;
    var doc = try parse(testing.allocator, src, "/tmp/cont.md", "/tmp");
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 1), doc.blocks.len);
    try testing.expect(doc.blocks[0] == .list);
}

test "a blank line before a different list type ends the list without loosening it" {
    const src =
        \\- one
        \\- two
        \\
        \\1. first
        \\2. second
        \\
        \\9) ninth
        \\10) tenth
    ;
    var doc = try parse(testing.allocator, src, "/tmp/lists.md", "/tmp");
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 3), doc.blocks.len);
    try testing.expect(!doc.blocks[0].list.loose);
    try testing.expect(!doc.blocks[1].list.loose);
    try testing.expect(!doc.blocks[2].list.loose);
    try testing.expectEqual(@as(u32, 9), doc.blocks[2].list.start);
}
