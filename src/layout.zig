//! Document layout: turns the parsed markdown tree into styled, wrapped
//! terminal rows, placed links, headings, anchors, and image figures.

const std = @import("std");
const ascii = std.ascii;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const partitionPoint = std.sort.partitionPoint;
const testing = std.testing;

const vaxis = @import("vaxis");
const Color = vaxis.Color;
const Style = vaxis.Style;

const document = @import("document.zig");
const Document = document.Document;
const highlight = @import("highlight.zig");
const Imaging = @import("imaging.zig");
const ParserMod = @import("parser.zig");
const remote = @import("remote.zig");
const ThemeMod = @import("theme.zig");
const Theme = ThemeMod.Theme;

pub const no_link: u32 = std.math.maxInt(u32);
pub const no_image: u32 = std.math.maxInt(u32);

pub const no_plain: u32 = std.math.maxInt(u32);

// ast-grep-ignore: public-struct-field-default -- layout result
pub const Span = struct {
    text: []const u8,
    link: u32 = no_link,
    plain_offset: u32 = no_plain,
    style: u32 = 0,
    width: u16 = 0,
};

const WorkSpan = struct {
    text: []const u8,
    style: Style = .{},
    link: u32 = no_link,
    plain_offset: u32 = no_plain,
    width: u16 = 0,
};

// ast-grep-ignore: public-struct-field-default -- layout result
pub const Row = struct {
    spans: []const Span = &.{},
    plain: []const u8 = "",
    scale: u3 = 1,
};

// ast-grep-ignore: public-struct-field-default -- layout result
pub const PlacedImage = struct {
    image: u32,
    row: u32,
    rows: u16,
    cols: u16,
    x: u16,
    alt: []const u8,
    link: u32 = no_link,
    src_width: u32 = 0,
    src_height: u32 = 0,

    fn above(top: u32, img: PlacedImage) bool {
        return img.row + img.rows <= top;
    }
};

pub const PlacedLink = struct {
    row: u32,
    col: u16,
    width: u16,
    link: u32,
};

pub const HeadingEntry = struct {
    id: []const u8,
    text: []const u8,
    level: u8,
    row: u32,
    end_row: u32,

    fn started(top: u32, entry: HeadingEntry) bool {
        return entry.row <= top;
    }
};

pub const PlacedProblem = struct {
    row: u32,
    line: u32,
    message: []const u8,

    fn above(top: u32, problem: PlacedProblem) bool {
        return problem.row < top;
    }
};

pub const Anchor = struct {
    id: []const u8,
    row: u32,
};

// ast-grep-ignore: public-struct-field-default -- options bag
pub const Options = struct {
    width: u16,
    measure: ?u16 = null,
    theme: *const Theme,
    io: ?Io = null,
    cell_w: u16 = 8,
    cell_h: u16 = 16,
    images: bool = true,
    remote: ?*const remote.Cache = null,
    max_image_rows: u16 = 28,
    scaled_h1: bool = false,
    plain: bool = false,
};

const bottom_padding = 2;

// ast-grep-ignore: public-struct-field-default -- layout result
pub const Layout = struct {
    arena: std.heap.ArenaAllocator,
    rows: []Row = &.{},
    images: []PlacedImage = &.{},
    links: []PlacedLink = &.{},
    headings: []HeadingEntry = &.{},
    problems: []const PlacedProblem = &.{},
    anchors: []Anchor = &.{},
    styles: []const Style = &.{},
    width: u16 = 0,
    measure: u16 = 0,
    margin_x: u16 = 0,

    pub fn deinit(self: *Layout) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn maxScroll(self: *const Layout, body: u16) u32 {
        const content: u32 = @intCast(self.rows.len -| bottom_padding);
        if (content <= body) return 0;
        // Padding alone must never fill the viewport, even in a one-row pane.
        return content - body + @min(bottom_padding, body -| 1);
    }

    pub fn headingAt(self: *const Layout, top: u32) ?u32 {
        const after = partitionPoint(HeadingEntry, self.headings, top, HeadingEntry.started);
        return if (after == 0) null else @intCast(after - 1);
    }

    /// Drawing, click targets and keyboard zoom share the same partially visible figures.
    pub fn visibleImages(self: *const Layout, top: u32, height: u16) []const PlacedImage {
        const first = partitionPoint(PlacedImage, self.images, top, PlacedImage.above);
        var end = first;
        while (end < self.images.len and self.images[end].row < top +| height) end += 1;
        return self.images[first..end];
    }

    /// Reflow changes row counts, but not the order of headings in the same document.
    pub fn reflowRow(self: *const Layout, next: *const Layout, top: u32) u32 {
        const after = partitionPoint(HeadingEntry, self.headings, top, HeadingEntry.started);
        const old_start = if (after == 0) 0 else self.headings[after - 1].row;
        const new_start = if (after == 0) 0 else next.headings[after - 1].row;
        const old_end = self.sectionEnd(after);
        const new_end = next.sectionEnd(after);
        // Round to the nearest row so a round trip through the outline does not creep up.
        const length = @max(1, old_end - old_start);
        const offset = @as(u64, top - old_start) * (new_end - new_start);
        const row: u32 = @intCast((offset + length / 2) / length);
        return @min(new_start + row, new_end -| 1);
    }

    fn sectionEnd(self: *const Layout, after: usize) u32 {
        if (after < self.headings.len) return self.headings[after].row;
        return @intCast(self.rows.len);
    }

    pub fn nextProblem(self: *const Layout, top: u32, focused: ?u32) ?u32 {
        if (self.problems.len == 0) return null;
        // Several blocks can share one scroll position on the last page.
        if (focused) |index| return @intCast((index + 1) % self.problems.len);
        const first = partitionPoint(PlacedProblem, self.problems, top, PlacedProblem.above);
        return if (first < self.problems.len) @intCast(first) else 0;
    }

    /// Find the row for a link fragment, matching GitHub-style heading slugs.
    pub fn findAnchor(self: *const Layout, fragment: []const u8) ?u32 {
        for (self.anchors) |a| {
            if (mem.eql(u8, a.id, fragment)) return a.row;
        }
        var buf: [256]u8 = undefined;
        const normalized = normalizeAnchor(&buf, fragment) orelse return null;
        for (self.anchors) |a| {
            if (mem.eql(u8, a.id, normalized)) return a.row;
        }
        return null;
    }

    /// The link under a content-relative cell, if any.
    pub fn linkAt(self: *const Layout, row: u32, col: u16) ?u32 {
        var lo: usize = 0;
        var hi: usize = self.links.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const link = self.links[mid];
            if (link.row < row or (link.row == row and link.col + link.width <= col)) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo >= self.links.len) return null;
        const link = self.links[lo];
        if (link.row != row) return null;
        if (col < link.col or col >= link.col + link.width) return null;
        return link.link;
    }
};

fn normalizeAnchor(buf: []u8, fragment: []const u8) ?[]const u8 {
    var n: usize = 0;
    var pending_dash = false;
    for (fragment) |c| {
        if (ascii.isAlphanumeric(c)) {
            if (pending_dash and n > 0) {
                if (n >= buf.len) return null;
                buf[n] = '-';
                n += 1;
            }
            pending_dash = false;
            if (n >= buf.len) return null;
            buf[n] = ascii.toLower(c);
            n += 1;
        } else if (c == ' ' or c == '\t' or c == '-' or c == '_') {
            pending_dash = true;
        } else if (c >= 0x80) {
            if (pending_dash and n > 0) {
                if (n >= buf.len) return null;
                buf[n] = '-';
                n += 1;
            }
            pending_dash = false;
            if (n >= buf.len) return null;
            buf[n] = c;
            n += 1;
        }
    }
    return buf[0..n];
}

pub fn displayWidth(text: []const u8) u16 {
    // Most spans are ASCII. Skip the Unicode table walk for them.
    for (text) |c| {
        if (c < 0x20 or c >= 0x7f) return vaxis.gwidth.gwidth(text, .unicode);
    }
    return @intCast(@min(text.len, std.math.maxInt(u16)));
}

const spaces_pool: [128]u8 = @splat(' ');

const rule_pool: [256 * 3]u8 = blk: {
    var buf: [256 * 3]u8 = undefined;
    for (0..256) |i| {
        buf[i * 3] = 0xe2;
        buf[i * 3 + 1] = 0x94;
        buf[i * 3 + 2] = 0x80;
    }
    break :blk buf;
};

fn spaces(n: u16) []const u8 {
    return spaces_pool[0..@min(n, spaces_pool.len)];
}

const Prefix = struct {
    spans: [16]WorkSpan = undefined,
    len: u8 = 0,
    width: u16 = 0,

    fn add(self: Prefix, text: []const u8, style: Style) Prefix {
        var next = self;
        if (next.len < next.spans.len and text.len > 0) {
            const w = displayWidth(text);
            next.spans[next.len] = .{ .text = text, .style = style, .width = w };
            next.len += 1;
            next.width += w;
        }
        return next;
    }

    fn addSpaces(self: Prefix, n: u16) Prefix {
        if (n == 0) return self;
        return self.add(spaces(n), .{});
    }
};

const BlockCtx = struct {
    prefix: Prefix = .{},
    bg: Color = .default,
    list_depth: u8 = 0,
};

const Run = struct {
    text: []const u8,
    style: Style,
    link: u32 = no_link,
};

const ImagePiece = struct {
    img: document.ImageInline,
    link: u32 = no_link,
};

const Piece = union(enum) {
    run: Run,
    image: ImagePiece,
    hard_break,
};

