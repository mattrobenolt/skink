//! Block-level markdown parser built on baskingspot/markdown events.
//!
//! The markdown parser supplies CommonMark and GFM blocks, inlines, and byte
//! spans. Skink layers its own front matter, footnote, math, alert, and HTML
//! handling around those events.

const std = @import("std");
const ascii = std.ascii;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const markdown = @import("markdown");

const document = @import("document.zig");
const Alert = document.Alert;
const Align = document.Align;
const Block = document.Block;
const Builder = document.Builder;
const CodeBlock = document.CodeBlock;
const Document = document.Document;
const Heading = document.Heading;
const Inline = document.Inline;
const List = document.List;
const ListItem = document.ListItem;
const Quote = document.Quote;
const Table = document.Table;
const highlight = @import("highlight.zig");
const html_inline = @import("html_inline.zig");

pub const ParseError = markdown.Parser.InitError;

const Reader = struct {
    parser: *markdown.Parser,

    fn next(self: *Reader) Allocator.Error!?markdown.Event {
        return self.parser.next();
    }
};

const FootnoteDef = struct {
    id: []const u8,
    content: []const u8,
    start: u32,
};

const Prep = struct {
    source: []const u8,
    work: []u8,
    front_title: ?[]const u8,
    defs: []const FootnoteDef,
    next_def: usize = 0,
    decoded_work: bool = false,

    fn deinit(self: *Prep, scratch: Allocator) void {
        scratch.free(self.defs);
        self.* = undefined;
    }

    fn emitDefsBefore(self: *Prep, b: *Builder, limit: u32) ParseError!void {
        while (self.next_def < self.defs.len and self.defs[self.next_def].start < limit) {
            const def = self.defs[self.next_def];
            self.next_def += 1;
            const blocks = try parseStandaloneBlocks(b, def.content);
            try b.footnoteDefine(def.id, blocks);
        }
    }
};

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

    var prep = try prepare(b.scratch, &b, source);
    defer prep.deinit(b.scratch);

    var parser: markdown.Parser = try .init(gpa, prep.work, .{ .extensions = .full });
    defer parser.deinit();
    var reader: Reader = .{ .parser = &parser };

    var blocks: std.ArrayList(Block) = .empty;
    defer blocks.deinit(gpa);
    try parseTopLevel(&b, &prep, &reader, &blocks);

    doc.blocks = try arena.dupe(Block, blocks.items);
    doc.title = prep.front_title orelse firstHeadingText(doc.blocks);
    doc.links = try arena.dupe(document.Link, b.links.items);
    doc.images = try arena.dupe(document.ImageRef, b.images.items);
    doc.footnotes = try arena.dupe(document.Footnote, b.footnotes.items);
    return doc;
}

fn prepare(scratch: Allocator, b: *Builder, source: []const u8) ParseError!Prep {
    const work = try b.allocator.dupe(u8, source);
    var prep: Prep = .{
        .source = source,
        .work = work,
        .front_title = null,
        .defs = &.{},
    };
    if (frontMatter(source)) |fm| {
        prep.front_title = if (fm.title) |title| try b.dupe(title) else null;
        maskRange(work, 0, fm.end);
    }
    var defs: std.ArrayList(FootnoteDef) = .empty;
    errdefer defs.deinit(scratch);
    try scanFootnotes(scratch, b, &defs, source, work);
    prep.defs = try defs.toOwnedSlice(scratch);
    return prep;
}

fn firstHeadingText(blocks: []const Block) ?[]const u8 {
    for (blocks) |block| switch (block) {
        .heading => |h| if (h.level == 1 and h.text.len > 0) return h.text,
        else => {},
    };
    for (blocks) |block| switch (block) {
        .heading => |h| if (h.text.len > 0) return h.text,
        else => {},
    };
    return null;
}

fn parseTopLevel(
    b: *Builder,
    prep: *Prep,
    reader: *Reader,
    blocks: *std.ArrayList(Block),
) ParseError!void {
    while (try reader.next()) |event| {
        try prep.emitDefsBefore(b, event.span.start);
        switch (event.data) {
            .enter => |element| try handleBlock(
                b,
                reader,
                prep.source,
                event.span,
                element,
                blocks,
            ),
            .thematic_break => try blocks.append(b.scratch, .rule),
            else => {},
        }
    }
    try prep.emitDefsBefore(b, std.math.maxInt(u32));
}

