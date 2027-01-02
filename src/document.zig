//! Parsed markdown document: arena-owned block and inline trees, resolved
//! links, image references, and footnotes.

const std = @import("std");
const ascii = std.ascii;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const stdx = @import("stdx");

const highlight = @import("highlight.zig");

pub const Align = enum { none, left, center, right };
pub const Alert = enum { note, tip, important, warning, caution };

pub const Dims = struct {
    width: u32,
    height: u32,
};

/// A document problem that did not stop the parse, such as a Mermaid fence
/// that failed to render and fell back to source.
pub const Problem = struct {
    line: u32,
    message: []const u8,
};

// ast-grep-ignore: public-struct-field-default -- parsed markdown node
pub const CodeBlock = struct {
    lang: highlight.Language = .plain,
    lang_name: ?[]const u8 = null,
    text: []const u8 = "",
    tokens: []const highlight.Token = &.{},
    diagram: ?u32 = null,
    diagram_error: ?Problem = null,
};

// ast-grep-ignore: public-struct-field-default -- parsed markdown node
pub const ListItem = struct {
    blocks: []const Block = &.{},
    task: ?bool = null,
};

// ast-grep-ignore: public-struct-field-default -- parsed markdown node
pub const List = struct {
    ordered: bool = false,
    start: u32 = 1,
    loose: bool = false,
    items: []const ListItem = &.{},
};

pub const Cell = []const Inline;

// ast-grep-ignore: public-struct-field-default -- parsed markdown node
pub const Table = struct {
    alignment: []const Align = &.{},
    header: []const Cell = &.{},
    rows: []const []const Cell = &.{},
};

// ast-grep-ignore: public-struct-field-default -- parsed markdown node
pub const Quote = struct {
    blocks: []const Block = &.{},
    alert: ?Alert = null,
};

// ast-grep-ignore: public-struct-field-default -- parsed markdown node
pub const Heading = struct {
    level: u8 = 1,
    inlines: []const Inline = &.{},
    id: []const u8 = "",
    text: []const u8 = "",
};

pub const Block = union(enum) {
    heading: Heading,
    paragraph: []const Inline,
    code: CodeBlock,
    quote: Quote,
    list: List,
    table: Table,
    rule,
};

pub const LinkInline = struct {
    children: []const Inline,
    link: u32,
};

// ast-grep-ignore: public-struct-field-default -- parsed inline image placement
pub const ImageInline = struct {
    index: u32,
    alt: []const u8,
    alignment: Align = .none,
};

pub const FootnoteRef = struct {
    number: u32,
    link: u32,
};

pub const Inline = union(enum) {
    text: []const u8,
    code: []const u8,
    math: []const u8,
    soft_break,
    hard_break,
    emphasis: []const Inline,
    strong: []const Inline,
    strike: []const Inline,
    link: LinkInline,
    image: ImageInline,
    footnote_ref: FootnoteRef,
};

pub const LinkTarget = union(enum) {
    external: []const u8,
    doc: struct {
        path: []const u8,
        anchor: ?[]const u8 = null,
    },
    anchor: []const u8,
};

pub const Link = struct {
    url: []const u8,
    target: LinkTarget,
};

pub const ImageSource = union(enum) {
    path: []const u8,
    data: []const u8,
    remote: []const u8,
};

// ast-grep-ignore: public-struct-field-default -- parsed image metadata
pub const ImageRef = struct {
    source: ImageSource,
    alt: []const u8,
    dims: ?Dims = null,
    dims_dark: ?bool = null,
    dark_source: ?ImageSource = null,
    light_source: ?ImageSource = null,
    width_hint: ?u32 = null,
    height_hint: ?u32 = null,

    pub fn sourceFor(self: *const ImageRef, dark: bool) ImageSource {
        if (dark) {
            if (self.dark_source) |source| return source;
        } else if (self.light_source) |source| {
            return source;
        }
        return self.source;
    }
};

// ast-grep-ignore: public-struct-field-default -- parsed markdown node
pub const Footnote = struct {
    id: []const u8,
    blocks: []const Block = &.{},
    referenced: bool = false,
};

pub const RefDef = struct {
    dest: []const u8,
    title: ?[]const u8 = null,
};