const Builder = struct {
    gpa: Allocator,
    arena: Allocator,
    doc: *const Document,
    theme: *const Theme,
    opts: Options,
    measure: u16,

    rows: std.ArrayList(Row) = .empty,
    images: std.ArrayList(PlacedImage) = .empty,
    links: std.ArrayList(PlacedLink) = .empty,
    headings: std.ArrayList(HeadingEntry) = .empty,
    problems: std.ArrayList(PlacedProblem) = .empty,
    anchors: std.ArrayList(Anchor) = .empty,
    styles: std.ArrayList(Style) = .empty,

    last_blank: bool = true,
    row_spans: std.ArrayList(WorkSpan) = .empty,
    row_plain: std.ArrayList(u8) = .empty,
    row_prefixed: u8 = 0,
    row_col: u16 = 0,
    row_open: bool = false,
    row_bg: Color = .default,

    word_frags: std.ArrayList(Run) = .empty,
    space_frags: std.ArrayList(Run) = .empty,
    pieces: std.ArrayList(Piece) = .empty,
    line_runs: std.ArrayList(Run) = .empty,
    cell_runs: std.ArrayList(Run) = .empty,
    cell_lines: std.ArrayList([]const []const WorkSpan) = .empty,
    cell_flat: std.ArrayList(WorkSpan) = .empty,
    cell_breaks: std.ArrayList(usize) = .empty,

    fn init(gpa: Allocator, arena: Allocator, doc: *const Document, opts: Options) Builder {
        const width = opts.width;
        const cap: u16 = if (width > 2) width - 2 else width;
        var measure: u16 = opts.measure orelse @min(cap, 100);
        if (measure < 16) measure = @min(width, 16);
        if (measure > width) measure = width;
        return .{
            .gpa = gpa,
            .arena = arena,
            .doc = doc,
            .theme = opts.theme,
            .opts = opts,
            .measure = measure,
        };
    }

    fn deinit(self: *Builder) void {
        self.rows.deinit(self.gpa);
        self.images.deinit(self.gpa);
        self.links.deinit(self.gpa);
        self.headings.deinit(self.gpa);
        self.problems.deinit(self.gpa);
        self.anchors.deinit(self.gpa);
        self.styles.deinit(self.gpa);
        self.freeCellLines();
        self.row_spans.deinit(self.gpa);
        self.row_plain.deinit(self.gpa);
        self.word_frags.deinit(self.gpa);
        self.space_frags.deinit(self.gpa);
        self.pieces.deinit(self.gpa);
        self.line_runs.deinit(self.gpa);
        self.cell_runs.deinit(self.gpa);
        self.cell_lines.deinit(self.gpa);
        self.cell_flat.deinit(self.gpa);
        self.cell_breaks.deinit(self.gpa);
        self.* = undefined;
    }

    fn styleId(self: *Builder, style: Style) Allocator.Error!u32 {
        for (self.styles.items, 0..) |existing, i| {
            if (existing.eql(style)) return @intCast(i);
        }
        const id: u32 = @intCast(self.styles.items.len);
        try self.styles.append(self.gpa, style);
        return id;
    }

    fn freeCellLines(self: *Builder) void {
        for (self.cell_lines.items) |lines| {
            for (lines) |line| self.gpa.free(line);
            self.gpa.free(lines);
        }
        self.cell_lines.clearRetainingCapacity();
    }

    // ---- row assembly ----

    fn beginRow(self: *Builder, prefix: Prefix, bg: Color) Allocator.Error!void {
        self.row_spans.clearRetainingCapacity();
        self.row_plain.clearRetainingCapacity();
        self.row_prefixed = prefix.len;
        self.row_col = prefix.width;
        self.row_bg = bg;
        for (prefix.spans[0..prefix.len]) |sp| {
            var copy = sp;
            copy.style.bg = bg;
            try self.row_spans.append(self.gpa, copy);
        }
        self.row_open = true;
    }

    fn rowAppend(
        self: *Builder,
        text: []const u8,
        style: Style,
        link: u32,
        plain: bool,
    ) Allocator.Error!void {
        if (text.len == 0) return;
        try self.rowAppendSized(text, displayWidth(text), style, link, plain);
    }

    fn rowAppendSized(
        self: *Builder,
        text: []const u8,
        w: u16,
        style: Style,
        link: u32,
        plain: bool,
    ) Allocator.Error!void {
        var st = style;
        if (Color.eql(st.bg, .default)) st.bg = self.row_bg;
        const plain_offset: u32 = if (plain) @intCast(self.row_plain.items.len) else no_plain;
        if (plain and self.row_spans.items.len > self.row_prefixed) {
            const last = &self.row_spans.items[self.row_spans.items.len - 1];
            if (last.link == link and last.plain_offset != no_plain and
                last.style.eql(st) and
                last.plain_offset + last.text.len == plain_offset and
                last.text.ptr + last.text.len == text.ptr)
            {
                try self.row_plain.appendSlice(self.gpa, text);
                const new_len = last.text.len + text.len;
                last.text = last.text.ptr[0..new_len];
                last.width +|= w;
                self.row_col +|= w;
                return;
            }
        }
        try self.row_spans.append(self.gpa, .{
            .text = text,
            .style = st,
            .link = link,
            .plain_offset = plain_offset,
            .width = w,
        });
        if (plain) try self.row_plain.appendSlice(self.gpa, text);
        self.row_col +|= w;
    }

    fn rowAppendSpaces(self: *Builder, n: u16) Allocator.Error!void {
        if (n == 0) return;
        try self.row_spans.append(self.gpa, .{
            .text = spaces(n),
            .style = .{ .bg = self.row_bg },
            .width = n,
        });
        self.row_col +|= n;
    }

    fn finishRow(self: *Builder, is_blank: bool) Allocator.Error!void {
        if (!self.row_open) return;
        if (!Color.eql(self.row_bg, .default) and self.row_col < self.measure) {
            const pad_len = self.measure - self.row_col;
            const pad = try self.arena.alloc(u8, pad_len);
            @memset(pad, ' ');
            try self.row_spans.append(self.gpa, .{
                .text = pad,
                .style = .{ .bg = self.row_bg },
                .width = pad_len,
            });
        }
        const row_index: u32 = @intCast(self.rows.items.len);
        var col: u16 = 0;
        var i: usize = 0;
        while (i < self.row_prefixed and i < self.row_spans.items.len) : (i += 1) {
            col += self.row_spans.items[i].width;
        }
        var open_link: u32 = no_link;
        var open_start: u16 = 0;
        var open_end: u16 = 0;
        while (i < self.row_spans.items.len) : (i += 1) {
            const sp = self.row_spans.items[i];
            const w = sp.width;
            if (sp.link != no_link) {
                if (open_link == sp.link and open_end == col) {
                    open_end += w;
                } else {
                    if (open_link != no_link) {
                        try self.links.append(self.gpa, .{
                            .row = row_index,
                            .col = open_start,
                            .width = open_end - open_start,
                            .link = open_link,
                        });
                    }
                    open_link = sp.link;
                    open_start = col;
                    open_end = col + w;
                }
            } else if (open_link != no_link) {
                try self.links.append(self.gpa, .{
                    .row = row_index,
                    .col = open_start,
                    .width = open_end - open_start,
                    .link = open_link,
                });
                open_link = no_link;
            }
            col += w;
        }
        if (open_link != no_link) {
            try self.links.append(self.gpa, .{
                .row = row_index,
                .col = open_start,
                .width = open_end - open_start,
                .link = open_link,
            });
        }
        const spans = try self.arena.alloc(Span, self.row_spans.items.len);
        for (self.row_spans.items, spans) |sp, *dst| {
            dst.* = .{
                .text = sp.text,
                .link = sp.link,
                .plain_offset = sp.plain_offset,
                .style = try self.styleId(sp.style),
                .width = sp.width,
            };
        }
        const plain = try self.arena.dupe(u8, self.row_plain.items);
        try self.rows.append(self.gpa, .{ .spans = spans, .plain = plain });
        self.row_open = false;
        self.last_blank = is_blank;
    }

    fn space(self: *Builder, ctx: BlockCtx) Allocator.Error!void {
        if (self.rows.items.len == 0 or self.last_blank) return;
        try self.beginRow(ctx.prefix, ctx.bg);
        try self.finishRow(true);
    }

    // ---- inline flattening ----

    fn flattenPieces(
        self: *Builder,
        inlines: []const document.Inline,
        base: Style,
        link: u32,
        out: *std.ArrayList(Piece),
    ) Allocator.Error!void {
        for (inlines) |node| {
            switch (node) {
                .text => |text| try appendPieceRun(out, self.gpa, .{
                    .text = text,
                    .style = base,
                    .link = link,
                }),
                .code => |text| {
                    var style = base;
                    style.fg = self.theme.inline_code_fg;
                    style.bg = self.theme.inline_code_bg;
                    try appendPieceRun(out, self.gpa, .{
                        .text = text,
                        .style = style,
                        .link = link,
                    });
                },
                .math => |text| {
                    var style = base;
                    style.fg = self.theme.inline_code_fg;
                    style.italic = true;
                    try appendPieceRun(out, self.gpa, .{
                        .text = text,
                        .style = style,
                        .link = link,
                    });
                },
                .soft_break => try appendPieceRun(out, self.gpa, .{
                    .text = " ",
                    .style = base,
                    .link = link,
                }),
                .hard_break => try out.append(self.gpa, .hard_break),
                .emphasis => |children| {
                    var style = base;
                    style.italic = true;
                    try self.flattenPieces(children, style, link, out);
                },
                .strong => |children| {
                    var style = base;
                    style.bold = true;
                    try self.flattenPieces(children, style, link, out);
                },
                .strike => |children| {
                    var style = base;
                    style.strikethrough = true;
                    try self.flattenPieces(children, style, link, out);
                },
                .link => |l| {
                    var style = base;
                    style.fg = self.theme.link;
                    style.ul = self.theme.link_underline;
                    style.ul_style = .curly;
                    try self.flattenPieces(l.children, style, l.link, out);
                },
                .image => |img| {
                    try out.append(self.gpa, .{ .image = .{ .img = img, .link = link } });
                },
                .footnote_ref => |ref| {
                    var style = base;
                    style.fg = self.theme.link;
                    style.ul = self.theme.link_underline;
                    style.ul_style = .curly;
                    const text = try self.arena.print("[{d}]", .{ref.number});
                    try appendPieceRun(out, self.gpa, .{
                        .text = text,
                        .style = style,
                        .link = ref.link,
                    });
                },
            }
        }
    }

    fn flattenRuns(
        self: *Builder,
        inlines: []const document.Inline,
        base: Style,
        out: *std.ArrayList(Run),
    ) Allocator.Error!void {
        self.pieces.clearRetainingCapacity();
        try self.flattenPieces(inlines, base, no_link, &self.pieces);
        for (self.pieces.items) |piece| switch (piece) {
            .run => |run| try appendRunList(out, self.gpa, run),
            .image => |img_piece| {
                var style = base;
                style.italic = true;
                style.dim = true;
                if (img_piece.link != no_link) {
                    style.fg = self.theme.link;
                    style.ul = self.theme.link_underline;
                    style.ul_style = .curly;
                }
                try appendRunList(out, self.gpa, .{
                    .text = img_piece.img.alt,
                    .style = style,
                    .link = img_piece.link,
                });
            },
            .hard_break => try appendRunList(out, self.gpa, .{ .text = " ", .style = base }),
        };
    }

    // ---- paragraph flow ----

    fn emitParagraph(
        self: *Builder,
        inlines: []const document.Inline,
        base: Style,
        bg: Color,
        first_prefix: Prefix,
        cont_prefix: Prefix,
        force_row: bool,
    ) Allocator.Error!void {
        self.pieces.clearRetainingCapacity();
        try self.flattenPieces(inlines, base, no_link, &self.pieces);
        var flow: Flow = .{
            .b = self,
            .first_prefix = first_prefix,
            .cont_prefix = cont_prefix,
            .bg = bg,
        };
        var row_seen = false;
        for (self.pieces.items) |piece| switch (piece) {
            .run => |run| {
                try flow.feedRun(run);
                if (self.row_open) row_seen = true;
            },
            .hard_break => {
                try flow.flushWord();
                self.space_frags.clearRetainingCapacity();
                if (self.row_open) try flow.endRow();
                row_seen = true;
            },
            .image => |img_piece| {
                try flow.flushWord();
                self.space_frags.clearRetainingCapacity();
                if (self.row_open) try flow.endRow();
                row_seen = true;
                if (flow.first_line and first_prefix.width != cont_prefix.width) {
                    try self.beginRow(first_prefix, bg);
                    try self.finishRow(false);
                }
                flow.first_line = false;
                try self.emitImage(img_piece.img, img_piece.link, cont_prefix, bg);
            },
        };
        try flow.flushWord();
        self.space_frags.clearRetainingCapacity();
        if (self.row_open) {
            try flow.endRow();
            row_seen = true;
        }
        if (force_row and !row_seen) {
            try self.beginRow(first_prefix, bg);
            try self.finishRow(false);
        }
    }

    // ---- images ----

    fn placeholderText(
        self: *Builder,
        img: document.ImageInline,
        ref: *const document.ImageRef,
    ) Allocator.Error![]const u8 {
        const alt = if (img.alt.len > 0) img.alt else "unavailable";
        var state: ?remote.EntryState = null;
        if (self.opts.remote) |cache| {
            switch (ref.sourceFor(self.theme.dark)) {
                .remote => |url| state = cache.state(url),
                else => {},
            }
        }
        return switch (state orelse .ready) {
            .pending => self.arena.print("[image: {s} · loading]", .{alt}),
            .failed => self.arena.print("[image: {s} · failed]", .{alt}),
            .ready => self.arena.print("[image: {s}]", .{alt}),
        };
    }

    fn diagramDims(self: *Builder, index: u32) ?document.Dims {
        const ref = &self.doc.images[index];
        if (ref.dims) |dims| return dims;
        const io = self.opts.io orelse return null;
        return Imaging.probe(self.gpa, io, ref, self.theme.dark, self.opts.remote);
    }

    fn emitImage(
        self: *Builder,
        img: document.ImageInline,
        link: u32,
        prefix: Prefix,
        bg: Color,
    ) Allocator.Error!void {
        const ref = &self.doc.images[img.index];
        const dims: ?document.Dims = if (self.opts.images) blk: {
            if (ref.dims) |d| break :blk d;
            if (self.opts.io) |io| {
                break :blk Imaging.probe(self.gpa, io, ref, self.theme.dark, self.opts.remote);
            }
            break :blk null;
        } else null;
        if (dims == null or dims.?.width == 0 or dims.?.height == 0) {
            const placeholder = try self.placeholderText(img, ref);
            const style: Style = .{ .italic = true, .dim = true };
            var flow: Flow = .{
                .b = self,
                .first_prefix = prefix,
                .cont_prefix = prefix,
                .bg = bg,
                .first_line = false,
            };
            try flow.feedRun(.{ .text = placeholder, .style = style });
            try flow.flushWord();
            if (self.row_open) try flow.endRow();
            return;
        }
        const d = dims.?;
        const avail: u16 = if (self.measure > prefix.width) self.measure - prefix.width else 1;
        const cw: u64 = if (self.opts.cell_w == 0) 8 else self.opts.cell_w;
        const ch: u64 = if (self.opts.cell_h == 0) 16 else self.opts.cell_h;
        const iw: u64 = d.width;
        const ih: u64 = d.height;
        const max_rows: u64 = if (self.opts.max_image_rows == 0) 1 else self.opts.max_image_rows;
        var cols: u64 = @max(1, @divCeil(iw, cw));
        if (cols > avail) cols = avail;
        var rows: u64 = @max(1, @divCeil(cols * cw * ih, iw * ch));
        if (rows > max_rows) {
            rows = max_rows;
            const fit_cols = @max(1, (rows * ch * iw) / (cw * ih));
            cols = @min(cols, fit_cols);
            if (cols > avail) cols = avail;
            rows = @min(max_rows, @max(1, @divCeil(cols * cw * ih, iw * ch)));
        }
        const offset: u16 = switch (img.alignment) {
            .center => if (@as(u64, avail) > cols)
                @intCast((@as(u64, avail) - cols) / 2)
            else
                0,
            .right => if (@as(u64, avail) > cols)
                @intCast(@as(u64, avail) - cols)
            else
                0,
            else => 0,
        };
        const top_row: u32 = @intCast(self.rows.items.len);
        const cols16: u16 = @intCast(cols);
        const rows16: u16 = @intCast(rows);
        const image_x = prefix.width + offset;
        try self.images.append(self.gpa, .{
            .image = img.index,
            .row = top_row,
            .rows = rows16,
            .cols = cols16,
            .x = image_x,
            .alt = img.alt,
            .link = link,
            .src_width = d.width,
            .src_height = d.height,
        });
        if (link != no_link) {
            try self.links.append(self.gpa, .{
                .row = top_row,
                .col = image_x,
                .width = cols16,
                .link = link,
            });
        }
        for (0..rows16) |_| {
            try self.beginRow(prefix, bg);
            try self.finishRow(false);
        }
    }

    // ---- blocks ----

    fn emitBlocks(
        self: *Builder,
        blocks: []const document.Block,
        ctx: BlockCtx,
        space_between: bool,
    ) Allocator.Error!void {
        var after_h2 = false;
        for (blocks, 0..) |block, idx| {
            // Keep prose with its heading. Tinted blocks need their own margin.
            const attached = after_h2 and (block == .paragraph or block == .list);
            if (idx > 0 and space_between and !attached) try self.space(ctx);
            try self.emitBlock(block, ctx);
            after_h2 = !self.opts.plain and block == .heading and block.heading.level == 2;
        }
    }

    fn emitBlock(self: *Builder, block: document.Block, ctx: BlockCtx) Allocator.Error!void {
        switch (block) {
            .paragraph => |inlines| {
                try self.emitParagraph(inlines, .{}, ctx.bg, ctx.prefix, ctx.prefix, false);
            },
            .heading => |h| try self.emitHeading(h, ctx),
            .code => |c| {
                const diagram = c.diagram;
                if (self.opts.images and diagram != null and self.diagramDims(diagram.?) != null) {
                    const ref = &self.doc.images[diagram.?];
                    try self.emitImage(.{
                        .index = diagram.?,
                        .alt = ref.alt,
                        .alignment = .none,
                    }, no_link, ctx.prefix, ctx.bg);
                } else {
                    try self.emitCode(c, ctx);
                }
            },
            .quote => |q| try self.emitQuote(q, ctx),
            .list => |l| try self.emitList(l, ctx),
            .table => |t| try self.emitTable(t, ctx),
            .rule => try self.emitRule(ctx),
        }
    }

    fn headingStyle(self: *Builder, level: u8) Style {
        var style: Style = .{};
        switch (level) {
            1, 2 => {
                style.bold = true;
                style.fg = self.theme.accent;
            },
            3 => style.fg = self.theme.accent,
            4 => style.bold = true,
            5 => {
                style.bold = true;
                style.dim = true;
            },
            else => {
                style.bold = true;
                style.dim = true;
                style.italic = true;
            },
        }
        return style;
    }

    fn emitHeading(self: *Builder, h: document.Heading, ctx: BlockCtx) Allocator.Error!void {
        const start_row: u32 = @intCast(self.rows.items.len);
        try self.emitHeadingText(h, ctx);
        try self.anchors.append(self.gpa, .{ .id = h.id, .row = start_row });
        try self.headings.append(self.gpa, .{
            .id = h.id,
            .text = h.text,
            .level = h.level,
            .row = start_row,
            .end_row = @intCast(self.rows.items.len),
        });
    }

    fn emitHeadingText(self: *Builder, h: document.Heading, ctx: BlockCtx) Allocator.Error!void {
        if (try self.emitScaledTitle(h, ctx)) return;
        const banded = h.level == 1 and !Color.eql(self.theme.title_bg, .default);
        if (banded) {
            const bar = ctx.prefix.add("▌ ", .{ .fg = self.theme.accent, .bold = true });
            try self.emitParagraph(
                h.inlines,
                self.headingStyle(1),
                self.theme.title_bg,
                bar,
                bar,
                true,
            );
            return;
        }
        try self.emitParagraph(
            h.inlines,
            self.headingStyle(h.level),
            ctx.bg,
            ctx.prefix,
            ctx.prefix,
            true,
        );
        // Plain output has no color or weight to distinguish headings from prose.
        if (h.level == 1 or (self.opts.plain and h.level == 2)) try self.emitRule(ctx);
    }

    fn emitScaledTitle(self: *Builder, h: document.Heading, ctx: BlockCtx) Allocator.Error!bool {
        if (h.level != 1 or !self.opts.scaled_h1 or ctx.prefix.width != 0) return false;
        const w = displayWidth(h.text);
        if (w == 0 or @as(u32, w) * 2 > self.measure) return false;
        try self.beginRow(ctx.prefix, ctx.bg);
        try self.rowAppendSized(h.text, w, self.headingStyle(1), no_link, true);
        try self.finishRow(false);
        self.rows.items[self.rows.items.len - 1].scale = 2;
        try self.beginRow(ctx.prefix, ctx.bg);
        try self.finishRow(false);
        return true;
    }

    fn ruleGlyphs(self: *Builder, width: u16) Allocator.Error![]const u8 {
        if (width <= rule_pool.len / 3) return rule_pool[0 .. @as(usize, width) * 3];
        const buf = try self.arena.alloc(u8, @as(usize, width) * 3);
        var at: usize = 0;
        for (0..width) |_| {
            buf[at] = 0xe2;
            buf[at + 1] = 0x94;
            buf[at + 2] = 0x80;
            at += 3;
        }
        return buf;
    }

    fn emitRule(self: *Builder, ctx: BlockCtx) Allocator.Error!void {
        const width: u16 =
            if (self.measure > ctx.prefix.width) self.measure - ctx.prefix.width else 0;
        try self.beginRow(ctx.prefix, ctx.bg);
        if (width > 0) {
            try self.rowAppendSized(
                try self.ruleGlyphs(width),
                width,
                .{ .fg = self.theme.border },
                no_link,
                false,
            );
        }
        try self.finishRow(false);
    }

    fn emitQuote(self: *Builder, q: document.Quote, ctx: BlockCtx) Allocator.Error!void {
        const bg: Color =
            if (q.alert) |a| self.theme.alertBg(themeAlert(a)) else self.theme.quote_bg;
        const bar_color: Color =
            if (q.alert) |a| self.theme.alertFg(themeAlert(a)) else self.theme.quote_bar;
        const new_prefix = ctx.prefix.add("│ ", .{ .fg = bar_color });
        const child_ctx: BlockCtx = .{
            .prefix = new_prefix,
            .bg = bg,
            .list_depth = ctx.list_depth,
        };
        if (q.alert) |a| {
            try self.beginRow(new_prefix, bg);
            const label = alertLabel(a);
            const marker = if (a == .warning or a == .caution) "▲ " else "● ";
            const marker_text = try self.arena.print("{s}{s}", .{ marker, label });
            try self.rowAppend(marker_text, .{ .fg = bar_color, .bold = true }, no_link, false);
            try self.finishRow(false);
        }
        try self.emitBlocks(q.blocks, child_ctx, true);
    }

    fn alertLabel(alert: document.Alert) []const u8 {
        return switch (alert) {
            .note => "Note",
            .tip => "Tip",
            .important => "Important",
            .warning => "Warning",
            .caution => "Caution",
        };
    }

    fn themeAlert(alert: document.Alert) ThemeMod.Alert {
        return switch (alert) {
            .note => .note,
            .tip => .tip,
            .important => .important,
            .warning => .warning,
            .caution => .caution,
        };
    }

    fn emitList(self: *Builder, list: document.List, ctx: BlockCtx) Allocator.Error!void {
        const depth = ctx.list_depth;
        const bullet: []const u8 = switch (depth % 3) {
            0 => "• ",
            1 => "◦ ",
            else => "▪ ",
        };
        const item_count: u32 = @intCast(if (list.items.len > 0) list.items.len - 1 else 0);
        const last_num: u32 = list.start + item_count;
        const num_width: u8 = digits(last_num);
        for (list.items, 0..) |item, idx| {
            if (idx > 0 and list.loose and list.items.len > 1) try self.space(ctx);
            var marker_text: []const u8 = bullet;
            var marker_style: Style = .{ .fg = self.theme.accent };
            var marker_width: u16 = 2;
            if (item.task) |checked| {
                marker_text = if (checked) "☑ " else "☐ ";
                marker_style =
                    if (checked) .{ .fg = self.theme.task_done_fg } else .{ .dim = true };
            } else if (list.ordered) {
                const num = list.start + @as(u32, @intCast(idx));
                const formatted = try self.arena.print("{d}", .{num});
                const formatted_len: u8 = @intCast(formatted.len);
                const pad: u8 = if (num_width > formatted_len) num_width - formatted_len else 0;
                marker_text = try self.arena.print("{s}{s}. ", .{ spaces(pad), formatted });
            }
            marker_width = displayWidth(marker_text);
            const first_prefix = ctx.prefix.add(marker_text, marker_style);
            const cont_prefix = ctx.prefix.addSpaces(marker_width);
            const item_ctx: BlockCtx = .{
                .prefix = cont_prefix,
                .bg = ctx.bg,
                .list_depth = depth + 1,
            };
            var first_block_handled = false;
            if (item.blocks.len > 0 and item.blocks[0] == .paragraph) {
                try self.emitParagraph(
                    item.blocks[0].paragraph,
                    .{},
                    ctx.bg,
                    first_prefix,
                    cont_prefix,
                    false,
                );
                first_block_handled = true;
            } else {
                try self.beginRow(first_prefix, ctx.bg);
                try self.finishRow(false);
            }
            const rest = if (first_block_handled) item.blocks[1..] else item.blocks;
            try self.emitBlocks(rest, item_ctx, list.loose);
        }
    }

    fn digits(n: u32) u8 {
        var value = n;
        var count: u8 = 1;
        while (value >= 10) : (value /= 10) count += 1;
        return count;
    }

    fn emitCodeLabel(self: *Builder, code: document.CodeBlock, width: u16) Allocator.Error!void {
        const label = code.lang_name orelse return;
        const dim: Style = .{ .dim = true };
        const label_w = displayWidth(label);
        if (code.diagram_error) |problem| {
            try self.problems.append(self.gpa, .{
                .row = @intCast(self.rows.items.len),
                .line = problem.line,
                .message = problem.message,
            });
            const message = vaxis.gwidth.truncate(problem.message, width, .unicode);
            const room = width - @as(u16, @intCast(message.width));
            if (room >= label_w + 3) {
                try self.rowAppendSpaces(room - label_w - 3);
                try self.rowAppend(label, dim, no_link, false);
                try self.rowAppend(" · ", dim, no_link, false);
            } else {
                try self.rowAppendSpaces(room);
            }
            const err: Style = .{ .fg = self.theme.alertFg(.caution), .bold = true };
            try self.rowAppend(message.text, err, no_link, false);
        } else if (label_w <= width) {
            try self.rowAppendSpaces(width - label_w);
            try self.rowAppend(label, dim, no_link, false);
        }
    }

    fn emitCode(self: *Builder, code: document.CodeBlock, ctx: BlockCtx) Allocator.Error!void {
        const bg = self.theme.code_bg;
        const pad_prefix = ctx.prefix.add("  ", .{});
        try self.beginRow(pad_prefix, bg);
        try self.emitCodeLabel(code, self.measure -| pad_prefix.width -| 2);
        try self.finishRow(false);

        const limit: u16 = if (self.measure > 2) self.measure - 2 else self.measure;
        var cursor: usize = 0;
        var line_start: usize = 0;
        const text = code.text;
        while (line_start <= text.len) {
            const newline = mem.findScalarPos(u8, text, line_start, '\n');
            const line_end = newline orelse text.len;
            try self.buildCodeRuns(text, line_start, line_end, code.tokens, &cursor);
            try self.emitFixedRuns(self.line_runs.items, pad_prefix, bg, limit);
            if (newline == null) break;
            line_start = line_end + 1;
            if (line_start > text.len) break;
        }

        try self.beginRow(pad_prefix, bg);
        try self.finishRow(false);
    }

    fn buildCodeRuns(
        self: *Builder,
        text: []const u8,
        line_start: usize,
        line_end: usize,
        tokens: []const highlight.Token,
        cursor: *usize,
    ) Allocator.Error!void {
        self.line_runs.clearRetainingCapacity();
        const base: Style = .{ .bg = self.theme.code_bg };
        var at = line_start;
        while (cursor.* < tokens.len) {
            const tok = tokens[cursor.*];
            if (tok.end <= line_start) {
                cursor.* += 1;
                continue;
            }
            if (tok.start >= line_end) break;
            const s: usize = @max(@as(usize, tok.start), line_start);
            const e: usize = @min(@as(usize, tok.end), line_end);
            if (s > at) try appendRunList(&self.line_runs, self.gpa, .{
                .text = text[at..s],
                .style = base,
            });
            if (e > s) try appendRunList(&self.line_runs, self.gpa, .{
                .text = text[s..e],
                .style = self.syntaxStyle(tok.kind),
            });
            at = @max(at, e);
            if (tok.end <= line_end) cursor.* += 1 else break;
        }
        if (at < line_end) try appendRunList(&self.line_runs, self.gpa, .{
            .text = text[at..line_end],
            .style = base,
        });
    }

    fn syntaxStyle(self: *Builder, kind: highlight.Kind) Style {
        var style: Style = .{ .bg = self.theme.code_bg };
        switch (kind) {
            .keyword => style.fg = self.theme.syn_keyword,
            .string, .regex => style.fg = self.theme.syn_string,
            .number, .constant => style.fg = self.theme.syn_number,
            .comment => {
                style.fg = self.theme.syn_comment;
                style.dim = true;
                style.italic = true;
            },
            .type_name => style.fg = self.theme.syn_type,
            .function => style.fg = self.theme.syn_function,
            .attribute => style.fg = self.theme.syn_type,
            .diff_add => {
                style.fg = self.theme.syn_add_fg;
                if (!Color.eql(self.theme.syn_add_bg, .default)) style.bg = self.theme.syn_add_bg;
            },
            .diff_del => {
                style.fg = self.theme.syn_del_fg;
                if (!Color.eql(self.theme.syn_del_bg, .default)) style.bg = self.theme.syn_del_bg;
            },
            .diff_hunk => {
                style.fg = self.theme.syn_function;
                style.bold = true;
            },
            .diff_meta => style.dim = true,
        }
        return style;
    }

    fn emitFixedRuns(
        self: *Builder,
        runs: []const Run,
        prefix: Prefix,
        bg: Color,
        limit_col: u16,
    ) Allocator.Error!void {
        try self.beginRow(prefix, bg);
        const content_start = prefix.width;
        self.cell_flat.clearRetainingCapacity();
        for (runs) |run| {
            var iter = vaxis.unicode.graphemeIterator(run.text);
            while (iter.next()) |g| {
                const text = run.text[g.start .. g.start + g.len];
                if (displayWidth(text) == 0) continue;
                try self.cell_flat.append(self.gpa, .{
                    .text = text,
                    .style = run.style,
                    .link = run.link,
                });
            }
        }
        const items = self.cell_flat.items;
        var start: usize = 0;
        while (start < items.len) {
            var col = content_start;
            var end = start;
            var last_space: ?usize = null;
            while (end < items.len) {
                const glyph = items[end];
                const w = displayWidth(glyph.text);
                if (col + w > limit_col and col > content_start) break;
                col +|= w;
                end += 1;
                if (glyph.text.len == 1 and
                    (glyph.text[0] == ' ' or glyph.text[0] == '\t'))
                {
                    last_space = end;
                }
            }
            if (end < items.len) {
                if (last_space) |space_end| {
                    if (space_end > start) end = space_end;
                }
            }
            if (end == start) end = @min(start + 1, items.len);
            try self.appendCodeRow(items, start, end);
            start = end;
            if (start < items.len) {
                try self.finishRow(false);
                try self.beginRow(prefix, bg);
            }
        }
        try self.finishRow(false);
    }

    fn appendCodeRow(
        self: *Builder,
        items: []const WorkSpan,
        start: usize,
        end: usize,
    ) Allocator.Error!void {
        var i = start;
        while (i < end) {
            const first = items[i];
            var width = displayWidth(first.text);
            var len = first.text.len;
            var j = i + 1;
            while (j < end) : (j += 1) {
                const next = items[j];
                if (!next.style.eql(first.style) or next.link != first.link or
                    next.text.ptr != first.text.ptr + len) break;
                len += next.text.len;
                width +|= displayWidth(next.text);
            }
            try self.rowAppendSized(first.text.ptr[0..len], width, first.style, first.link, true);
            i = j;
        }
    }

    // ---- tables ----

    fn emitTable(self: *Builder, table: document.Table, ctx: BlockCtx) Allocator.Error!void {
        const ncols = table.header.len;
        if (ncols == 0) return;
        const avail: u16 =
            if (self.measure > ctx.prefix.width) self.measure - ctx.prefix.width else 1;
        const overhead: u32 = @as(u32, @intCast(ncols)) * 2 + @as(u32, @intCast(ncols - 1));
        const budget: u32 = if (avail > overhead) avail - overhead else @as(u32, @intCast(ncols));

        const natural = try self.arena.alloc(u16, ncols);
        @memset(natural, 3);
        try self.measureRowNatural(table.header, natural, true);
        for (table.rows) |row| try self.measureRowNatural(row, natural, false);

        var widths = try self.arena.alloc(u16, ncols);
        var total: u32 = 0;
        for (natural, 0..) |w, c| {
            widths[c] = @max(1, w);
            total += widths[c];
        }
        if (total > budget) {
            @memset(widths, 1);
            var remaining: u32 = if (budget > @as(u32, @intCast(ncols)))
                budget - @as(u32, @intCast(ncols))
            else
                0;
            while (remaining > 0) : (remaining -= 1) {
                var chosen: ?usize = null;
                for (natural, 0..) |nat, c| {
                    if (widths[c] >= nat) continue;
                    if (chosen == null or
                        @as(u64, nat) * widths[chosen.?] >
                            @as(u64, natural[chosen.?]) * widths[c])
                    {
                        chosen = c;
                    }
                }
                const index = chosen orelse break;
                widths[index] += 1;
            }
        }

        try self.emitTableRow(table.header, widths, table.alignment, ctx, true, false);
        try self.emitTableSeparator(widths, ctx);
        for (table.rows, 0..) |row, idx| {
            try self.emitTableRow(row, widths, table.alignment, ctx, false, idx % 2 == 1);
        }
    }

    fn measureRowNatural(
        self: *Builder,
        cells: []const document.Cell,
        natural: []u16,
        is_header: bool,
    ) Allocator.Error!void {
        const base: Style = if (is_header) .{ .bold = true } else .{};
        for (cells, 0..) |cell, c| {
            if (c >= natural.len) break;
            self.cell_runs.clearRetainingCapacity();
            try self.flattenRuns(cell, base, &self.cell_runs);
            var w: u32 = 0;
            for (self.cell_runs.items) |run| w += displayWidth(run.text);
            natural[c] = @max(natural[c], @min(@as(u16, @intCast(@min(w, 1000))), 80));
        }
    }

    fn emitTableRow(
        self: *Builder,
        cells: []const document.Cell,
        widths: []const u16,
        aligns: []const document.Align,
        ctx: BlockCtx,
        is_header: bool,
        is_alt: bool,
    ) Allocator.Error!void {
        const ncols = widths.len;
        var total_height: usize = 1;
        self.freeCellLines();
        const base: Style = if (is_header) .{ .bold = true } else .{};
        for (0..ncols) |c| {
            const inlines: document.Cell = if (c < cells.len) cells[c] else &.{};
            self.cell_runs.clearRetainingCapacity();
            try self.flattenRuns(inlines, base, &self.cell_runs);
            const lines = try self.wrapCellRuns(self.cell_runs.items, widths[c]);
            try self.cell_lines.append(self.gpa, lines);
            total_height = @max(total_height, lines.len);
        }
        const row_bg: Color = if (is_header and !Color.eql(self.theme.table_header_bg, .default))
            self.theme.table_header_bg
        else if (is_alt and !Color.eql(self.theme.table_alt_bg, .default))
            self.theme.table_alt_bg
        else
            ctx.bg;

        for (0..total_height) |line_idx| {
            try self.beginRow(ctx.prefix, row_bg);
            for (0..ncols) |c| {
                const line = self.cell_lines.items[c];
                const spans: []const WorkSpan = if (line_idx < line.len) line[line_idx] else &.{};
                var content_w: u16 = 0;
                for (spans) |sp| content_w += displayWidth(sp.text);
                try self.rowAppendSpaces(1);
                const width = widths[c];
                const pad_total: u16 = if (width > content_w) width - content_w else 0;
                var left_pad: u16 = 0;
                var right_pad: u16 = pad_total;
                const alignment: document.Align = if (c < aligns.len) aligns[c] else .none;
                switch (alignment) {
                    .center => {
                        left_pad = pad_total / 2;
                        right_pad = pad_total - left_pad;
                    },
                    .right => {
                        left_pad = pad_total;
                        right_pad = 0;
                    },
                    else => {},
                }
                try self.rowAppendSpaces(left_pad);
                for (spans) |sp| try self.rowAppend(sp.text, sp.style, sp.link, true);
                try self.rowAppendSpaces(right_pad);
                try self.rowAppendSpaces(1);
                if (c + 1 < ncols) {
                    try self.rowAppend("│", .{ .fg = self.theme.border }, no_link, false);
                }
            }
            try self.finishRow(false);
        }
        self.freeCellLines();
    }

    fn emitTableSeparator(self: *Builder, widths: []const u16, ctx: BlockCtx) Allocator.Error!void {
        try self.beginRow(ctx.prefix, ctx.bg);
        for (widths, 0..) |width, c| {
            const n = @as(u16, width) + 2;
            try self.rowAppendSized(
                try self.ruleGlyphs(n),
                n,
                .{ .fg = self.theme.border },
                no_link,
                false,
            );
            if (c + 1 < widths.len) {
                try self.rowAppend("┼", .{ .fg = self.theme.border }, no_link, false);
            }
        }
        try self.finishRow(false);
    }

    fn wrapCellRuns(
        self: *Builder,
        runs: []const Run,
        width: u16,
    ) Allocator.Error![]const []const WorkSpan {
        const cell_width: u16 = @max(width, 1);
        self.cell_flat.clearRetainingCapacity();
        self.cell_breaks.clearRetainingCapacity();
        self.word_frags.clearRetainingCapacity();
        self.space_frags.clearRetainingCapacity();
        try self.cell_breaks.append(self.gpa, 0);
        var col: u16 = 0;
        var has_content = false;

        for (runs) |run| {
            const text = run.text;
            var i: usize = 0;
            while (i < text.len) {
                const c = text[i];
                if (c == ' ' or c == '\t') {
                    try self.cellFlushWord(cell_width, &col, &has_content);
                    var j = i + 1;
                    while (j < text.len and (text[j] == ' ' or text[j] == '\t')) : (j += 1) {}
                    try appendRunList(&self.space_frags, self.gpa, .{
                        .text = text[i..j],
                        .style = run.style,
                        .link = run.link,
                    });
                    i = j;
                } else {
                    var j = i + 1;
                    while (j < text.len and text[j] != ' ' and text[j] != '\t') : (j += 1) {}
                    try appendRunList(&self.word_frags, self.gpa, .{
                        .text = text[i..j],
                        .style = run.style,
                        .link = run.link,
                    });
                    i = j;
                }
            }
        }
        try self.cellFlushWord(cell_width, &col, &has_content);
        self.space_frags.clearRetainingCapacity();

        const nlines = self.cell_breaks.items.len;
        const lines = try self.gpa.alloc([]const WorkSpan, nlines);
        var built: usize = 0;
        errdefer {
            for (lines[0..built]) |line| self.gpa.free(line);
            self.gpa.free(lines);
        }
        for (0..nlines) |li| {
            const start_idx = self.cell_breaks.items[li];
            const end_idx =
                if (li + 1 < nlines) self.cell_breaks.items[li + 1] else self.cell_flat.items.len;
            lines[li] = try self.gpa.dupe(WorkSpan, self.cell_flat.items[start_idx..end_idx]);
            built = li + 1;
        }
        return lines;
    }

    fn cellAppend(self: *Builder, text: []const u8, style: Style, link: u32) Allocator.Error!void {
        if (text.len == 0) return;
        const line_start = self.cell_breaks.items[self.cell_breaks.items.len - 1];
        if (self.cell_flat.items.len > line_start) {
            const last = &self.cell_flat.items[self.cell_flat.items.len - 1];
            if (last.link == link and last.style.eql(style) and
                last.text.ptr + last.text.len == text.ptr)
            {
                const new_len = last.text.len + text.len;
                last.text = last.text.ptr[0..new_len];
                return;
            }
        }
        try self.cell_flat.append(self.gpa, .{ .text = text, .style = style, .link = link });
    }

    fn cellNewLine(self: *Builder) Allocator.Error!void {
        try self.cell_breaks.append(self.gpa, self.cell_flat.items.len);
    }

    fn cellFlushWord(
        self: *Builder,
        width: u16,
        col: *u16,
        has_content: *bool,
    ) Allocator.Error!void {
        if (self.word_frags.items.len == 0) return;
        var word_w: u32 = 0;
        for (self.word_frags.items) |frag| word_w += displayWidth(frag.text);
        var space_w: u32 = 0;
        for (self.space_frags.items) |frag| space_w += displayWidth(frag.text);
        if (has_content.* and @as(u32, col.*) + space_w + word_w > width) {
            try self.cellNewLine();
            col.* = 0;
            has_content.* = false;
        }
        if (has_content.*) {
            for (self.space_frags.items) |frag| {
                try self.cellAppend(frag.text, frag.style, frag.link);
            }
            col.* +|= @intCast(space_w);
        }
        self.space_frags.clearRetainingCapacity();
        if (word_w > width) {
            if (has_content.*) {
                try self.cellNewLine();
                col.* = 0;
                has_content.* = false;
            }
            for (self.word_frags.items) |frag| {
                var iter = vaxis.unicode.graphemeIterator(frag.text);
                while (iter.next()) |g| {
                    const gtext = frag.text[g.start .. g.start + g.len];
                    const w = displayWidth(gtext);
                    if (w == 0) continue;
                    if (col.* + w > width and has_content.*) {
                        try self.cellNewLine();
                        col.* = 0;
                        has_content.* = false;
                    }
                    try self.cellAppend(gtext, frag.style, frag.link);
                    col.* +|= w;
                    has_content.* = true;
                }
            }
        } else {
            for (self.word_frags.items) |frag| {
                try self.cellAppend(frag.text, frag.style, frag.link);
            }
            col.* +|= @intCast(word_w);
            has_content.* = true;
        }
        self.word_frags.clearRetainingCapacity();
    }

    // ---- footnotes ----

    fn emitBottomPadding(self: *Builder) Allocator.Error!void {
        for (0..bottom_padding) |_| {
            try self.beginRow(.{}, .default);
            try self.finishRow(true);
        }
    }

    fn emitFootnotes(self: *Builder) Allocator.Error!void {
        var any = false;
        for (self.doc.footnotes) |note| {
            if (note.referenced) {
                any = true;
                break;
            }
        }
        if (!any) return;
        const top: BlockCtx = .{};
        try self.space(top);
        try self.emitHeading(.{
            .level = 2,
            .id = "footnotes",
            .text = "Footnotes",
            .inlines = &.{.{ .text = "Footnotes" }},
        }, top);

        var number_width: u8 = 1;
        for (self.doc.footnotes, 0..) |note, idx| {
            if (note.referenced) number_width = @max(number_width, digits(@intCast(idx + 1)));
        }
        var first = true;
        for (self.doc.footnotes, 0..) |note, idx| {
            if (!note.referenced) continue;
            if (!first) try self.space(top);
            first = false;
            const anchor_id = try self.arena.print("fn-{s}", .{note.id});
            const row: u32 = @intCast(self.rows.items.len);
            try self.anchors.append(self.gpa, .{ .id = anchor_id, .row = row });
            const num = idx + 1;
            const num_text = try self.arena.print("{d}", .{num});
            const num_len: u8 = @intCast(num_text.len);
            const pad: u8 = if (number_width > num_len) number_width - num_len else 0;
            const marker_text = try self.arena.print("[{s}{s}] ", .{ spaces(pad), num_text });
            const marker_prefix = top.prefix.add(marker_text, .{ .fg = self.theme.accent });
            const cont_prefix = top.prefix.addSpaces(@intCast(displayWidth(marker_text)));
            const note_ctx: BlockCtx = .{ .prefix = cont_prefix };
            var handled = false;
            if (note.blocks.len > 0 and note.blocks[0] == .paragraph) {
                try self.emitParagraph(
                    note.blocks[0].paragraph,
                    .{},
                    .default,
                    marker_prefix,
                    cont_prefix,
                    false,
                );
                handled = true;
            } else {
                try self.beginRow(marker_prefix, .default);
                try self.finishRow(false);
            }
            const rest = if (handled) note.blocks[1..] else note.blocks;
            try self.emitBlocks(rest, note_ctx, true);
        }
    }
};

