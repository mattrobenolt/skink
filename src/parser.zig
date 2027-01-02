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
const mermaid = @import("mermaid");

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
const Imaging = @import("imaging.zig");

pub const ParseError = markdown.Parser.InitError;

const Reader = struct {
    parser: *markdown.Parser,

    inline fn next(self: *Reader) Allocator.Error!?markdown.Event {
        return self.parser.next();
    }
};

const Prep = struct {
    work: []u8,
    front_title: ?[]const u8,

    fn deinit(self: *Prep) void {
        self.* = undefined;
    }
};

// ast-grep-ignore: public-struct-field-default -- parser options
pub const Options = struct {
    images: bool = true,
    dark: bool = true,
    background: ?[3]u8 = null,
};

pub fn parse(
    gpa: Allocator,
    source: []const u8,
    path: []const u8,
    dir: []const u8,
) ParseError!Document {
    return parseWith(gpa, source, path, dir, .{});
}

pub fn parseWith(
    gpa: Allocator,
    source: []const u8,
    path: []const u8,
    dir: []const u8,
    opts: Options,
) ParseError!Document {
    var doc: Document = .{ .arena = .init(gpa) };
    errdefer doc.arena.deinit();
    const arena = doc.arena.allocator();

    doc.path = try arena.dupe(u8, path);
    doc.dir = try arena.dupe(u8, dir);

    var b: Builder = .{
        .allocator = arena,
        .scratch = gpa,
        .dir = doc.dir,
        .render_images = opts.images,
        .mermaid_dark = opts.dark,
        .mermaid_background = opts.background,
    };
    defer b.deinit();

    var prep = try prepare(&b, source);
    defer prep.deinit();

    var parser: markdown.Parser = try .init(gpa, prep.work, .{ .extensions = .full });
    defer parser.deinit();
    var reader: Reader = .{ .parser = &parser };

    var inl: InlineScratch = .{};
    defer inl.deinit(gpa);
    var blocks: std.ArrayList(Block) = .empty;
    defer blocks.deinit(gpa);
    try parseTopLevel(&b, prep.work, &reader, &inl, &blocks);

    doc.blocks = try arena.dupe(Block, blocks.items);
    doc.title = prep.front_title orelse firstHeadingText(doc.blocks);
    doc.links = try arena.dupe(document.Link, b.links.items);
    doc.images = try arena.dupe(document.ImageRef, b.images.items);
    doc.footnotes = try arena.dupe(document.Footnote, b.footnotes.items);
    doc.problems = try arena.dupe(document.Problem, b.problems.items);
    return doc;
}

fn prepare(b: *Builder, source: []const u8) ParseError!Prep {
    const work = try b.allocator.dupe(u8, source);
    var prep: Prep = .{
        .work = work,
        .front_title = null,
    };
    if (frontMatter(source)) |fm| {
        prep.front_title = if (fm.title) |title| try b.dupe(title) else null;
        maskRange(work, 0, fm.end);
    }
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
    source: []const u8,
    reader: *Reader,
    inl: *InlineScratch,
    blocks: *std.ArrayList(Block),
) ParseError!void {
    while (try reader.next()) |event| {
        switch (event.data) {
            .enter => |element| try handleBlock(
                b,
                reader,
                source,
                event.span,
                element,
                inl,
                blocks,
            ),
            .thematic_break => try blocks.append(b.scratch, .rule),
            else => {},
        }
    }
}