fn parseBlocks(
    b: *Builder,
    reader: *Reader,
    source: []const u8,
    stop_at_exit: bool,
    blocks: *std.ArrayList(Block),
) ParseError!void {
    while (try reader.next()) |event| {
        switch (event.data) {
            .enter => |element| try handleBlock(b, reader, source, event.span, element, blocks),
            .thematic_break => try blocks.append(b.scratch, .rule),
            .exit => if (stop_at_exit) return,
            else => {},
        }
    }
}

fn handleBlock(
    b: *Builder,
    reader: *Reader,
    source: []const u8,
    span: markdown.Event.Span,
    element: markdown.Event.Element,
    blocks: *std.ArrayList(Block),
) ParseError!void {
    switch (element) {
        .heading => |heading| {
            const inlines = try parseInlines(b, reader, source);
            const text = try document.inlinePlainText(b.allocator, b.scratch, inlines);
            const id = try b.slug(text);
            try blocks.append(b.scratch, .{ .heading = .{
                .level = @intCast(heading.level),
                .inlines = inlines,
                .id = id,
                .text = text,
            } });
        },
        .paragraph => {
            const inlines = try parseInlines(b, reader, source);
            if (inlines.len > 0) try blocks.append(b.scratch, .{ .paragraph = inlines });
        },
        .code_block => |code| try parseCodeBlock(b, reader, code, blocks),
        .html_block => try parseHtmlBlock(b, reader, span, blocks),
        .block_quote => try parseQuote(b, reader, source, span, blocks),
        .list => |list| try parseList(b, reader, source, list, blocks),
        .table => |table| try parseTable(b, reader, source, table, blocks),
        else => {},
    }
}

fn parseStandaloneBlocks(b: *Builder, source: []const u8) ParseError![]const Block {
    var parser: markdown.Parser = try .init(b.scratch, source, .{ .extensions = .full });
    defer parser.deinit();
    var reader: Reader = .{ .parser = &parser };
    var blocks: std.ArrayList(Block) = .empty;
    defer blocks.deinit(b.scratch);
    try parseBlocks(b, &reader, source, false, &blocks);
    return b.allocator.dupe(Block, blocks.items);
}

const FrameKind = enum { root, emphasis, strong, strike, link, image, code_span, html_inline };

const Frame = struct {
    kind: FrameKind,
    items: std.ArrayList(Inline) = .empty,
    buf: std.ArrayList(u8) = .empty,
    destination: []const u8 = "",
};

fn destroyFrame(scratch: Allocator, frame: *Frame) void {
    frame.items.deinit(scratch);
    frame.buf.deinit(scratch);
}

fn pushFrame(
    b: *Builder,
    frames: *std.ArrayList(Frame),
    kind: FrameKind,
    destination: []const u8,
) !void {
    try frames.append(b.scratch, .{ .kind = kind, .destination = destination });
}

fn parseInlines(b: *Builder, reader: *Reader, source: []const u8) ParseError![]const Inline {
    _ = source;
    b.resetHtmlAlign();
    defer b.resetHtmlAlign();
    var frames: std.ArrayList(Frame) = .empty;
    defer {
        for (frames.items) |*frame| destroyFrame(b.scratch, frame);
        frames.deinit(b.scratch);
    }
    try frames.append(b.scratch, .{ .kind = .root });
    while (try reader.next()) |event| {
        switch (event.data) {
            .enter => |element| switch (element) {
                .emphasis => try pushFrame(b, &frames, .emphasis, ""),
                .strong => try pushFrame(b, &frames, .strong, ""),
                .strikethrough => try pushFrame(b, &frames, .strike, ""),
                .link => |link| try pushFrame(b, &frames, .link, link.destination),
                .image => |image| try pushFrame(b, &frames, .image, image.destination),
                .code_span => try pushFrame(b, &frames, .code_span, ""),
                .html_inline => try pushFrame(b, &frames, .html_inline, ""),
                else => {},
            },
            .exit => |element| {
                if (frames.items.len == 1) {
                    _ = element;
                    return finishInlineRoot(b, &frames);
                }
                try closeInlineFrame(b, &frames);
            },
            .text => |bytes| {
                const top = &frames.items[frames.items.len - 1];
                if (top.kind == .code_span) {
                    try top.buf.appendSlice(b.scratch, bytes);
                } else {
                    try appendTextContent(b, &top.items, bytes);
                }
            },
            .html => |bytes| {
                const top = &frames.items[frames.items.len - 1];
                if (top.kind == .html_inline) try top.buf.appendSlice(b.scratch, bytes);
            },
            .soft_break => {
                const top = &frames.items[frames.items.len - 1];
                try top.items.append(b.scratch, .soft_break);
            },
            .hard_break => {
                const top = &frames.items[frames.items.len - 1];
                try top.items.append(b.scratch, .hard_break);
            },
            .thematic_break => {},
        }
    }
    return finishInlineRoot(b, &frames);
}