fn appendPieceRun(out: *std.ArrayList(Piece), allocator: Allocator, run: Run) Allocator.Error!void {
    if (run.text.len == 0) return;
    if (out.items.len > 0) {
        const last = &out.items[out.items.len - 1];
        if (last.* == .run) {
            const prev = last.run;
            if (prev.link == run.link and prev.style.eql(run.style) and
                prev.text.ptr + prev.text.len == run.text.ptr)
            {
                last.run.text = prev.text.ptr[0 .. prev.text.len + run.text.len];
                return;
            }
        }
    }
    try out.append(allocator, .{ .run = run });
}

fn appendRunList(out: *std.ArrayList(Run), allocator: Allocator, run: Run) Allocator.Error!void {
    if (run.text.len == 0) return;
    if (out.items.len > 0) {
        const last = &out.items[out.items.len - 1];
        if (last.link == run.link and last.style.eql(run.style) and
            last.text.ptr + last.text.len == run.text.ptr)
        {
            const new_len = last.text.len + run.text.len;
            last.text = last.text.ptr[0..new_len];
            return;
        }
    }
    try out.append(allocator, run);
}

const Flow = struct {
    b: *Builder,
    first_prefix: Prefix,
    cont_prefix: Prefix,
    bg: Color,
    first_line: bool = true,

    fn currentPrefix(self: *Flow) Prefix {
        return if (self.first_line) self.first_prefix else self.cont_prefix;
    }

    fn ensureRow(self: *Flow) Allocator.Error!void {
        if (self.b.row_open) return;
        try self.b.beginRow(self.currentPrefix(), self.bg);
    }

    fn endRow(self: *Flow) Allocator.Error!void {
        if (!self.b.row_open) return;
        try self.b.finishRow(false);
        self.first_line = false;
    }

    fn nextRow(self: *Flow) Allocator.Error!void {
        if (self.b.row_open) try self.endRow();
        try self.ensureRow();
    }

    fn feedRun(self: *Flow, run: Run) Allocator.Error!void {
        const text = run.text;
        var i: usize = 0;
        while (i < text.len) {
            const c = text[i];
            if (c == ' ' or c == '\t') {
                try self.flushWord();
                var j = i + 1;
                while (j < text.len and (text[j] == ' ' or text[j] == '\t')) : (j += 1) {}
                try appendRunList(&self.b.space_frags, self.b.gpa, .{
                    .text = text[i..j],
                    .style = run.style,
                    .link = run.link,
                });
                i = j;
            } else {
                var j = i + 1;
                while (j < text.len and text[j] != ' ' and text[j] != '\t') : (j += 1) {}
                try appendRunList(&self.b.word_frags, self.b.gpa, .{
                    .text = text[i..j],
                    .style = run.style,
                    .link = run.link,
                });
                i = j;
            }
        }
    }

    fn flushWord(self: *Flow) Allocator.Error!void {
        const b = self.b;
        if (b.word_frags.items.len == 0) return;
        var word_w: u32 = 0;
        for (b.word_frags.items) |frag| word_w += displayWidth(frag.text);
        var space_w: u32 = 0;
        for (b.space_frags.items) |frag| space_w += displayWidth(frag.text);

        try self.ensureRow();
        const prefix_w = self.currentPrefix().width;
        const capacity: u32 = b.measure;
        if (b.row_col > prefix_w) {
            if (@as(u32, b.row_col) + space_w + word_w > capacity) {
                try self.nextRow();
            } else {
                for (b.space_frags.items) |frag| {
                    try b.rowAppend(frag.text, frag.style, frag.link, true);
                }
            }
        }
        b.space_frags.clearRetainingCapacity();
        const now_prefix_w = self.currentPrefix().width;
        const fresh_capacity: u32 = if (b.measure > now_prefix_w) b.measure - now_prefix_w else 1;
        if (word_w > fresh_capacity) {
            if (b.row_col > now_prefix_w) try self.nextRow();
            try self.emitWordBroken();
        } else {
            for (b.word_frags.items) |frag| {
                try b.rowAppend(frag.text, frag.style, frag.link, true);
            }
        }
        b.word_frags.clearRetainingCapacity();
    }

    fn emitWordBroken(self: *Flow) Allocator.Error!void {
        const b = self.b;
        var col = b.row_col;
        for (b.word_frags.items) |frag| {
            var iter = vaxis.unicode.graphemeIterator(frag.text);
            var seg_start: usize = 0;
            while (iter.next()) |g| {
                const gtext = frag.text[g.start .. g.start + g.len];
                const w = displayWidth(gtext);
                if (w == 0) continue;
                const prefix_w = self.currentPrefix().width;
                if (col + w > b.measure and col > prefix_w) {
                    if (g.start > seg_start) {
                        try b.rowAppend(frag.text[seg_start..g.start], frag.style, frag.link, true);
                    }
                    try self.nextRow();
                    seg_start = g.start;
                    col = b.row_col;
                }
                col +|= w;
            }
            if (seg_start < frag.text.len) {
                try b.rowAppend(frag.text[seg_start..], frag.style, frag.link, true);
            }
            col = b.row_col;
        }
        b.word_frags.clearRetainingCapacity();
    }
};