fn parseBlocks(
    b: *Builder,
    reader: *Reader,
    source: []const u8,
    inl: *InlineScratch,
    stop_at_exit: bool,
    blocks: *std.ArrayList(Block),
) ParseError!void {
    while (try reader.next()) |event| {
        switch (event.data) {
            .enter => |element| try handleBlock(
                b,
                reader,
                source,
                event.span,
                element,
                inl,
                blocks,
            ),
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
    inl: *InlineScratch,
    blocks: *std.ArrayList(Block),
) ParseError!void {
    switch (element) {
        .heading => |heading| {
            const inlines = try parseInlines(b, reader, source, inl);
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
            const inlines = try parseInlines(b, reader, source, inl);
            if (inlines.len > 0) try blocks.append(b.scratch, .{ .paragraph = inlines });
        },
        .footnote_definition => |note| {
            var def_blocks: std.ArrayList(Block) = .empty;
            defer def_blocks.deinit(b.scratch);
            try parseBlocks(b, reader, source, inl, true, &def_blocks);
            const definition = try b.allocator.dupe(Block, def_blocks.items);
            try b.footnoteDefine(note.label, definition);
        },
        .code_block => |code| try parseCodeBlock(b, reader, code, source, span, inl, blocks),
        .html_block => try parseHtmlBlock(b, reader, span, inl, blocks),
        .block_quote => try parseQuote(b, reader, source, span, inl, blocks),
        .list => |list| try parseList(b, reader, source, list, inl, blocks),
        .table => |table| try parseTable(b, reader, source, table, inl, blocks),
        else => {},
    }
}

const FrameKind = enum {
    emphasis,
    strong,
    strike,
    link,
    image,
    footnote_ref,
};

const ContentKind = enum { none, code_span, html_inline, math };

const Frame = struct {
    kind: FrameKind,
    base: u32 = 0,
    destination: []const u8 = "",
};

const InlineScratch = struct {
    items: std.ArrayList(Inline) = .empty,
    frames: std.ArrayList(Frame) = .empty,
    bytes: std.ArrayList(u8) = .empty,
    content: ContentKind = .none,

    fn deinit(self: *InlineScratch, gpa: Allocator) void {
        self.items.deinit(gpa);
        self.frames.deinit(gpa);
        self.bytes.deinit(gpa);
        self.* = undefined;
    }
};

fn pushFrame(
    b: *Builder,
    inl: *InlineScratch,
    kind: FrameKind,
    destination: []const u8,
) !void {
    const base: u32 = @intCast(inl.items.items.len);
    try inl.frames.append(b.scratch, .{
        .kind = kind,
        .base = base,
        .destination = destination,
    });
}

fn parseInlines(
    b: *Builder,
    reader: *Reader,
    source: []const u8,
    inl: *InlineScratch,
) ParseError![]const Inline {
    b.resetHtmlAlign();
    defer b.resetHtmlAlign();
    inl.items.clearRetainingCapacity();
    inl.frames.clearRetainingCapacity();
    inl.bytes.clearRetainingCapacity();
    inl.content = .none;
    while (try reader.next()) |event| {
        switch (event.data) {
            .enter => |element| switch (element) {
                .emphasis => try pushFrame(b, inl, .emphasis, ""),
                .strong => try pushFrame(b, inl, .strong, ""),
                .strikethrough => try pushFrame(b, inl, .strike, ""),
                .link => |link| try pushFrame(b, inl, .link, link.destination),
                .image => |image| try pushFrame(b, inl, .image, image.destination),
                .code_span => {
                    inl.bytes.clearRetainingCapacity();
                    inl.content = .code_span;
                },
                .html_inline => {
                    inl.bytes.clearRetainingCapacity();
                    inl.content = .html_inline;
                },
                .inline_math, .display_math => {
                    inl.bytes.clearRetainingCapacity();
                    inl.content = .math;
                },
                .footnote_reference => |note| try pushFrame(b, inl, .footnote_ref, note.label),
                else => {},
            },
            .exit => |element| {
                if (inl.content != .none) {
                    try closeContent(b, inl);
                    continue;
                }
                if (inl.frames.items.len == 0) {
                    _ = element;
                    return b.allocator.dupe(Inline, inl.items.items);
                }
                try closeInlineFrame(b, inl);
            },
            .text => |bytes| {
                if (inl.content == .code_span or inl.content == .math) {
                    try inl.bytes.appendSlice(b.scratch, bytes);
                } else {
                    try appendTextSlice(b, &inl.items, bytes, source);
                }
            },
            .html => |bytes| {
                if (inl.content == .html_inline) try inl.bytes.appendSlice(b.scratch, bytes);
            },
            .math => |bytes| {
                if (inl.content == .math) try inl.bytes.appendSlice(b.scratch, bytes);
            },
            .soft_break => try inl.items.append(b.scratch, .soft_break),
            .hard_break => try inl.items.append(b.scratch, .hard_break),
            .thematic_break => {},
        }
    }
    return b.allocator.dupe(Inline, inl.items.items);
}

fn closeInlineFrame(b: *Builder, inl: *InlineScratch) !void {
    const frame = inl.frames.pop().?;
    const base: usize = frame.base;
    switch (frame.kind) {
        .emphasis, .strong, .strike => {
            const children = try b.allocator.dupe(Inline, inl.items.items[base..]);
            inl.items.shrinkRetainingCapacity(base);
            const node: Inline = switch (frame.kind) {
                .emphasis => .{ .emphasis = children },
                .strong => .{ .strong = children },
                .strike => .{ .strike = children },
                else => unreachable,
            };
            try inl.items.append(b.scratch, node);
        },
        .link => {
            const children = try b.allocator.dupe(Inline, inl.items.items[base..]);
            const link = try b.addLinkFromUrl(frame.destination);
            inl.items.shrinkRetainingCapacity(base);
            try inl.items.append(b.scratch, .{ .link = .{
                .children = children,
                .link = link,
            } });
        },
        .image => {
            const alt = try flattenInlineText(b, inl.items.items[base..]);
            const image_index = try b.addImage(frame.destination, alt);
            inl.items.shrinkRetainingCapacity(base);
            try inl.items.append(b.scratch, .{ .image = .{
                .index = image_index,
                .alt = alt,
                .alignment = b.html_align,
            } });
        },
        .footnote_ref => {
            const ref = try b.footnoteRef(frame.destination);
            try inl.items.append(b.scratch, .{ .footnote_ref = ref });
        },
    }
}

fn closeContent(b: *Builder, inl: *InlineScratch) !void {
    const kind = inl.content;
    inl.content = .none;
    switch (kind) {
        .none => unreachable,
        .code_span => {
            const text = try b.dupe(inl.bytes.items);
            try inl.items.append(b.scratch, .{ .code = text });
        },
        .html_inline => {
            const raw = try b.dupe(inl.bytes.items);
            try html_inline.parseInto(b, &inl.items, raw);
        },
        .math => {
            const text = try b.dupe(inl.bytes.items);
            try inl.items.append(b.scratch, .{ .math = text });
        },
    }
}

fn flattenInlineText(b: *Builder, inlines: []const Inline) ![]const u8 {
    return document.inlinePlainText(b.allocator, b.scratch, inlines);
}

inline fn appendTextSlice(
    b: *Builder,
    out: *std.ArrayList(Inline),
    text: []const u8,
    source: []const u8,
) !void {
    if (text.len == 0) return;
    if (out.items.len > 0) {
        const last = &out.items[out.items.len - 1];
        if (last.* == .text) {
            const previous = last.text;
            const previous_end = @intFromPtr(previous.ptr) + previous.len;
            if (previous_end == @intFromPtr(text.ptr)) {
                last.text = previous.ptr[0 .. previous.len + text.len];
                return;
            }
        }
    }
    const source_start = @intFromPtr(source.ptr);
    const at = @intFromPtr(text.ptr);
    if (at >= source_start and at - source_start <= source.len and
        text.len <= source.len - (at - source_start))
    {
        try out.append(b.scratch, .{ .text = text });
        return;
    }
    const owned = try b.dupe(text);
    try out.append(b.scratch, .{ .text = owned });
}

fn mermaidColor(rgb: [3]u8) mermaid.scene.Color {
    return .{ .r = rgb[0], .g = rgb[1], .b = rgb[2], .a = 1.0 };
}

fn mermaidOptions(dark: bool, background: ?[3]u8) mermaid.Options {
    const bg = background orelse return .{};
    if (!dark) {
        return .{ .theme = .{
            .background = mermaidColor(bg),
            .show_background = false,
        } };
    }
    return .{ .theme = .{
        .background = mermaidColor(bg),
        .show_background = false,
        .primary_color = mermaidColor(.{ 0x2b, 0x35, 0x50 }),
        .primary_border = mermaidColor(.{ 0x8a, 0xa2, 0xf7 }),
        .primary_text = mermaidColor(.{ 0xe6, 0xed, 0xf3 }),
        .secondary_color = mermaidColor(.{ 0x3b, 0x33, 0x20 }),
        .secondary_border = mermaidColor(.{ 0xd6, 0xb9, 0x6a }),
        .tertiary = mermaidColor(.{ 0x1f, 0x3a, 0x2f }),
        .line_color = mermaidColor(.{ 0xc9, 0xd1, 0xd9 }),
        .text_color = mermaidColor(.{ 0xe6, 0xed, 0xf3 }),
        .label_background = .{ .r = 0x2c, .g = 0x31, .b = 0x3c, .a = 0.8 },
        .note_bkg = mermaidColor(.{ 0x4a, 0x41, 0x20 }),
        .note_border = mermaidColor(.{ 0xd6, 0xb9, 0x6a }),
        .actor_bkg = mermaidColor(.{ 0x2b, 0x35, 0x50 }),
        .actor_border = mermaidColor(.{ 0x8a, 0xa2, 0xf7 }),
        .actor_text = mermaidColor(.{ 0xe6, 0xed, 0xf3 }),
        .actor_line = mermaidColor(.{ 0x8a, 0xa2, 0xf7 }),
        .activation_bkg = mermaidColor(.{ 0x3a, 0x3f, 0x4b }),
        .activation_border = mermaidColor(.{ 0x9a, 0xa4, 0xb2 }),
        .sequence_number_color = mermaidColor(.{ 0x1d, 0x1f, 0x21 }),
        .alt_background = mermaidColor(.{ 0x26, 0x2b, 0x36 }),
        .state_start = mermaidColor(.{ 0xe6, 0xed, 0xf3 }),
        .state_end = mermaidColor(.{ 0x8a, 0xa2, 0xf7 }),
        .@"error" = mermaidColor(.{ 0xf7, 0x76, 0x8e }),
    } };
}

fn parseCodeBlock(
    b: *Builder,
    reader: *Reader,
    code: markdown.Event.CodeBlock,
    source: []const u8,
    span: markdown.Event.Span,
    inl: *InlineScratch,
    blocks: *std.ArrayList(Block),
) ParseError!void {
    inl.bytes.clearRetainingCapacity();
    while (try reader.next()) |event| switch (event.data) {
        .text => |bytes| try inl.bytes.appendSlice(b.scratch, bytes),
        .exit => break,
        else => {},
    };
    var content = inl.bytes.items;
    if (content.len > 0 and content[content.len - 1] == '\n') {
        content = content[0 .. content.len - 1];
    }
    const text = try b.dupe(content);
    const lang_name: ?[]const u8 = switch (code) {
        .indented => null,
        .fenced => |info| if (firstWord(info)) |word| try b.dupe(word) else null,
    };
    const lang: highlight.Language = .fromInfo(lang_name);
    var diagram: ?u32 = null;
    var diagram_error: ?[]const u8 = null;
    if (b.render_images) {
        if (lang_name) |name| {
            if (ascii.eqlIgnoreCase(name, "mermaid")) {
                const outcome = try mermaidOutcome(b, text);
                diagram = outcome.diagram;
                if (outcome.failure) |failure| {
                    diagram_error = try b.dupe(failure);
                    try b.problems.append(b.scratch, .{
                        .line = lineNumber(source, span.start),
                        .message = diagram_error.?,
                    });
                }
            }
        }
    }
    const tokens = try tokenizeCode(b, text, lang);
    try blocks.append(b.scratch, .{ .code = .{
        .lang = lang,
        .lang_name = lang_name,
        .text = text,
        .tokens = tokens,
        .diagram = diagram,
        .diagram_error = diagram_error,
    } });
}

fn tokenizeCode(
    b: *Builder,
    text: []const u8,
    lang: highlight.Language,
) ParseError![]const highlight.Token {
    const tokens_scratch = try highlight.tokenize(b.scratch, text, lang);
    defer if (tokens_scratch.len > 0) b.scratch.free(tokens_scratch);
    if (tokens_scratch.len == 0) return &.{};
    const tokens = try b.allocator.dupe(highlight.Token, tokens_scratch);
    return tokens;
}

const MermaidOutcome = struct {
    diagram: ?u32 = null,
    failure: ?[]const u8 = null,
};

fn mermaidOutcome(b: *Builder, text: []const u8) ParseError!MermaidOutcome {
    const svg_bytes = mermaid.render(
        b.scratch,
        text,
        mermaidOptions(b.mermaid_dark, b.mermaid_background),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = @errorName(err) },
    };
    defer if (svg_bytes.len > 0) b.scratch.free(svg_bytes);
    const dims = Imaging.inspectSvg(b.scratch, svg_bytes) orelse
        return .{ .failure = "invalid SVG" };
    return .{ .diagram = try b.addImageData(svg_bytes, "Mermaid diagram", dims) };
}

fn lineNumber(source: []const u8, offset: usize) u32 {
    var line: u32 = 1;
    for (source[0..@min(offset, source.len)]) |c| {
        if (c == '\n') line += 1;
    }
    return line;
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
    inl: *InlineScratch,
    blocks: *std.ArrayList(Block),
) ParseError!void {
    _ = span;
    inl.bytes.clearRetainingCapacity();
    while (try reader.next()) |event| switch (event.data) {
        .html => |bytes| try inl.bytes.appendSlice(b.scratch, bytes),
        .exit => break,
        else => {},
    };
    var raw = inl.bytes.items;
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
    inl: *InlineScratch,
    blocks: *std.ArrayList(Block),
) ParseError!void {
    const alert = alertAt(source, span);
    var quote_blocks: std.ArrayList(Block) = .empty;
    defer quote_blocks.deinit(b.scratch);
    try parseBlocks(b, reader, source, inl, true, &quote_blocks);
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
    inl: *InlineScratch,
    blocks: *std.ArrayList(Block),
) ParseError!void {
    var items: std.ArrayList(ListItem) = .empty;
    defer items.deinit(b.scratch);
    var item_blocks: std.ArrayList(Block) = .empty;
    defer item_blocks.deinit(b.scratch);
    while (try reader.next()) |event| switch (event.data) {
        .enter => |element| switch (element) {
            .list_item => |item| {
                item_blocks.clearRetainingCapacity();
                try parseBlocks(b, reader, source, inl, true, &item_blocks);
                const task: ?bool = if (item.task) |t| t.state == .done else null;
                try items.append(b.scratch, .{
                    .blocks = try b.allocator.dupe(Block, item_blocks.items),
                    .task = task,
                });
            },
            else => {},
        },
        .exit => |element| switch (element) {
            .list => break,
            else => {},
        },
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

fn parseTable(
    b: *Builder,
    reader: *Reader,
    source: []const u8,
    table: markdown.Event.Table,
    inl: *InlineScratch,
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
                const inlines = try parseInlines(b, reader, source, inl);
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

test "mermaid fences render to diagrams and invalid fences keep source" {
    const src =
        \\```mermaid
        \\flowchart LR
        \\  A[Start] --> B[End]
        \\```
        \\
        \\```mermaid
        \\this is not a diagram
        \\```
    ;
    var doc = try parse(testing.allocator, src, "/tmp/mermaid.md", "/tmp");
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 2), doc.blocks.len);
    const diagram = doc.blocks[0].code;
    try testing.expect(diagram.diagram != null);
    try testing.expect(diagram.diagram_error == null);
    try testing.expectEqual(@as(usize, 1), doc.images.len);
    try testing.expectEqualStrings("Mermaid diagram", doc.images[0].alt);
    try testing.expectStringStartsWith(doc.images[0].source.data, "<svg ");
    const fallback = doc.blocks[1].code;
    try testing.expect(fallback.diagram == null);
    try testing.expectEqualStrings("mermaid", fallback.lang_name.?);
    try testing.expectEqualStrings("this is not a diagram", fallback.text);
    try testing.expectEqualStrings("UnknownDiagram", fallback.diagram_error.?);
    try testing.expectEqual(@as(usize, 1), doc.problems.len);
    try testing.expectEqual(@as(u32, 6), doc.problems[0].line);
    try testing.expectEqualStrings("UnknownDiagram", doc.problems[0].message);
}

test "mermaid syntax errors record their fence line" {
    const src =
        \\Intro line
        \\
        \\```mermaid
        \\flowchart LR
        \\  A[ok] --> B[bad "quote"]
        \\```
    ;
    var doc = try parse(testing.allocator, src, "/tmp/mermaid.md", "/tmp");
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 1), doc.problems.len);
    try testing.expectEqual(@as(u32, 3), doc.problems[0].line);
    try testing.expectEqualStrings("SyntaxError", doc.problems[0].message);
    try testing.expectEqualStrings("SyntaxError", doc.blocks[1].code.diagram_error.?);
}