fn finishInlineRoot(b: *Builder, frames: *std.ArrayList(Frame)) ![]const Inline {
    return b.allocator.dupe(Inline, frames.items[0].items.items);
}

fn closeInlineFrame(b: *Builder, frames: *std.ArrayList(Frame)) !void {
    var frame = frames.pop().?;
    defer destroyFrame(b.scratch, &frame);
    const parent = &frames.items[frames.items.len - 1];
    switch (frame.kind) {
        .root => unreachable,
        .emphasis => {
            const children = try b.allocator.dupe(Inline, frame.items.items);
            try parent.items.append(b.scratch, .{ .emphasis = children });
        },
        .strong => {
            const children = try b.allocator.dupe(Inline, frame.items.items);
            try parent.items.append(b.scratch, .{ .strong = children });
        },
        .strike => {
            const children = try b.allocator.dupe(Inline, frame.items.items);
            try parent.items.append(b.scratch, .{ .strike = children });
        },
        .link => {
            const children = try b.allocator.dupe(Inline, frame.items.items);
            const link = try b.addLinkFromUrl(frame.destination);
            try parent.items.append(b.scratch, .{ .link = .{
                .children = children,
                .link = link,
            } });
        },
        .image => {
            const alt = try flattenInlineText(b, frame.items.items);
            const image_index = try b.addImage(frame.destination, alt);
            try parent.items.append(b.scratch, .{ .image = .{
                .index = image_index,
                .alt = alt,
                .alignment = b.html_align,
            } });
        },
        .code_span => {
            const text = try b.dupe(frame.buf.items);
            try parent.items.append(b.scratch, .{ .code = text });
        },
        .html_inline => {
            const raw = try b.dupe(frame.buf.items);
            try html_inline.parseInto(b, &parent.items, raw);
        },
    }
}

fn flattenInlineText(b: *Builder, inlines: []const Inline) ![]const u8 {
    return document.inlinePlainText(b.allocator, b.scratch, inlines);
}

const TextMatch = struct { end: usize };

fn parseFootnoteAt(text: []const u8, i: usize) ?TextMatch {
    if (i + 2 >= text.len or text[i] != '[' or text[i + 1] != '^') return null;
    var j = i + 2;
    while (j < text.len and text[j] != ']') : (j += 1) {
        if (text[j] == '[' or ascii.isWhitespace(text[j])) return null;
    }
    if (j >= text.len or j == i + 2) return null;
    return .{ .end = j + 1 };
}

const MathMatch = struct { end: usize, content_start: usize, content_end: usize };

fn parseMathAt(text: []const u8, i: usize) ?MathMatch {
    if (text[i] != '$') return null;
    if (i + 1 < text.len and text[i + 1] == '$') {
        const close = mem.findPos(u8, text, i + 2, "$$") orelse return null;
        if (close <= i + 2) return null;
        return .{ .end = close + 2, .content_start = i + 2, .content_end = close };
    }
    if (i + 1 >= text.len or ascii.isWhitespace(text[i + 1])) return null;
    var j = i + 1;
    while (j < text.len and text[j] != '\n') : (j += 1) {
        if (text[j] == '\\' and j + 1 < text.len) {
            j += 1;
            continue;
        }
        if (text[j] == '$' and !ascii.isWhitespace(text[j - 1]) and j > i + 1) {
            return .{ .end = j + 1, .content_start = i + 1, .content_end = j };
        }
    }
    return null;
}