// ast-grep-ignore: public-struct-field-default -- parsed markdown node
pub const Document = struct {
    arena: std.heap.ArenaAllocator,
    path: []const u8 = "",
    dir: []const u8 = ".",
    title: ?[]const u8 = null,
    blocks: []const Block = &.{},
    links: []const Link = &.{},
    images: []ImageRef = &.{},
    footnotes: []const Footnote = &.{},

    pub fn deinit(self: *Document) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

// ast-grep-ignore: public-struct-field-default -- parsed markdown node
pub const Builder = struct {
    allocator: Allocator,
    scratch: Allocator,
    dir: []const u8,
    refs: std.StringHashMapUnmanaged(RefDef) = .empty,
    links: std.ArrayList(Link) = .empty,
    images: std.ArrayList(ImageRef) = .empty,
    footnotes: std.ArrayList(Footnote) = .empty,
    footnote_ids: std.StringHashMapUnmanaged(u32) = .empty,
    slug_counts: std.StringHashMapUnmanaged(u32) = .empty,
    html_align: Align = .none,
    html_align_stack: [16]Align = undefined,
    html_align_depth: u8 = 0,
    render_images: bool = true,
    mermaid_dark: bool = true,
    mermaid_background: ?[3]u8 = null,

    pub fn resetHtmlAlign(self: *Builder) void {
        self.html_align = .none;
        self.html_align_depth = 0;
    }

    pub fn pushHtmlAlign(self: *Builder, alignment: Align) void {
        if (self.html_align_depth < self.html_align_stack.len) {
            self.html_align_stack[self.html_align_depth] = self.html_align;
            self.html_align_depth += 1;
        }
        self.html_align = alignment;
    }

    pub fn popHtmlAlign(self: *Builder) void {
        if (self.html_align_depth == 0) {
            self.html_align = .none;
            return;
        }
        self.html_align_depth -= 1;
        self.html_align = self.html_align_stack[self.html_align_depth];
    }

    pub fn dupe(self: *Builder, text: []const u8) Allocator.Error![]const u8 {
        return self.allocator.dupe(u8, text);
    }

    pub fn fmt(
        self: *Builder,
        comptime format: []const u8,
        args: anytype,
    ) Allocator.Error![]const u8 {
        const text = try self.scratch.print(format, args);
        defer self.scratch.free(text);
        return self.allocator.dupe(u8, text);
    }

    pub fn addLink(self: *Builder, url: []const u8, target: LinkTarget) Allocator.Error!u32 {
        const index: u32 = @intCast(self.links.items.len);
        try self.links.append(self.scratch, .{ .url = url, .target = target });
        return index;
    }

    /// Resolve a markdown destination into an external URL, an in-document
    /// anchor, or a local document path.
    pub fn addLinkFromUrl(self: *Builder, url: []const u8) Allocator.Error!u32 {
        const owned_url = try self.dupe(url);
        const target = try self.resolveTarget(owned_url);
        return self.addLink(owned_url, target);
    }

    pub fn resolveTarget(self: *Builder, url: []const u8) Allocator.Error!LinkTarget {
        if (url.len > 0 and url[0] == '#') {
            const frag = try percentDecode(self.allocator, url[1..]);
            return .{ .anchor = frag };
        }
        if (hasScheme(url)) {
            return .{ .external = url };
        }
        const hash = mem.findScalar(u8, url, '#');
        const path_part = if (hash) |h| url[0..h] else url;
        const fragment = if (hash) |h| url[h + 1 ..] else null;
        if (path_part.len == 0) {
            const frag = if (fragment) |f| try percentDecode(self.allocator, f) else "";
            return .{ .anchor = frag };
        }
        const decoded = try percentDecode(self.allocator, path_part);
        const resolved = if (Io.Dir.path.isAbsolute(decoded))
            decoded
        else
            try Io.Dir.path.resolveAlloc(self.allocator, &.{ self.dir, decoded });
        const anchor = if (fragment) |f| try percentDecode(self.allocator, f) else null;
        return .{ .doc = .{ .path = resolved, .anchor = anchor } };
    }

    fn resolveImageSource(self: *Builder, src: []const u8) Allocator.Error!ImageSource {
        if (mem.startsWith(u8, src, "data:")) {
            return .{ .data = try decodeDataUri(self.allocator, src) orelse "" };
        }
        const no_fragment = if (mem.findScalar(u8, src, '#')) |h| src[0..h] else src;
        if (isRemoteUrl(no_fragment)) {
            return .{ .remote = try self.dupe(no_fragment) };
        }
        // A Markdown destination can point into the parser's scratch space. Unlike links,
        // images do not keep a copy of the URL. percentDecode can return its input.
        const decoded = try percentDecode(self.allocator, no_fragment);
        const resolved = if (Io.Dir.path.isAbsolute(decoded))
            try self.dupe(decoded)
        else
            try Io.Dir.path.resolveAlloc(self.allocator, &.{ self.dir, decoded });
        return .{ .path = resolved };
    }

    pub fn addImage(self: *Builder, src: []const u8, alt: []const u8) Allocator.Error!u32 {
        return self.addImageWithOptions(src, null, null, alt, null, null);
    }

    pub fn addImageWithOptions(
        self: *Builder,
        src: []const u8,
        dark_src: ?[]const u8,
        light_src: ?[]const u8,
        alt: []const u8,
        width_hint: ?u32,
        height_hint: ?u32,
    ) Allocator.Error!u32 {
        const owned_alt = try self.dupe(alt);
        const source = try self.resolveImageSource(src);
        const dark_source = if (dark_src) |dark| try self.resolveImageSource(dark) else null;
        const light_source = if (light_src) |light| try self.resolveImageSource(light) else null;
        const index: u32 = @intCast(self.images.items.len);
        try self.images.append(self.scratch, .{
            .source = source,
            .alt = owned_alt,
            .dark_source = dark_source,
            .light_source = light_source,
            .width_hint = width_hint,
            .height_hint = height_hint,
        });
        return index;
    }

    pub fn addImageData(
        self: *Builder,
        bytes: []const u8,
        alt: []const u8,
        dims: ?Dims,
    ) Allocator.Error!u32 {
        const owned_alt = try self.dupe(alt);
        const owned_bytes = try self.allocator.dupe(u8, bytes);
        const index: u32 = @intCast(self.images.items.len);
        try self.images.append(self.scratch, .{
            .source = .{ .data = owned_bytes },
            .alt = owned_alt,
            .dims = dims,
        });
        return index;
    }

    pub fn footnoteRef(self: *Builder, id: []const u8) Allocator.Error!FootnoteRef {
        const owned_id = try self.dupe(id);
        const gop = try self.footnote_ids.getOrPut(self.scratch, owned_id);
        var index: u32 = undefined;
        if (!gop.found_existing) {
            index = @intCast(self.footnotes.items.len);
            gop.value_ptr.* = index;
            try self.footnotes.append(self.scratch, .{ .id = owned_id });
        } else {
            index = gop.value_ptr.*;
        }
        const entry = &self.footnotes.items[index];
        entry.referenced = true;
        const anchor = try self.fmt("fn-{s}", .{entry.id});
        const url = try self.fmt("#{s}", .{entry.id});
        const link = try self.addLink(url, .{ .anchor = anchor });
        return .{ .number = index + 1, .link = link };
    }

    pub fn footnoteDefine(
        self: *Builder,
        id: []const u8,
        blocks: []const Block,
    ) Allocator.Error!void {
        const owned_id = try self.dupe(id);
        const gop = try self.footnote_ids.getOrPut(self.scratch, owned_id);
        if (gop.found_existing) {
            self.footnotes.items[gop.value_ptr.*].blocks = blocks;
            return;
        }
        const index: u32 = @intCast(self.footnotes.items.len);
        gop.value_ptr.* = index;
        try self.footnotes.append(self.scratch, .{
            .id = owned_id,
            .blocks = blocks,
        });
    }

    pub fn footnoteNumber(self: *const Builder, id: []const u8) ?u32 {
        const index = self.footnote_ids.get(id) orelse return null;
        return index + 1;
    }

    pub fn refLookup(self: *Builder, label: []const u8) ?RefDef {
        var stack_buf: [256]u8 = undefined;
        if (normalizeLabelInto(&stack_buf, label)) |normalized| {
            return self.refs.get(normalized);
        }
        const normalized = normalizeLabelAlloc(self.scratch, label) catch return null;
        defer self.scratch.free(normalized);
        return self.refs.get(normalized);
    }

    pub fn addRef(self: *Builder, label: []const u8, def: RefDef) Allocator.Error!void {
        const normalized = try normalizeLabelAlloc(self.allocator, label);
        try self.refs.put(self.scratch, normalized, def);
    }

    pub fn slug(self: *Builder, text: []const u8) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.scratch);
        var pending_dash = false;
        for (text) |c| {
            if (ascii.isAlphanumeric(c)) {
                if (pending_dash and out.items.len > 0) try out.append(self.scratch, '-');
                pending_dash = false;
                try out.append(self.scratch, ascii.toLower(c));
            } else if (c == ' ' or c == '\t' or c == '-' or c == '_') {
                pending_dash = true;
            } else if (c >= 0x80) {
                if (pending_dash and out.items.len > 0) try out.append(self.scratch, '-');
                pending_dash = false;
                try out.append(self.scratch, c);
            }
        }
        if (out.items.len == 0) try out.appendSlice(self.scratch, "section");
        if (self.slug_counts.getPtr(out.items)) |count_ptr| {
            const count = count_ptr.*;
            count_ptr.* = count + 1;
            return self.fmt("{s}-{d}", .{ out.items, count });
        }
        const base = try self.allocator.dupe(u8, out.items);
        try self.slug_counts.put(self.scratch, base, 1);
        return base;
    }

    pub fn deinit(self: *Builder) void {
        self.refs.deinit(self.scratch);
        self.links.deinit(self.scratch);
        self.images.deinit(self.scratch);
        self.footnotes.deinit(self.scratch);
        self.footnote_ids.deinit(self.scratch);
        self.slug_counts.deinit(self.scratch);
        self.* = undefined;
    }
};