pub fn compute(gpa: Allocator, doc: *const Document, opts: Options) Allocator.Error!Layout {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();
    var b: Builder = .init(gpa, alloc, doc, opts);
    defer b.deinit();

    try b.styles.append(gpa, .{});
    try b.emitBlocks(doc.blocks, .{}, true);
    try b.emitFootnotes();
    try b.emitBottomPadding();

    const styles = try alloc.dupe(Style, b.styles.items);
    const rows = try alloc.dupe(Row, b.rows.items);
    const images = try alloc.dupe(PlacedImage, b.images.items);
    const links = try alloc.dupe(PlacedLink, b.links.items);
    const headings = try alloc.dupe(HeadingEntry, b.headings.items);
    const anchors = try alloc.dupe(Anchor, b.anchors.items);
    return .{
        .arena = arena,
        .rows = rows,
        .images = images,
        .links = links,
        .headings = headings,
        .problems = try alloc.dupe(PlacedProblem, b.problems.items),
        .anchors = anchors,
        .styles = styles,
        .width = opts.width,
        .measure = b.measure,
        .margin_x = if (opts.width > b.measure) (opts.width - b.measure) / 2 else 0,
    };
}

test "layout produces wrapped rows, headings, and links" {
    const theme: Theme = .fromProbe(.{});
    const src =
        \\# Title
        \\
        \\A paragraph with [a link](https://example.com) and some more words that wrap.
    ;
    var doc = try ParserMod.parse(testing.allocator, src, "/tmp/t.md", "/tmp");
    defer doc.deinit();
    var layout = try compute(testing.allocator, &doc, .{
        .width = 20,
        .theme = &theme,
        .measure = 20,
    });
    defer layout.deinit();
    try testing.expect(layout.rows.len > 0);
    try testing.expectEqual(@as(usize, 1), layout.headings.len);
    try testing.expectEqualStrings("title", layout.anchors[0].id);
    try testing.expect(layout.links.len >= 1);
    try testing.expectEqual(@as(u32, 0), layout.links[0].link);
}

test "H2 stays with its text, but plain output and thematic breaks keep their rules" {
    const src = "Intro\n\n## Heading\n\nText\n\n---\n\n## List\n\n- Item";
    var doc = try ParserMod.parse(testing.allocator, src, "test.md", ".");
    defer doc.deinit();
    var layout = try compute(testing.allocator, &doc, .{ .width = 40, .theme = &.{} });
    defer layout.deinit();
    try testing.expectEqualStrings("", layout.rows[1].plain);
    try testing.expectEqualStrings("Heading", layout.rows[2].plain);
    try testing.expectEqualStrings("Text", layout.rows[3].plain);
    try testing.expectStringStartsWith(layout.rows[5].spans[0].text, "──");
    try testing.expectEqualStrings("Item", layout.rows[layout.headings[1].end_row].plain);
    var plain = try compute(testing.allocator, &doc, .{
        .width = 40,
        .theme = &.{},
        .plain = true,
    });
    defer plain.deinit();
    try testing.expectStringStartsWith(plain.rows[3].spans[0].text, "──");
}

test "wrapped headings keep the same section on reflow and padding cannot cause scroll" {
    const src = "Intro\n\n## A heading that spans two rows\n\nBody\n\n## Other\n\nText";
    var doc = try ParserMod.parse(testing.allocator, src, "test.md", ".");
    defer doc.deinit();
    var narrow = try compute(testing.allocator, &doc, .{ .width = 20, .theme = &.{} });
    defer narrow.deinit();
    var wide = try compute(testing.allocator, &doc, .{ .width = 80, .theme = &.{} });
    defer wide.deinit();
    const first = narrow.headings[0];
    try testing.expectEqual(first.row + 2, first.end_row);
    try testing.expectEqual(null, narrow.headingAt(first.row - 1));
    try testing.expectEqual(@as(?u32, 0), narrow.headingAt(first.row));
    for (narrow.headings, wide.headings) |a, b| {
        try testing.expectEqual(b.row, narrow.reflowRow(&wide, a.row));
    }
    const content: u16 = @intCast(narrow.rows.len - bottom_padding);
    for (1..content) |row| {
        const top: u32 = @intCast(row);
        const mapped = narrow.reflowRow(&wide, top);
        try testing.expectEqual(narrow.headingAt(top), wide.headingAt(mapped));
    }
    try testing.expectEqual(0, narrow.maxScroll(content));
    try testing.expectEqual(0, narrow.maxScroll(content + 1));
    try testing.expectEqual(3, narrow.maxScroll(content - 1));
    try testing.expectEqual(content - 1, narrow.maxScroll(1));
}

test "diagram jumps follow rendered blocks after wrapping and cycle on a single page" {
    const src =
        \\A sentence that wraps in the narrow pane.
        \\
        \\```mermaid
        \\first invalid diagram
        \\```
        \\
        \\> ```mermaid
        \\> second invalid diagram
        \\> ```
    ;
    var doc = try ParserMod.parse(testing.allocator, src, "test.md", ".");
    defer doc.deinit();
    var first_row: u32 = 0;
    for ([_]u16{ 80, 24 }) |width| {
        var layout = try compute(testing.allocator, &doc, .{ .width = width, .theme = &.{} });
        defer layout.deinit();
        try testing.expectEqual(0, layout.maxScroll(40));
        try testing.expectEqual(2, layout.problems.len);
        const first = layout.problems[0];
        const second = layout.problems[1];
        try testing.expect(first.row > first_row);
        first_row = first.row;
        try testing.expectEqual(3, first.line);
        try testing.expectEqual(7, second.line);
        try testing.expectStringStartsWith(layout.rows[first.row + 1].plain, "first");
        try testing.expectStringStartsWith(layout.rows[second.row + 1].plain, "second");
        try testing.expectEqual(@as(?u32, 0), layout.nextProblem(0, null));
        try testing.expectEqual(@as(?u32, 1), layout.nextProblem(0, 0));
        try testing.expectEqual(@as(?u32, 0), layout.nextProblem(0, 1));
        try testing.expectEqual(@as(?u32, 1), layout.nextProblem(first.row + 1, null));
        try testing.expectEqual(@as(?u32, 0), layout.nextProblem(second.row + 1, null));
    }
}

test "h1 renders as a band and the document ends with padding" {
    const theme: Theme = .fromProbe(.{
        .fg = .{ 230, 230, 230 },
        .bg = .{ 20, 20, 30 },
        .palette = @splat(null),
    });
    const src = "# Title\n\nBody";
    var doc = try ParserMod.parse(testing.allocator, src, "/tmp/t.md", "/tmp");
    defer doc.deinit();
    var layout = try compute(testing.allocator, &doc, .{
        .width = 32,
        .theme = &theme,
        .measure = 32,
    });
    defer layout.deinit();
    try testing.expectEqualStrings("Title", layout.rows[0].plain);
    try testing.expect(mem.find(u8, layout.rows[0].spans[0].text, "▌") != null);
    const title_style = layout.styles[layout.rows[0].spans[1].style];
    try testing.expect(theme.title_bg.eql(title_style.bg));
    try testing.expectEqualStrings("", layout.rows[layout.rows.len - 1].plain);
    try testing.expectEqualStrings("", layout.rows[layout.rows.len - 2].plain);
}

test "scaled h1 reserves a second row only when it fits" {
    const theme: Theme = .fromProbe(.{});
    const src = "# Title\n\nBody";
    var doc = try ParserMod.parse(testing.allocator, src, "/tmp/t.md", "/tmp");
    defer doc.deinit();
    var layout = try compute(testing.allocator, &doc, .{
        .width = 40,
        .theme = &theme,
        .measure = 40,
        .scaled_h1 = true,
    });
    defer layout.deinit();
    try testing.expectEqual(@as(u3, 2), layout.rows[0].scale);
    try testing.expectEqualStrings("Title", layout.rows[0].plain);
    try testing.expectEqualStrings("", layout.rows[1].plain);
    var narrow = try compute(testing.allocator, &doc, .{
        .width = 8,
        .theme = &theme,
        .measure = 8,
        .scaled_h1 = true,
    });
    defer narrow.deinit();
    try testing.expectEqual(@as(u3, 1), narrow.rows[0].scale);
}

test "layout renders table, code, quote, and list rows" {
    const theme: Theme = .fromProbe(.{});
    const src =
        \\> quoted
        \\
        \\- one
        \\- two
        \\
        \\```zig
        \\const x = 1;
        \\```
        \\
        \\| a | b |
        \\|---|---|
        \\| 1 | 2 |
    ;
    var doc = try ParserMod.parse(testing.allocator, src, "/tmp/t.md", "/tmp");
    defer doc.deinit();
    var layout = try compute(testing.allocator, &doc, .{
        .width = 60,
        .theme = &theme,
        .measure = 60,
    });
    defer layout.deinit();
    var has_quote = false;
    var has_code = false;
    var has_table = false;
    for (layout.rows) |row| {
        if (mem.find(u8, row.plain, "quoted") != null) has_quote = true;
        if (mem.find(u8, row.plain, "const x = 1;") != null) has_code = true;
        const has_a = mem.find(u8, row.plain, "a") != null;
        const has_b = mem.find(u8, row.plain, "b") != null;
        if (has_a and has_b) has_table = true;
    }
    try testing.expect(has_quote and has_code and has_table);
}

test "linked images reserve figure rows and stay clickable" {
    const theme: Theme = .fromProbe(.{});
    const src =
        \\[![logo](logo.png)](https://example.com)
    ;
    var doc = try ParserMod.parse(testing.allocator, src, "/tmp/img.md", "/tmp");
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 1), doc.images.len);
    doc.images[0].dims = .{ .width = 160, .height = 80 };
    var layout = try compute(testing.allocator, &doc, .{
        .width = 80,
        .theme = &theme,
        .measure = 80,
    });
    defer layout.deinit();
    try testing.expectEqual(@as(usize, 1), layout.images.len);
    const fig = layout.images[0];
    try testing.expect(fig.link != no_link);
    try testing.expect(fig.rows >= 1 and fig.cols >= 1);
    try testing.expect(layout.rows.len >= fig.rows);
    const link = doc.links[fig.link];
    try testing.expectEqualStrings("https://example.com", link.target.external);
    try testing.expect(layout.links.len >= 1);
    try testing.expectEqual(fig.row, layout.links[0].row);
}