fn appendTextContent(b: *Builder, out: *std.ArrayList(Inline), text: []const u8) !void {
    var i: usize = 0;
    var start: usize = 0;
    while (i < text.len) {
        if (text[i] == '[') {
            if (parseFootnoteAt(text, i)) |m| {
                try appendTextSlice(b, out, text[start..i]);
                const id = text[i + 2 .. m.end - 1];
                const ref = try b.footnoteRef(id);
                try out.append(b.scratch, .{ .footnote_ref = ref });
                i = m.end;
                start = i;
                continue;
            }
        }
        if (text[i] == '$') {
            if (parseMathAt(text, i)) |m| {
                try appendTextSlice(b, out, text[start..i]);
                const math = try b.dupe(text[m.content_start..m.content_end]);
                try out.append(b.scratch, .{ .math = math });
                i = m.end;
                start = i;
                continue;
            }
        }
        i += 1;
    }
    try appendTextSlice(b, out, text[start..]);
}

fn appendTextSlice(b: *Builder, out: *std.ArrayList(Inline), text: []const u8) !void {
    if (text.len == 0) return;
    const owned = try b.dupe(text);
    try out.append(b.scratch, .{ .text = owned });
}

fn parseCodeBlock(
    b: *Builder,
    reader: *Reader,
    code: markdown.Event.CodeBlock,
    blocks: *std.ArrayList(Block),
) ParseError!void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(b.scratch);
    while (try reader.next()) |event| switch (event.data) {
        .text => |bytes| try buf.appendSlice(b.scratch, bytes),
        .exit => break,
        else => {},
    };
    var content = buf.items;
    if (content.len > 0 and content[content.len - 1] == '\n') {
        content = content[0 .. content.len - 1];
    }
    const text = try b.dupe(content);
    const lang_name: ?[]const u8 = switch (code) {
        .indented => null,
        .fenced => |info| if (firstWord(info)) |word| try b.dupe(word) else null,
    };
    const lang: highlight.Language = .fromInfo(lang_name);
    const tokens_scratch = try highlight.tokenize(b.scratch, text, lang);
    defer if (tokens_scratch.len > 0) b.scratch.free(tokens_scratch);
    const tokens: []const highlight.Token = if (tokens_scratch.len == 0)
        &.{}
    else
        try b.allocator.dupe(highlight.Token, tokens_scratch);
    try blocks.append(b.scratch, .{ .code = .{
        .lang = lang,
        .lang_name = lang_name,
        .text = text,
        .tokens = tokens,
    } });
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

fn parseHtmlBlock(
    b: *Builder,
    reader: *Reader,
    span: markdown.Event.Span,
    blocks: *std.ArrayList(Block),
) ParseError!void {
    _ = span;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(b.scratch);
    while (try reader.next()) |event| switch (event.data) {
        .html => |bytes| try buf.appendSlice(b.scratch, bytes),
        .exit => break,
        else => {},
    };
    var raw = buf.items;
    if (raw.len > 0 and raw[raw.len - 1] == '\n') raw = raw[0 .. raw.len - 1];
    const owned_raw = try b.dupe(raw);
    if (htmlHeading(owned_raw)) |heading| {
        b.resetHtmlAlign();
        defer b.resetHtmlAlign();
        const inlines = try html_inline.parseFragment(b, heading.content);
        const text = try document.inlinePlainText(b.allocator, b.scratch, inlines);
        const id = try b.slug(text);
        try blocks.append(b.scratch, .{ .heading = .{
            .level = heading.level,
            .inlines = inlines,
            .id = id,
            .text = text,
        } });
        return;
    }
    b.resetHtmlAlign();
    defer b.resetHtmlAlign();
    const inlines = try html_inline.parseFragment(b, owned_raw);
    if (inlines.len > 0) try blocks.append(b.scratch, .{ .paragraph = inlines });
}

const HtmlHeading = struct { level: u8, content: []const u8 };