fn isRemoteUrl(src: []const u8) bool {
    return (src.len >= 7 and ascii.eqlIgnoreCase(src[0..7], "http://")) or
        (src.len >= 8 and ascii.eqlIgnoreCase(src[0..8], "https://"));
}

pub fn hasScheme(url: []const u8) bool {
    if (url.len < 2 or !ascii.isAlphabetic(url[0])) return false;
    var i: usize = 1;
    while (i < url.len) : (i += 1) {
        const c = url[i];
        if (c == ':') return true;
        if (!(ascii.isAlphanumeric(c) or c == '+' or c == '-' or c == '.')) return false;
    }
    return false;
}

pub fn percentDecode(allocator: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (mem.findScalar(u8, text, '%') == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '%' and i + 2 < text.len) {
            const hi = std.fmt.charToDigit(text[i + 1], 16) catch {
                try out.append(allocator, text[i]);
                i += 1;
                continue;
            };
            const lo = std.fmt.charToDigit(text[i + 2], 16) catch {
                try out.append(allocator, text[i]);
                i += 1;
                continue;
            };
            try out.append(allocator, hi * 16 + lo);
            i += 3;
            continue;
        }
        try out.append(allocator, text[i]);
        i += 1;
    }
    return out.items;
}

fn decodeDataUri(allocator: Allocator, uri: []const u8) Allocator.Error!?[]const u8 {
    const comma = mem.findScalar(u8, uri, ',') orelse return null;
    const meta = uri[5..comma];
    const payload = uri[comma + 1 ..];
    const is_base64 = mem.endsWith(u8, meta, ";base64");
    if (!is_base64) {
        const decoded = try percentDecode(allocator, payload);
        return if (decoded.ptr == payload.ptr) try allocator.dupe(u8, decoded) else decoded;
    }
    const len = stdx.base64.standard.decodedLen(payload) catch return null;
    const buf = try allocator.alloc(u8, len);
    const decoded = stdx.base64.standard.decode(buf, payload) catch return null;
    return if (decoded.len == buf.len) decoded else try allocator.dupe(u8, decoded);
}