test "image view includes cropped figures but excludes the rows just off screen" {
    var images = [_]PlacedImage{
        .{ .image = 1, .row = 5, .rows = 3, .cols = 4, .x = 0, .alt = "wide" },
        .{ .image = 2, .row = 9, .rows = 9, .cols = 3, .x = 0, .alt = "tall" },
    };
    var layout: Layout = .{ .arena = .init(testing.allocator), .images = &images };
    defer layout.deinit();
    try testing.expectEqual(0, layout.visibleImages(0, 5).len);
    try testing.expectEqual(2, layout.visibleImages(7, 3).len);
    try testing.expectEqual(0, layout.visibleImages(8, 1).len);
    try testing.expectEqual(2, layout.visibleImages(17, 1)[0].image);
    try testing.expectEqual(0, layout.visibleImages(18, 1).len);
}

test "mermaid diagrams lay out as images and fall back to source" {
    const theme: Theme = .fromProbe(.{});
    const src =
        \\```mermaid
        \\flowchart LR
        \\  A --> B
        \\```
    ;
    var doc = try ParserMod.parse(testing.allocator, src, "/tmp/mermaid.md", "/tmp");
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 1), doc.images.len);
    try testing.expect(doc.blocks[0].code.diagram != null);
    doc.images[0].dims = .{ .width = 320, .height = 160 };
    var layout = try compute(testing.allocator, &doc, .{
        .width = 80,
        .theme = &theme,
        .measure = 80,
    });
    defer layout.deinit();
    try testing.expectEqual(@as(usize, 1), layout.images.len);
    var fallback = try compute(testing.allocator, &doc, .{
        .width = 80,
        .theme = &theme,
        .measure = 80,
        .images = false,
    });
    defer fallback.deinit();
    var has_source = false;
    for (fallback.rows) |row| {
        if (mem.find(u8, row.plain, "flowchart LR") != null) has_source = true;
    }
    try testing.expect(has_source);
}