test "mermaid work is skipped when images are disabled" {
    const src =
        \\```mermaid
        \\flowchart LR
        \\  A --> B
        \\```
    ;
    var doc = try parseWith(testing.allocator, src, "/tmp/mermaid.md", "/tmp", .{
        .images = false,
    });
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 0), doc.images.len);
    try testing.expect(doc.blocks[0].code.diagram == null);
    try testing.expectEqual(@as(usize, 0), doc.problems.len);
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

test "math events keep emphasis and display lines opaque" {
    const src =
        \\Math $a*b*c$ and $a_b_c$ and $$x*y$$ end.
        \\
        \\Start $$a
        \\b$$ end.
    ;
    var doc = try parse(testing.allocator, src, "/tmp/math.md", "/tmp");
    defer doc.deinit();
    const inlines = doc.blocks[0].paragraph;
    try testing.expectEqual(@as(usize, 7), inlines.len);
    try testing.expectEqualStrings("Math ", inlines[0].text);
    try testing.expectEqualStrings("a*b*c", inlines[1].math);
    try testing.expectEqualStrings(" and ", inlines[2].text);
    try testing.expectEqualStrings("a_b_c", inlines[3].math);
    try testing.expectEqualStrings(" and ", inlines[4].text);
    try testing.expectEqualStrings("x*y", inlines[5].math);
    try testing.expectEqualStrings(" end.", inlines[6].text);
    for (inlines) |node| {
        try testing.expect(node != .emphasis and node != .strong and node != .strike);
    }
    const second = doc.blocks[1].paragraph;
    try testing.expectEqual(@as(usize, 3), second.len);
    try testing.expectEqualStrings("Start ", second[0].text);
    try testing.expectEqualStrings("a\nb", second[1].math);
    try testing.expectEqualStrings(" end.", second[2].text);
}