fn normalizeLabelInto(buf: []u8, label: []const u8) ?[]const u8 {
    var n: usize = 0;
    var space = false;
    const trimmed = mem.trim(u8, label, " \t\r\n");
    for (trimmed) |c| {
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
            space = true;
            continue;
        }
        if (space and n > 0) {
            if (n >= buf.len) return null;
            buf[n] = ' ';
            n += 1;
        }
        space = false;
        if (n >= buf.len) return null;
        buf[n] = ascii.toLower(c);
        n += 1;
    }
    return buf[0..n];
}

fn normalizeLabelAlloc(allocator: Allocator, label: []const u8) Allocator.Error![]const u8 {
    var list: std.ArrayList(u8) = .empty;
    var space = false;
    for (mem.trim(u8, label, " \t\r\n")) |c| {
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
            space = true;
            continue;
        }
        if (space and list.items.len > 0) try list.append(allocator, ' ');
        space = false;
        try list.append(allocator, ascii.toLower(c));
    }
    return list.items;
}

/// Plain text of an inline tree, used for image alt text, heading slugs, and
/// table column sizing.
pub fn inlinePlainText(
    arena: Allocator,
    scratch: Allocator,
    inlines: []const Inline,
) Allocator.Error![]const u8 {
    if (inlines.len == 1) {
        switch (inlines[0]) {
            .text => |text| return arena.dupe(u8, text),
            .code => |text| return arena.dupe(u8, text),
            .math => |text| return arena.dupe(u8, text),
            else => {},
        }
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(scratch);
    try appendInlinePlainText(scratch, &out, inlines);
    return arena.dupe(u8, out.items);
}

fn appendInlinePlainText(
    allocator: Allocator,
    out: *std.ArrayList(u8),
    inlines: []const Inline,
) Allocator.Error!void {
    for (inlines) |node| switch (node) {
        .text => |t| try out.appendSlice(allocator, t),
        .code => |t| try out.appendSlice(allocator, t),
        .math => |t| try out.appendSlice(allocator, t),
        .soft_break, .hard_break => try out.append(allocator, ' '),
        .emphasis => |children| try appendInlinePlainText(allocator, out, children),
        .strong => |children| try appendInlinePlainText(allocator, out, children),
        .strike => |children| try appendInlinePlainText(allocator, out, children),
        .link => |l| try appendInlinePlainText(allocator, out, l.children),
        .image => |img| try out.appendSlice(allocator, img.alt),
        .footnote_ref => |ref| {
            var buf: [16]u8 = undefined;
            const text = mem.print(&buf, "[{d}]", .{ref.number}) catch "";
            try out.appendSlice(allocator, text);
        },
    };
}

test "builder resolves external links, anchors, and relative files" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var b: Builder = .{
        .allocator = arena.allocator(),
        .scratch = testing.allocator,
        .dir = "/docs/guide",
    };
    defer b.deinit();

    const ext = b.addLinkFromUrl("https://example.com/x") catch unreachable;
    try testing.expectEqualStrings("https://example.com/x", b.links.items[ext].target.external);

    const anchor = b.addLinkFromUrl("#motivation") catch unreachable;
    try testing.expectEqualStrings("motivation", b.links.items[anchor].target.anchor);

    const doc_link = b.addLinkFromUrl("../api.md#parse") catch unreachable;
    try testing.expectEqualStrings("/docs/api.md", b.links.items[doc_link].target.doc.path);
    try testing.expectEqualStrings("parse", b.links.items[doc_link].target.doc.anchor.?);
}