fn htmlHeading(raw: []const u8) ?HtmlHeading {
    const line_end = mem.findScalar(u8, raw, '\n') orelse raw.len;
    if (line_end != raw.len) return null;
    const first = mem.trimStart(u8, raw, " \t");
    if (first.len < 7 or first[0] != '<') return null;
    const name = first[1];
    if (name != 'h' and name != 'H') return null;
    const digit = first[2];
    if (digit < '1' or digit > '6') return null;
    if (first.len > 3 and first[3] != '>' and first[3] != ' ') return null;
    const open_end = mem.findScalar(u8, first, '>') orelse return null;
    var close_buf: [8]u8 = undefined;
    const close = mem.print(&close_buf, "</h{d}>", .{digit - '0'}) catch return null;
    const at = findIgnoreCase(first, open_end + 1, close) orelse return null;
    return .{ .level = digit - '0', .content = first[open_end + 1 .. at] };
}

fn findIgnoreCase(text: []const u8, start: usize, needle: []const u8) ?usize {
    if (needle.len > text.len) return null;
    var i = start;
    while (i + needle.len <= text.len) : (i += 1) {
        if (ascii.eqlIgnoreCase(text[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn parseQuote(
    b: *Builder,
    reader: *Reader,
    source: []const u8,
    span: markdown.Event.Span,
    blocks: *std.ArrayList(Block),
) ParseError!void {
    const alert = alertAt(source, span);
    var quote_blocks: std.ArrayList(Block) = .empty;
    defer quote_blocks.deinit(b.scratch);
    try parseBlocks(b, reader, source, true, &quote_blocks);
    var slice: []const Block = try b.allocator.dupe(Block, quote_blocks.items);
    if (alert) |a| slice = try stripAlert(b, slice, a);
    try blocks.append(b.scratch, .{ .quote = .{ .blocks = slice, .alert = alert } });
}

fn alertAt(source: []const u8, span: markdown.Event.Span) ?Alert {
    var pos: usize = span.start;
    while (pos < span.end and pos < source.len) {
        const end = mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        const line = mem.trim(u8, source[pos..@min(end, span.end)], " \t\r");
        if (line.len > 0) {
            var content = line;
            if (content[0] == '>') {
                content = mem.trimStart(u8, content[1..], " \t");
            }
            return parseAlertMarker(content);
        }
        if (end >= span.end) break;
        pos = end + 1;
    }
    return null;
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

fn alertText(alert: Alert) []const u8 {
    return switch (alert) {
        .note => "NOTE",
        .tip => "TIP",
        .important => "IMPORTANT",
        .warning => "WARNING",
        .caution => "CAUTION",
    };
}

fn stripAlert(b: *Builder, blocks: []const Block, alert: Alert) ![]const Block {
    if (blocks.len == 0 or blocks[0] != .paragraph) return blocks;
    const paragraph = blocks[0].paragraph;
    if (paragraph.len == 0 or paragraph[0] != .text) return blocks;
    const marker = try b.fmt("[!{s}]", .{alertText(alert)});
    if (!ascii.eqlIgnoreCase(mem.trim(u8, paragraph[0].text, " \t"), marker)) return blocks;
    var start: usize = 1;
    if (start < paragraph.len and paragraph[start] == .soft_break) start += 1;
    if (start >= paragraph.len) {
        if (blocks.len == 1) return &.{};
        const rest_blocks = try b.allocator.dupe(Block, blocks[1..]);
        return rest_blocks;
    }
    const rest = try b.allocator.dupe(Inline, paragraph[start..]);
    const out = try b.allocator.dupe(Block, blocks);
    out[0] = .{ .paragraph = rest };
    return out;
}

fn parseList(
    b: *Builder,
    reader: *Reader,
    source: []const u8,
    list: markdown.Event.List,
    blocks: *std.ArrayList(Block),
) ParseError!void {
    var items: std.ArrayList(ListItem) = .empty;
    defer items.deinit(b.scratch);
    while (try reader.next()) |event| switch (event.data) {
        .enter => |element| switch (element) {
            .list_item => |item| {
                var item_blocks: std.ArrayList(Block) = .empty;
                defer item_blocks.deinit(b.scratch);
                try parseBlocks(b, reader, source, true, &item_blocks);
                const task: ?bool = if (item.task) |t| t.state == .done else null;
                try items.append(b.scratch, .{
                    .blocks = try b.allocator.dupe(Block, item_blocks.items),
                    .task = task,
                });
            },
            else => {},
        },
        .exit => if (elementExited(event.data, .list)) break,
        else => {},
    };
    const ordered = list.kind == .ordered;
    try blocks.append(b.scratch, .{ .list = .{
        .ordered = ordered,
        .start = switch (list.kind) {
            .bullet => 0,
            .ordered => |start| start,
        },
        .loose = list.spacing == .loose,
        .items = try b.allocator.dupe(ListItem, items.items),
    } });
}

fn elementExited(data: markdown.Event.Data, want: std.meta.Tag(markdown.Event.Element)) bool {
    return switch (data) {
        .exit => |element| std.meta.activeTag(element) == want,
        else => false,
    };
}

fn parseTable(
    b: *Builder,
    reader: *Reader,
    source: []const u8,
    table: markdown.Event.Table,
    blocks: *std.ArrayList(Block),
) ParseError!void {
    const widths = table.alignments;
    var aligns = try b.allocator.alloc(Align, widths.len);
    for (widths, 0..) |alignment, idx| {
        aligns[idx] = switch (alignment) {
            .none => .none,
            .left => .left,
            .center => .center,
            .right => .right,
        };
    }
    var header: std.ArrayList(document.Cell) = .empty;
    defer header.deinit(b.scratch);
    var rows: std.ArrayList([]const document.Cell) = .empty;
    defer rows.deinit(b.scratch);
    var row_cells: std.ArrayList(document.Cell) = .empty;
    defer row_cells.deinit(b.scratch);
    var in_body = false;
    while (try reader.next()) |event| switch (event.data) {
        .enter => |element| switch (element) {
            .table_head => in_body = false,
            .table_body => in_body = true,
            .table_row => row_cells.clearRetainingCapacity(),
            .table_cell => {
                const inlines = try parseInlines(b, reader, source);
                try row_cells.append(b.scratch, inlines);
            },
            else => {},
        },
        .exit => |element| switch (element) {
            .table_row => {
                const cells = try fitCells(b, row_cells.items, aligns.len);
                if (!in_body and header.items.len == 0) {
                    try header.appendSlice(b.scratch, cells);
                } else {
                    try rows.append(b.scratch, cells);
                }
            },
            .table => break,
            else => {},
        },
        else => {},
    };
    const header_slice = try b.allocator.dupe(document.Cell, header.items);
    const rows_slice = try b.allocator.dupe([]const document.Cell, rows.items);
    try blocks.append(b.scratch, .{ .table = .{
        .alignment = aligns,
        .header = header_slice,
        .rows = rows_slice,
    } });
}

fn fitCells(b: *Builder, cells: []const document.Cell, width: usize) ![]const document.Cell {
    const out = try b.allocator.alloc(document.Cell, width);
    for (out, 0..) |*cell, idx| {
        cell.* = if (idx < cells.len) cells[idx] else &.{};
    }
    return out;
}

const FrontMatter = struct { title: ?[]const u8, end: usize };

fn frontMatter(source: []const u8) ?FrontMatter {
    var lines = mem.splitScalar(u8, source, '\n');
    const first_raw = lines.next() orelse return null;
    const first = mem.trim(u8, first_raw, " \t\r");
    const yaml = mem.eql(u8, first, "---");
    const toml = mem.eql(u8, first, "+++");
    if (!yaml and !toml) return null;
    var title: ?[]const u8 = null;
    var pos: usize = first_raw.len + 1;
    var count: usize = 1;
    while (lines.next()) |raw| : (count += 1) {
        const end = mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        const line = mem.trim(u8, raw, " \t\r");
        const close = (yaml and (mem.eql(u8, line, "---") or mem.eql(u8, line, "..."))) or
            (toml and mem.eql(u8, line, "+++"));
        if (close) {
            const body_end = if (end < source.len) end + 1 else source.len;
            return .{ .title = title, .end = body_end };
        }
        if (count >= 256) return null;
        if (!yaml and mem.startsWith(u8, line, "title")) {
            if (mem.findScalar(u8, line, '=')) |eq| {
                const value = mem.trim(u8, line[eq + 1 ..], " \t\"'");
                if (value.len > 0) title = value;
            }
        } else if (yaml and mem.startsWith(u8, line, "title:")) {
            const value = mem.trim(u8, line[6..], " \t\"'");
            if (value.len > 0) title = value;
        }
        pos = if (end < source.len) end + 1 else source.len;
    }
    return null;
}

fn maskRange(work: []u8, start: usize, end: usize) void {
    for (work[start..@min(end, work.len)]) |*c| {
        if (c.* != '\n' and c.* != '\r') c.* = ' ';
    }
}

fn lineEnd(source: []const u8, start: usize) usize {
    return mem.findScalarPos(u8, source, start, '\n') orelse source.len;
}

fn nextLine(source: []const u8, end: usize) usize {
    return if (end < source.len) end + 1 else source.len;
}

fn leadingSpaces(line: []const u8) usize {
    var n: usize = 0;
    while (n < line.len and line[n] == ' ') : (n += 1) {}
    return n;
}

fn isFootnoteDefLine(line: []const u8) ?struct { id: []const u8, rest: []const u8 } {
    const indent = leadingSpaces(line);
    if (indent > 3 or indent + 2 >= line.len) return null;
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

const Fence = struct { ch: u8, len: usize };

fn fenceStart(line: []const u8) ?Fence {
    const indent = leadingSpaces(line);
    if (indent > 3 or indent >= line.len) return null;
    const ch = line[indent];
    if (ch != '`' and ch != '~') return null;
    var len: usize = 0;
    while (indent + len < line.len and line[indent + len] == ch) : (len += 1) {}
    if (len < 3) return null;
    const info = mem.trim(u8, line[indent + len ..], " \t\r");
    if (ch == '`' and mem.findScalar(u8, info, '`') != null) return null;
    return .{ .ch = ch, .len = len };
}

fn fenceClose(line: []const u8, fence: Fence) bool {
    const indent = leadingSpaces(line);
    if (indent > 3 or indent >= line.len or line[indent] != fence.ch) return false;
    var run: usize = 0;
    while (indent + run < line.len and line[indent + run] == fence.ch) : (run += 1) {}
    if (run < fence.len) return false;
    for (line[indent + run ..]) |c| {
        if (c != ' ' and c != '\t' and c != '\r') return false;
    }
    return true;
}

fn scanFootnotes(
    scratch: Allocator,
    b: *Builder,
    defs: *std.ArrayList(FootnoteDef),
    source: []const u8,
    work: []u8,
) ParseError!void {
    var pos: usize = 0;
    var fence: ?Fence = null;
    while (pos < source.len) {
        const end = lineEnd(source, pos);
        const line = source[pos..end];
        if (fence) |f| {
            if (fenceClose(line, f)) fence = null;
            pos = nextLine(source, end);
            continue;
        }
        if (fenceStart(line)) |f| {
            fence = f;
            pos = nextLine(source, end);
            continue;
        }
        if (isFootnoteDefLine(line)) |def| {
            var content: std.ArrayList(u8) = .empty;
            defer content.deinit(scratch);
            try content.appendSlice(scratch, mem.trimStart(u8, def.rest, " \t"));
            var next = nextLine(source, end);
            while (next < source.len) {
                const cend = lineEnd(source, next);
                const cline = source[next..cend];
                if (mem.trim(u8, cline, " \t\r").len == 0) {
                    var probe = nextLine(source, cend);
                    while (probe < source.len) {
                        const probe_line = source[probe..lineEnd(source, probe)];
                        if (mem.trim(u8, probe_line, " \t\r").len != 0) break;
                        probe = nextLine(source, lineEnd(source, probe));
                    }
                    if (probe < source.len) {
                        const probe_line = source[probe..lineEnd(source, probe)];
                        if (leadingSpaces(probe_line) >= 2) {
                            try content.append(scratch, '\n');
                            next = nextLine(source, cend);
                            continue;
                        }
                    }
                    break;
                }
                const indent = leadingSpaces(cline);
                if (indent < 2) break;
                const strip = @min(indent, 4);
                try content.append(scratch, '\n');
                try content.appendSlice(scratch, cline[strip..]);
                next = nextLine(source, cend);
            }
            try defs.append(scratch, .{
                .id = try b.dupe(def.id),
                .content = try b.dupe(content.items),
                .start = @intCast(pos),
            });
            maskRange(work, pos, next);
            pos = next;
            continue;
        }
        pos = nextLine(source, end);
    }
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

test "links, images, and heading slugs resolve through markdown events" {
    const src =
        \\# Intro
        \\
        \\## Intro
        \\
        \\## Intro!
        \\
        \\[ext](https://example.com/x) [rel](../api.md#parse)
        \\[anchor](#intro) [ref][r] <a@b.co>
        \\
        \\![pic](images/a.png)
        \\![remote](HTTPS://Example.com/x.svg#frag)
        \\[![wrapper](b.png)](next.md)
        \\
        \\[r]: https://example.com "Title"
    ;
    var doc = try parse(testing.allocator, src, "/docs/guide.md", "/docs");
    defer doc.deinit();
    try testing.expectEqualStrings("intro", doc.blocks[0].heading.id);
    try testing.expectEqualStrings("intro-1", doc.blocks[1].heading.id);
    try testing.expectEqualStrings("intro-2", doc.blocks[2].heading.id);
    try testing.expectEqualStrings("https://example.com/x", doc.links[0].target.external);
    try testing.expectEqualStrings("/api.md", doc.links[1].target.doc.path);
    try testing.expectEqualStrings("parse", doc.links[1].target.doc.anchor.?);
    try testing.expectEqualStrings("intro", doc.links[2].target.anchor);
    try testing.expectEqualStrings("https://example.com", doc.links[3].target.external);
    try testing.expectEqualStrings("mailto:a@b.co", doc.links[4].target.external);
    try testing.expectEqualStrings("/docs/next.md", doc.links[5].target.doc.path);
    try testing.expectEqualStrings("/docs/images/a.png", doc.images[0].source.path);
    try testing.expectEqualStrings("pic", doc.images[0].alt);
    try testing.expectEqualStrings("HTTPS://Example.com/x.svg", doc.images[1].source.remote);
    try testing.expectEqualStrings("/docs/b.png", doc.images[2].source.path);
    try testing.expectEqualStrings("wrapper", doc.images[2].alt);
}

test "footnote numbering follows reference order and definitions fill bodies" {
    const src =
        \\One[^b] and two[^a].
        \\
        \\[^a]: Alpha body.
        \\
        \\[^b]: Beta body.
    ;
    var doc = try parse(testing.allocator, src, "/tmp/f.md", "/tmp");
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 2), doc.footnotes.len);
    try testing.expectEqualStrings("b", doc.footnotes[0].id);
    try testing.expectEqualStrings("Beta body.", doc.footnotes[0].blocks[0].paragraph[0].text);
    try testing.expectEqualStrings("a", doc.footnotes[1].id);
    try testing.expectEqualStrings("Alpha body.", doc.footnotes[1].blocks[0].paragraph[0].text);
    const inlines = doc.blocks[0].paragraph;
    try testing.expectEqual(@as(u32, 1), inlines[1].footnote_ref.number);
    try testing.expectEqual(@as(u32, 2), inlines[3].footnote_ref.number);
}

test "inline html images and alignment use the markdown raw html events" {
    const src =
        \\Start <p align="center"> <img src="a.png" alt="A" width="12"> <br> end.</p>
    ;
    var doc = try parse(testing.allocator, src, "/tmp/h.md", "/tmp");
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 1), doc.images.len);
    try testing.expectEqualStrings("/tmp/a.png", doc.images[0].source.path);
    try testing.expectEqualStrings("A", doc.images[0].alt);
    try testing.expectEqual(@as(?u32, 12), doc.images[0].width_hint);
    var found_image = false;
    var found_break = false;
    for (doc.blocks[0].paragraph) |node| switch (node) {
        .image => |img| {
            try testing.expectEqual(Align.center, img.alignment);
            found_image = true;
        },
        .hard_break => found_break = true,
        else => {},
    };
    try testing.expect(found_image);
    try testing.expect(found_break);
}