test "footnote events normalize labels and take precedence over link definitions" {
    const src =
        \\See[^Note] and [^other] and [^missing].
        \\
        \\[^note]: First def *body*.
        \\[^Note]: Duplicate ignored.
        \\[^other]: https://example.com
    ;
    var doc = try parse(testing.allocator, src, "/tmp/fn.md", "/tmp");
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 2), doc.footnotes.len);
    try testing.expectEqualStrings("note", doc.footnotes[0].id);
    try testing.expectEqualStrings("other", doc.footnotes[1].id);
    const first_body = try document.inlinePlainText(
        testing.allocator,
        testing.allocator,
        doc.footnotes[0].blocks[0].paragraph,
    );
    defer testing.allocator.free(first_body);
    try testing.expectEqualStrings("First def body.", first_body);
    const other_body = try document.inlinePlainText(
        testing.allocator,
        testing.allocator,
        doc.footnotes[1].blocks[0].paragraph,
    );
    defer testing.allocator.free(other_body);
    try testing.expectEqualStrings("https://example.com", other_body);
    const inlines = doc.blocks[0].paragraph;
    try testing.expectEqual(@as(usize, 1), inlines[1].footnote_ref.number);
    try testing.expectEqual(@as(usize, 2), inlines[3].footnote_ref.number);
    try testing.expectEqual(@as(usize, 5), inlines.len);
    try testing.expectEqualStrings(" and [^missing].", inlines[4].text);
}