test "builder generates unique heading slugs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var b: Builder = .{
        .allocator = arena.allocator(),
        .scratch = testing.allocator,
        .dir = "/docs",
    };
    defer b.deinit();
    try testing.expectEqualStrings("getting-started", try b.slug("Getting Started"));
    try testing.expectEqualStrings("getting-started-1", try b.slug("Getting Started!"));
    try testing.expectEqualStrings("getting-started-2", try b.slug("getting started"));
}

test "absolute and literal image sources outlive the parser buffer" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var b: Builder = .{
        .allocator = arena.allocator(),
        .scratch = testing.allocator,
        .dir = "/tmp",
    };
    defer b.deinit();
    var path = "/tmp/logo.svg".*;
    var uri = "data:image/svg+xml,<svg/>".*;
    const first = try b.addImage(&path, "logo");
    const second = try b.addImage(&uri, "inline");
    @memset(&path, 0);
    @memset(&uri, 0);
    try testing.expectEqualStrings("/tmp/logo.svg", b.images.items[first].source.path);
    try testing.expectEqualStrings("<svg/>", b.images.items[second].source.data);
}

test "data uri images decode from base64" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var b: Builder = .{
        .allocator = arena.allocator(),
        .scratch = testing.allocator,
        .dir = "/tmp",
    };
    defer b.deinit();
    const index = try b.addImage("data:image/png;base64,aGVsbG8=", "hi");
    try testing.expectEqualStrings("hello", b.images.items[index].source.data);
}

test "http image URLs stay remote and drop the fragment" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var b: Builder = .{
        .allocator = arena.allocator(),
        .scratch = testing.allocator,
        .dir = "/tmp",
    };
    defer b.deinit();
    const index = try b.addImage("HTTPS://example.com/chart.svg#dark", "chart");
    try testing.expectEqualStrings(
        "HTTPS://example.com/chart.svg",
        b.images.items[index].source.remote,
    );
    const nested = try b.addImage("http://example.com/a.png", "a");
    try testing.expectEqualStrings(
        "http://example.com/a.png",
        b.images.items[nested].source.remote,
    );
}