test "anchors resolve headings, normalized fragments, and footnotes" {
    const theme: Theme = .fromProbe(.{});
    const src =
        \\# Getting Started
        \\
        \\Body[^a].
        \\
        \\[^a]: Note.
    ;
    var doc = try ParserMod.parse(testing.allocator, src, "/tmp/a.md", "/tmp");
    defer doc.deinit();
    var layout = try compute(testing.allocator, &doc, .{
        .width = 60,
        .theme = &theme,
        .measure = 60,
    });
    defer layout.deinit();
    try testing.expect(layout.findAnchor("getting-started") != null);
    try testing.expect(layout.findAnchor("Getting Started") != null);
    try testing.expect(layout.findAnchor("fn-a") != null);
    try testing.expectEqual(@as(?u32, null), layout.findAnchor("missing"));
}

test "image alignment follows html style" {
    const theme: Theme = .fromProbe(.{});
    const src =
        \\![markdown](left.png)
        \\
        \\<p><img src="default.png" alt="default"></p>
        \\
        \\<p align="center"><img src="center.png" alt="center"></p>
        \\
        \\<p style="text-align: right"><img src="right.png" alt="right"></p>
    ;
    var doc = try ParserMod.parse(testing.allocator, src, "/tmp/align.md", "/tmp");
    defer doc.deinit();
    for (doc.images) |*image| image.dims = .{ .width = 160, .height = 80 };
    var layout = try compute(testing.allocator, &doc, .{
        .width = 60,
        .theme = &theme,
        .measure = 60,
    });
    defer layout.deinit();
    try testing.expectEqual(@as(usize, 4), layout.images.len);
    try testing.expectEqual(@as(u16, 0), layout.images[0].x);
    try testing.expectEqual(@as(u16, 0), layout.images[1].x);
    try testing.expectEqual(@as(u16, 20), layout.images[2].x);
    try testing.expectEqual(@as(u16, 40), layout.images[3].x);
}
test "remote placeholders show loading and failed states" {
    const theme: Theme = .fromProbe(.{});
    const url = "https://example.com/a.png";
    var cache: remote.Cache = .init(testing.allocator);
    defer cache.deinit();
    try testing.expect(cache.request(url));
    const src = "![remote](https://example.com/a.png)\n";
    var doc = try ParserMod.parse(testing.allocator, src, "/tmp/remote.md", "/tmp");
    defer doc.deinit();
    var layout = try compute(testing.allocator, &doc, .{
        .width = 60,
        .measure = 60,
        .theme = &theme,
        .remote = &cache,
    });
    defer layout.deinit();
    var found_loading = false;
    for (layout.rows) |row| {
        if (mem.find(u8, row.plain, "[image: remote · loading]") != null) found_loading = true;
    }
    try testing.expect(found_loading);
    cache.fail(url);
    var failed_layout = try compute(testing.allocator, &doc, .{
        .width = 60,
        .measure = 60,
        .theme = &theme,
        .remote = &cache,
    });
    defer failed_layout.deinit();
    var found_failed = false;
    for (failed_layout.rows) |row| {
        if (mem.find(u8, row.plain, "[image: remote · failed]") != null) found_failed = true;
    }
    try testing.expect(found_failed);
}
test "long words, code lines, and table cells stay within the measure" {
    const theme: Theme = .fromProbe(.{});
    const src =
        \\A verylongunbreakablewordthatmustwraponsmallterminals.
        \\
        \\```sh
        \\nix build github:planetscale/kiba#libkiba # libkiba.{a,so}, include/kiba.h
        \\```
        \\
        \\| Target | Command | Output |
        \\| --- | --- | --- |
        \\| C library | zig build capi-shared -Doptimize=fast | zig-out/lib/libkiba.{a,so} |
    ;
    var doc = try ParserMod.parse(testing.allocator, src, "/tmp/small.md", "/tmp");
    defer doc.deinit();
    var layout = try compute(testing.allocator, &doc, .{
        .width = 40,
        .measure = 32,
        .theme = &theme,
    });
    defer layout.deinit();
    for (layout.rows) |row| {
        var width: u32 = 0;
        for (row.spans) |span| width += span.width;
        try testing.expect(width <= layout.measure);
    }
}
