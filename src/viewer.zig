//! Interactive terminal viewer: rendering, scrolling, search, outline,
//! links, history, live reload, and image placement.

const std = @import("std");
const ascii = std.ascii;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;
const builtin = @import("builtin");

const compress = @import("compress");
const stdx = @import("stdx");
const stdio = stdx.stdio;
const vaxis = @import("vaxis");
const Color = vaxis.Color;
const Key = vaxis.Key;
const Mouse = vaxis.Mouse;
const Segment = vaxis.Segment;
const Style = vaxis.Style;
const Tty = vaxis.Tty;
const Window = vaxis.Window;
const Winsize = vaxis.Winsize;

const document = @import("document.zig");
const Document = document.Document;
const Imaging = @import("imaging.zig");
const layout_mod = @import("layout.zig");
const Layout = layout_mod.Layout;
const no_link = layout_mod.no_link;
const no_plain = layout_mod.no_plain;
const PlacedImage = layout_mod.PlacedImage;
const PlacedLink = layout_mod.PlacedLink;
const Span = layout_mod.Span;
const Parser = @import("parser.zig");
const remote = @import("remote.zig");
const status = @import("status.zig");
const theme_mod = @import("theme.zig");
const ProbeResult = theme_mod.ProbeResult;
const Theme = theme_mod.Theme;
const watch_mod = @import("watch.zig");

const max_source_bytes = 64 * 1024 * 1024;

const Event = union(enum) {
    key_press: Key,
    mouse: Mouse,
    mouse_leave,
    winsize: Winsize,
    color_report: Color.Report,
    color_scheme: Color.Scheme,
    focus_in,
    focus_out,
    tick,
    remote_done: RemoteDone,
    paste: []const u8,
    cap_kitty_graphics,
};

const RemoteDone = struct {
    slot: u8,
    id: u32,
};

const Loop = vaxis.Loop(Event);

const SelectionPoint = struct {
    row: u32,
    offset: u32,
};

const RowSelection = struct {
    start: u32,
    end: u32,
};

const remote_slots = 4;

const RemoteSlot = struct {
    future: ?Io.Future(remote.FetchOutcome) = null,
    url: []u8 = &.{},
    id: u32 = 0,
    started_ms: i64 = 0,
};

const RemoteWork = struct {
    gpa: Allocator,
    client: *std.http.Client,
    loop: *Loop,
    slot: u8,
    id: u32,
    url: []const u8,
};

fn remoteWorker(work: RemoteWork) remote.FetchOutcome {
    const outcome: remote.FetchOutcome = if (remote.fetch(work.gpa, work.client, work.url)) |bytes|
        .{ .bytes = bytes, .err = null }
    else |err|
        .{ .bytes = null, .err = err };
    work.loop.postEvent(.{ .remote_done = .{ .slot = work.slot, .id = work.id } }) catch |err|
        ignoreErr(err);
    return outcome;
}

// ast-grep-ignore: public-struct-field-default -- options bag
pub const Options = struct {
    path: []const u8,
    dir: []const u8,
    source: []u8,
    program: []const u8 = "skink",
    measure: ?u16 = null,
    images: bool = true,
    remote_images: bool = true,
    reload: bool = false,
    stats: bool = false,
    tty_buffer: []u8,
};

const Mode = enum { normal, find, help };

const ToastKind = enum { info, success, warning, failure };

const toast_max_width: u16 = 72;

const StatusText = struct {
    text: []const u8 = "",
    style: Style = .{},
};

const HelpEntry = struct { key: []const u8, desc: []const u8 };
const HelpGroup = struct { title: []const u8, entries: []const HelpEntry };

const help_groups = [_]HelpGroup{
    .{ .title = "Navigate", .entries = &.{
        .{ .key = "j / k", .desc = "scroll down / up" },
        .{ .key = "space / b", .desc = "page down / up" },
        .{ .key = "d / u", .desc = "half page down / up" },
        .{ .key = "g / G", .desc = "top / bottom" },
        .{ .key = "t", .desc = "toggle outline" },
        .{ .key = "? / q", .desc = "help / quit" },
    } },
    .{ .title = "Find", .entries = &.{
        .{ .key = "/ or f", .desc = "find in document" },
        .{ .key = "n / N", .desc = "next / previous match" },
        .{ .key = "Esc", .desc = "clear search or focus" },
    } },
    .{ .title = "Links", .entries = &.{
        .{ .key = "Tab", .desc = "cycle links" },
        .{ .key = "Enter", .desc = "follow selected link" },
        .{ .key = "H / L", .desc = "back / forward in history" },
    } },
    .{ .title = "View", .entries = &.{
        .{ .key = "drag", .desc = "copy selected text" },
        .{ .key = "paste", .desc = "paste into find" },
        .{ .key = "i", .desc = "toggle images" },
        .{ .key = "< > =", .desc = "column width" },
        .{ .key = "r", .desc = "reload document" },
    } },
};

fn helpColumnHeight(groups: []const HelpGroup) u16 {
    var rows: u16 = 0;
    for (groups, 0..) |group, i| {
        if (i > 0) rows += 1;
        rows += 1 + @as(u16, @intCast(group.entries.len));
    }
    return rows;
}

const Match = struct {
    row: u32,
    start: u32,
    end: u32,
};

const HistoryEntry = struct {
    path: []u8,
    scroll: u32,
};

const KittyAnimation = struct {
    stream: *Imaging.Animation,
    previous: []u8,
    phase: Phase = .planning,
    max_frames: u32,
    frames_sent: u32 = 1,
    total_ms: u64 = 0,
    changed_count: u32 = 1,
    elapsed_ms: u64 = 0,
    prev_start_ms: u64 = 0,
    next_target_index: u32 = 1,
    sample_all: bool = false,

    const Phase = enum { planning, sampling };
};

const PixelRect = struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,
};

const ImageEntry = struct {
    index: u32,
    decoded: ?Imaging.Decoded = null,
    failed: bool = false,
    kitty_id: u32 = 0,
    kitty_px_w: u16 = 0,
    kitty_px_h: u16 = 0,
    kitty_cols: u16 = 0,
    kitty_rows: u16 = 0,
    kitty_bg: [3]u8 = .{ 0, 0, 0 },
    kitty_animated: bool = false,
    kitty_running: bool = false,
    kitty_visible: bool = false,
    kitty_loops: u32 = 1,
    kitty_animation: ?KittyAnimation = null,
    half_pixels: ?[]u8 = null,
    half_cols: u16 = 0,
    half_rows: u16 = 0,
};

const TickCtx = struct {
    io: Io,
    loop: *Loop,
    running: *std.atomic.Value(bool),
    interval_ms: *std.atomic.Value(u32),
};

fn tickLoop(ctx: TickCtx) void {
    while (ctx.running.load(.acquire)) {
        const ms = @max(ctx.interval_ms.load(.acquire), 1);
        ctx.io.sleep(.fromMilliseconds(ms), .awake) catch break;
        if (!ctx.running.load(.acquire)) break;
        _ = ctx.loop.tryPostEvent(.tick) catch break;
    }
}

const Viewer = struct {
    gpa: Allocator,
    io: Io,
    env: *std.process.Environ.Map,
    tty: *Tty,
    vx: *vaxis.Vaxis,
    doc: Document,
    layout: Layout,
    theme: Theme,
    probe: ProbeResult,
    measure_override: ?u16,
    images_enabled: bool,
    remote_enabled: bool,
    reload_enabled: bool,
    remote_cache: remote.Cache,
    remote_proxy_arena: std.heap.ArenaAllocator,
    remote_http: ?*std.http.Client = null,
    remote_pending: std.ArrayList([]u8) = .empty,
    remote_slots: [remote_slots]RemoteSlot = .{ .{}, .{}, .{}, .{} },
    remote_next_id: u32 = 0,
    remote_dirty: bool = false,
    remote_progress_active: bool = false,
    selection_anchor: ?SelectionPoint = null,
    selection_focus: ?SelectionPoint = null,
    selection_dragging: bool = false,
    selection_moved: bool = false,
    pending_link: ?PlacedLink = null,
    width: u16,
    height: u16,
    cell_w: u16,
    cell_h: u16,
    pixel_w: u16 = 0,
    pixel_h: u16 = 0,
    scroll: u32 = 0,
    mode: Mode = .normal,
    query: std.ArrayList(u8) = .empty,
    matches: std.ArrayList(Match) = .empty,
    search_index: usize = 0,
    search_active: bool = false,
    find_anchor_row: u32 = 0,
    outline: bool = false,
    outline_focus: bool = false,
    outline_index: usize = 0,
    outline_top: usize = 0,
    sidebar_w: u16 = 0,
    hover_placed: ?PlacedLink = null,
    focus_placed: ?PlacedLink = null,
    back: std.ArrayList(HistoryEntry) = .empty,
    forward: std.ArrayList(HistoryEntry) = .empty,
    images: std.ArrayList(ImageEntry) = .empty,
    frame_arena: std.heap.ArenaAllocator,
    tick_interval: ?*std.atomic.Value(u32) = null,
    toast_kind: ToastKind = .info,
    toast_buf: [256]u8 = undefined,
    toast_len: usize = 0,
    toast_started_ms: i64 = 0,
    toast_until_ms: i64 = 0,
    toast_progress_cells: u16 = 0,
    mtime_ns: i96 = 0,
    ctime_ns: i96 = 0,
    file_size: u64 = 0,
    file_inode: Io.File.INode = 0,
    watcher: ?watch_mod.Watcher = null,
    from_stdin: bool = false,
    program: []const u8 = "skink",
    resume_reported: bool = false,
    stats: bool = false,
    init_parse_ns: i96 = 0,
    init_layout_ns: i96 = 0,
    theme_dirty: bool = false,
    draw_match_cursor: usize = 0,
    quit: bool = false,

    fn deinit(self: *Viewer) void {
        self.stopWatcher();
        self.clearImageCache();
        self.shutdownRemote();
        self.images.deinit(self.gpa);
        self.doc.deinit();
        self.layout.deinit();
        self.clearBack();
        self.clearForward();
        self.back.deinit(self.gpa);
        self.forward.deinit(self.gpa);
        self.query.deinit(self.gpa);
        self.matches.deinit(self.gpa);
        self.frame_arena.deinit();
        self.* = undefined;
    }

    fn bodyHeight(self: *const Viewer) u16 {
        return if (self.height > 1) self.height - 1 else 1;
    }

    fn outlineHeaderRows(self: *const Viewer) u16 {
        return if (self.bodyHeight() >= 4) 2 else 0;
    }

    fn outlineRows(self: *const Viewer) u16 {
        return self.bodyHeight() -| self.outlineHeaderRows();
    }

    fn sidebarWidth(self: *const Viewer) u16 {
        if (!self.outline) return 0;
        if (self.width >= 64) return std.math.clamp(self.width / 3, 20, 34);
        return self.width;
    }

    fn layoutWidth(self: *const Viewer) u16 {
        const sw = self.sidebarWidth();
        if (sw >= self.width) return self.width;
        return self.width - sw;
    }

    fn leaveOutlineFocus(self: *Viewer) void {
        self.outline_focus = false;
        if (self.outline and self.width < 64) self.outline = false;
    }

    fn maxScroll(self: *const Viewer) u32 {
        const body = self.bodyHeight();
        if (self.layout.rows.len > body) return @intCast(self.layout.rows.len - body);
        return 0;
    }

    fn clampScroll(self: *Viewer) void {
        self.scroll = @min(self.scroll, self.maxScroll());
    }

    fn scrollBy(self: *Viewer, delta: i64) void {
        const current: i64 = @intCast(self.scroll);
        const next = std.math.clamp(current + delta, 0, @as(i64, @intCast(self.maxScroll())));
        self.scroll = @intCast(next);
    }

    fn nowMs(self: *const Viewer) i64 {
        return @intCast(Io.Timestamp.now(self.io, .awake).toMilliseconds());
    }

    fn toast(self: *Viewer, kind: ToastKind, comptime format: []const u8, args: anytype) void {
        var w: Io.Writer = .fixed(&self.toast_buf);
        w.print(format, args) catch {
            self.toast_len = 0;
            return;
        };
        const duration_ms: i64 = switch (kind) {
            .info => 3500,
            .success => 2500,
            .warning => 7000,
            .failure => 7000,
        };
        const now = self.nowMs();
        self.toast_kind = kind;
        self.toast_len = w.buffered().len;
        self.toast_started_ms = now;
        self.toast_until_ms = now + duration_ms;
        self.toast_progress_cells = self.toastProgressCells(self.toastInnerWidth());
    }

    fn clearToast(self: *Viewer) void {
        self.toast_len = 0;
    }

    fn toastActive(self: *const Viewer) bool {
        return self.toast_len > 0 and self.nowMs() <= self.toast_until_ms;
    }

    fn toastText(self: *const Viewer) []const u8 {
        return self.toast_buf[0..self.toast_len];
    }

    fn toastInnerWidth(self: *const Viewer) u16 {
        const cap: u16 = if (self.width > 4) @min(self.width - 4, toast_max_width) else self.width;
        const text = sliceToWidth(self.toastText(), cap -| 6);
        const w = toastOuterWidth(self.width, layout_mod.displayWidth(text));
        return if (w > 2) w - 2 else 0;
    }

    fn toastProgressCells(self: *const Viewer, inner: u16) u16 {
        if (inner == 0 or self.toast_until_ms <= self.toast_started_ms) return 0;
        const total = self.toast_until_ms - self.toast_started_ms;
        const left = std.math.clamp(self.toast_until_ms - self.nowMs(), 0, total);
        return @intCast(@divTrunc(@as(i64, inner) * left, total));
    }

    fn toastFg(self: *const Viewer, kind: ToastKind) Color {
        return switch (kind) {
            .info => self.theme.accent,
            .success => .{ .index = 2 },
            .warning => .{ .index = 3 },
            .failure => .{ .index = 1 },
        };
    }

    fn toastBg(self: *const Viewer, kind: ToastKind) Color {
        return switch (kind) {
            .info => self.theme.overlay_bg,
            .success => self.theme.alertBg(.tip),
            .warning => self.theme.alertBg(.warning),
            .failure => self.theme.alertBg(.caution),
        };
    }

    fn announceProblems(self: *Viewer) void {
        const problems = self.doc.problems;
        if (problems.len == 0) return;
        const first = problems[0];
        if (problems.len == 1) {
            self.toast(.warning, "Mermaid line {d} did not render: {s}", .{
                first.line,
                first.message,
            });
        } else {
            self.toast(.warning, "{d} Mermaid lines failed; first at {d}: {s}", .{
                problems.len,
                first.line,
                first.message,
            });
        }
    }

    fn probeImages(self: *Viewer, doc: *Document) void {
        if (!self.images_enabled) return;
        const dark = self.theme.dark;
        for (doc.images) |*img| {
            const themed = img.dark_source != null or img.light_source != null;
            if (img.dims != null and (img.dims_dark == dark or !themed)) continue;
            img.dims = Imaging.probe(self.gpa, self.io, img, dark, &self.remote_cache);
            img.dims_dark = dark;
            switch (img.sourceFor(dark)) {
                .remote => |url| self.requestRemote(url),
                else => {},
            }
        }
    }

    fn requestRemote(self: *Viewer, url: []const u8) void {
        if (!self.remote_enabled or !self.images_enabled) return;
        if (!self.remote_cache.request(url)) return;
        const owned = self.gpa.dupe(u8, url) catch {
            self.remote_cache.fail(url);
            return;
        };
        self.remote_pending.append(self.gpa, owned) catch {
            self.gpa.free(owned);
            self.remote_cache.fail(url);
        };
    }

    fn ensureRemoteClient(self: *Viewer) ?*std.http.Client {
        if (self.remote_http) |client| return client;
        const client = self.gpa.create(std.http.Client) catch return null;
        client.* = .{ .allocator = self.gpa, .io = self.io };
        client.initDefaultProxies(self.remote_proxy_arena.allocator(), self.env) catch |err|
            ignoreErr(err);
        self.remote_http = client;
        return client;
    }

    fn startRemote(self: *Viewer, loop: *Loop) void {
        if (self.remote_pending.items.len == 0) return;
        if (!self.remote_enabled or !self.images_enabled) return;
        const client = self.ensureRemoteClient() orelse return;
        for (&self.remote_slots, 0..) |*slot, idx| {
            if (slot.future != null) continue;
            const url = self.remote_pending.pop() orelse break;
            self.remote_next_id +%= 1;
            if (self.remote_next_id == 0) self.remote_next_id = 1;
            const id = self.remote_next_id;
            slot.* = .{
                .url = url,
                .id = id,
                .started_ms = self.nowMs(),
            };
            const work: RemoteWork = .{
                .gpa = self.gpa,
                .client = client,
                .loop = loop,
                .slot = @intCast(idx),
                .id = id,
                .url = url,
            };
            slot.future = self.io.concurrent(remoteWorker, .{work}) catch {
                self.remote_cache.fail(url);
                self.gpa.free(url);
                slot.* = .{};
                continue;
            };
        }
        self.updateRemoteStatus();
    }

    fn takeRemoteOutcome(
        self: *Viewer,
        slot: *RemoteSlot,
        outcome: remote.FetchOutcome,
    ) void {
        const url = slot.url;
        slot.url = &.{};
        slot.id = 0;
        slot.started_ms = 0;
        if (outcome.bytes) |bytes| {
            if (outcome.err == null) {
                self.remote_cache.complete(url, bytes);
            } else {
                self.gpa.free(bytes);
                self.remote_cache.fail(url);
            }
        } else {
            self.remote_cache.fail(url);
        }
        self.gpa.free(url);
        self.remote_dirty = true;
        self.updateRemoteStatus();
    }

    fn finishRemoteSlot(self: *Viewer, done: RemoteDone) void {
        if (done.slot >= remote_slots) return;
        const slot = &self.remote_slots[done.slot];
        const future = if (slot.future) |*active| active else return;
        if (slot.id != done.id) return;
        const outcome = future.await(self.io);
        slot.future = null;
        self.takeRemoteOutcome(slot, outcome);
    }

    fn expireRemote(self: *Viewer) bool {
        const now = self.nowMs();
        var expired = false;
        for (&self.remote_slots) |*slot| {
            const future = if (slot.future) |*active| active else continue;
            if (now - slot.started_ms < remote.timeout_ms) continue;
            const outcome = future.cancel(self.io);
            slot.future = null;
            self.takeRemoteOutcome(slot, outcome);
            expired = true;
        }
        return expired;
    }

    fn shutdownRemote(self: *Viewer) void {
        if (self.remote_progress_active) {
            self.tty.writer().writeAll("\x1b]9;4;0\x1b\\") catch |err| ignoreErr(err);
            self.remote_progress_active = false;
        }
        for (&self.remote_slots) |*slot| {
            if (slot.future) |*future| {
                const outcome = future.cancel(self.io);
                if (outcome.bytes) |bytes| self.gpa.free(bytes);
                slot.future = null;
            }
            if (slot.url.len > 0) self.gpa.free(slot.url);
            slot.* = .{};
        }
        for (self.remote_pending.items) |url| self.gpa.free(url);
        self.remote_pending.deinit(self.gpa);
        if (self.remote_http) |client| {
            client.deinit();
            self.gpa.destroy(client);
            self.remote_http = null;
        }
        self.remote_proxy_arena.deinit();
        self.remote_cache.deinit();
    }

    fn refreshMtime(self: *Viewer) void {
        if (self.from_stdin) return;
        const stat = Io.Dir.cwd().statFile(self.io, self.doc.path, .{}) catch return;
        self.mtime_ns = stat.mtime.toNanoseconds();
        self.ctime_ns = stat.ctime.toNanoseconds();
        self.file_size = stat.size;
        self.file_inode = stat.inode;
    }

    fn stopWatcher(self: *Viewer) void {
        if (self.watcher) |*watcher| watcher.deinit();
        self.watcher = null;
    }

    fn startWatcher(self: *Viewer) void {
        self.stopWatcher();
        if (!self.reload_enabled or self.from_stdin) return;
        self.watcher = watch_mod.Watcher.init(self.gpa, self.io, self.doc.path) catch null;
    }

    fn fileChanged(self: *const Viewer) bool {
        if (self.from_stdin) return false;
        const stat = Io.Dir.cwd().statFile(self.io, self.doc.path, .{}) catch return false;
        return stat.mtime.toNanoseconds() != self.mtime_ns or
            stat.ctime.toNanoseconds() != self.ctime_ns or
            stat.size != self.file_size or
            stat.inode != self.file_inode;
    }

    fn docParentName(self: *const Viewer) ?[]const u8 {
        if (mem.eql(u8, self.doc.path, "<stdin>")) return null;
        const dir = Io.Dir.path.dirname(self.doc.path) orelse return null;
        const name = Io.Dir.path.basename(dir);
        if (name.len == 0 or mem.eql(u8, name, "/") or mem.eql(u8, name, ".")) return null;
        return name;
    }

    fn setTitle(self: *Viewer) void {
        const fallback = Io.Dir.path.basename(self.doc.path);
        const title = self.doc.title orelse fallback;
        const app_raw = Io.Dir.path.basename(self.program);
        const app = if (app_raw.len > 0) app_raw else "skink";
        var buf: [512]u8 = undefined;
        var n: usize = 0;
        appendClean(&buf, &n, if (title.len > 0) title else app);
        if (self.docParentName()) |parent| {
            if (!mem.eql(u8, parent, app)) {
                appendClean(&buf, &n, " (");
                appendClean(&buf, &n, parent);
                appendClean(&buf, &n, ")");
            }
        }
        appendClean(&buf, &n, " - ");
        appendClean(&buf, &n, app);
        self.vx.setTitle(self.tty.writer(), buf[0..n]) catch |err| ignoreErr(err);
    }

    fn writeIdleStatus(self: *Viewer) void {
        const base = Io.Dir.path.basename(self.doc.path);
        const title = self.doc.title orelse base;
        status.writeIdle(self.tty.writer(), title, base) catch |err| ignoreErr(err);
    }

    fn writeRemoteWorking(self: *Viewer) void {
        const base = Io.Dir.path.basename(self.doc.path);
        const title = self.doc.title orelse base;
        const count = self.remote_cache.pendingCount();
        var msg_buf: [96]u8 = undefined;
        const msg = mem.print(&msg_buf, "loading {d} remote image{s}", .{
            count,
            if (count == 1) "" else "s",
        }) catch "loading remote images";
        status.writeWorking(self.tty.writer(), title, msg) catch |err| ignoreErr(err);
    }

    fn reportIdleStatus(self: *Viewer) void {
        if (self.remote_cache.pendingCount() > 0) {
            self.writeRemoteWorking();
        } else {
            self.writeIdleStatus();
        }
    }

    fn updateRemoteStatus(self: *Viewer) void {
        const pending = self.remote_cache.pendingCount();
        if (pending > 0) {
            if (!self.remote_progress_active) {
                self.tty.writer().writeAll("\x1b]9;4;3\x1b\\") catch |err| ignoreErr(err);
                self.remote_progress_active = true;
            }
            self.writeRemoteWorking();
            self.tty.writer().flush() catch |err| ignoreErr(err);
            return;
        }
        if (!self.remote_progress_active) return;
        self.tty.writer().writeAll("\x1b]9;4;0\x1b\\") catch |err| ignoreErr(err);
        self.remote_progress_active = false;
        self.writeIdleStatus();
        self.tty.writer().flush() catch |err| ignoreErr(err);
    }

    fn reportResume(self: *Viewer) void {
        const token = self.env.get("OSC7577_TOKEN") orelse return;
        if (!status.tokenValid(token)) return;
        if (mem.eql(u8, self.doc.path, "<stdin>")) {
            self.clearResume(token);
            return;
        }
        var cwd_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        var cwd: ?[]const u8 = null;
        const cwd_len = std.process.currentPath(self.io, &cwd_buf) catch 0;
        if (cwd_len > 0) cwd = cwd_buf[0..cwd_len];
        const args = [_][]const u8{ self.program, self.doc.path };
        const reported = status.writeResumeReport(
            self.tty.writer(),
            self.gpa,
            token,
            status.currentPid(),
            status.nowSeconds(self.io),
            &args,
            cwd,
        ) catch false;
        if (reported) {
            self.resume_reported = true;
        } else if (self.resume_reported) {
            self.clearResume(token);
        }
    }

    fn clearResume(self: *Viewer, token: []const u8) void {
        if (!self.resume_reported) return;
        const cleared = status.writeResumeClear(
            self.tty.writer(),
            token,
            status.currentPid(),
            status.nowSeconds(self.io),
        ) catch false;
        if (cleared) self.resume_reported = false;
    }

    fn reportUserQuit(self: *Viewer) void {
        if (self.remote_progress_active) {
            self.tty.writer().writeAll("\x1b]9;4;0\x1b\\") catch |err| ignoreErr(err);
            self.remote_progress_active = false;
        }
        status.writeClear(self.tty.writer()) catch |err| ignoreErr(err);
        if (self.env.get("OSC7577_TOKEN")) |token| self.clearResume(token);
        self.tty.writer().flush() catch |err| ignoreErr(err);
    }

    fn nearestHeading(self: *const Viewer, row: u32) usize {
        const headings = self.layout.headings;
        if (headings.len == 0) return 0;
        var best: usize = 0;
        for (headings, 0..) |h, idx| {
            if (h.row <= row) best = idx else break;
        }
        return best;
    }

    fn layoutOptions(self: *const Viewer) layout_mod.Options {
        return .{
            .width = self.layoutWidth(),
            .measure = self.measure_override,
            .theme = &self.theme,
            .images = self.images_enabled,
            .remote = &self.remote_cache,
            .cell_w = self.cell_w,
            .cell_h = self.cell_h,
            .scaled_h1 = self.vx.caps.scaled_text,
        };
    }

    fn relayout(self: *Viewer, preserve_scroll: bool) !void {
        const old_total = self.layout.rows.len;
        const old_scroll = self.scroll;
        const new_layout = try layout_mod.compute(self.gpa, &self.doc, self.layoutOptions());
        if (preserve_scroll and old_total > 0 and new_layout.rows.len > 0) {
            const old_scroll_f: f64 = @floatFromInt(old_scroll);
            const old_total_f: f64 = @floatFromInt(old_total);
            const new_total_f: f64 = @floatFromInt(new_layout.rows.len);
            self.scroll = @intFromFloat((old_scroll_f / old_total_f) * new_total_f);
        }
        self.layout.deinit();
        self.layout = new_layout;
        self.clampScroll();
        self.hover_placed = null;
        self.focus_placed = null;
        self.clearSelection();
        self.recomputeMatches();
        if (!self.outline_focus) self.outline_index = self.nearestHeading(self.scroll);
        ensureOutlineVisible(self.outline_index, &self.outline_top, self.outlineRows());
    }

    fn initDocument(self: *Viewer, path: []const u8, dir: []const u8, source: []u8) !void {
        const t0 = Io.Timestamp.now(self.io, .awake);
        var doc = Parser.parseWith(
            self.gpa,
            source,
            path,
            dir,
            .{
                .images = self.images_enabled,
                .dark = self.theme.dark,
                .background = self.theme.bg,
            },
        ) catch |err| {
            self.gpa.free(source);
            return err;
        };
        self.gpa.free(source);
        errdefer doc.deinit();
        self.probeImages(&doc);
        const t1 = Io.Timestamp.now(self.io, .awake);
        const layout = try layout_mod.compute(self.gpa, &doc, self.layoutOptions());
        errdefer layout.deinit();
        const t2 = Io.Timestamp.now(self.io, .awake);
        self.init_parse_ns = t0.durationTo(t1).nanoseconds;
        self.init_layout_ns = t1.durationTo(t2).nanoseconds;
        self.doc.deinit();
        self.layout.deinit();
        self.doc = doc;
        self.layout = layout;
        self.scroll = 0;
        self.clampScroll();
        self.outline_index = 0;
        self.outline_top = 0;
        self.refreshMtime();
        self.startWatcher();
        self.setTitle();
        self.reportIdleStatus();
        self.reportResume();
        self.announceProblems();
    }

    // ---- document changes ----

    fn resetView(self: *Viewer) void {
        self.query.clearRetainingCapacity();
        self.matches.clearRetainingCapacity();
        self.search_active = false;
        self.search_index = 0;
        self.mode = .normal;
        self.hover_placed = null;
        self.focus_placed = null;
        self.clearSelection();
        self.clearToast();
        self.outline_index = self.nearestHeading(self.scroll);
        self.outline_top = 0;
        ensureOutlineVisible(self.outline_index, &self.outline_top, self.outlineRows());
    }

    fn openPath(
        self: *Viewer,
        path: []const u8,
        anchor: ?[]const u8,
        target_scroll: ?u32,
        push_history: bool,
    ) !void {
        const abs = if (Io.Dir.path.isAbsolute(path))
            path
        else
            try Io.Dir.path.resolveAlloc(self.gpa, &.{ self.doc.dir, path });
        defer if (abs.ptr != path.ptr) self.gpa.free(abs);
        const dir = Io.Dir.path.dirname(abs) orelse "/";
        const source = try Io.Dir.cwd().readFileAlloc(
            self.io,
            abs,
            self.gpa,
            .limited(max_source_bytes),
        );
        defer self.gpa.free(source);
        var doc = try Parser.parseWith(
            self.gpa,
            source,
            abs,
            dir,
            .{
                .images = self.images_enabled,
                .dark = self.theme.dark,
                .background = self.theme.bg,
            },
        );
        errdefer doc.deinit();
        self.probeImages(&doc);
        var new_layout = try layout_mod.compute(self.gpa, &doc, self.layoutOptions());
        errdefer new_layout.deinit();
        if (push_history) {
            const current_path = try self.gpa.dupe(u8, self.doc.path);
            try self.back.append(self.gpa, .{ .path = current_path, .scroll = self.scroll });
            self.clearForward();
        }
        self.clearImageCache();
        self.doc.deinit();
        self.layout.deinit();
        self.doc = doc;
        self.layout = new_layout;
        self.scroll =
            if (anchor) |a| (self.layout.findAnchor(a) orelse 0) else (target_scroll orelse 0);
        self.clampScroll();
        self.resetView();
        self.refreshMtime();
        self.startWatcher();
        self.setTitle();
        self.reportIdleStatus();
        self.reportResume();
        self.announceProblems();
    }

    fn reloadSelf(self: *Viewer, force: bool) void {
        if (self.from_stdin) {
            if (force) self.toast(.warning, "Cannot reload stdin", .{});
            return;
        }
        const old_total = self.layout.rows.len;
        const old_scroll = self.scroll;
        const source = Io.Dir.cwd().readFileAlloc(
            self.io,
            self.doc.path,
            self.gpa,
            .limited(max_source_bytes),
        ) catch |err| {
            if (force) self.toast(.failure, "Reload failed: {s}", .{@errorName(err)});
            return;
        };
        defer self.gpa.free(source);
        var doc = Parser.parseWith(
            self.gpa,
            source,
            self.doc.path,
            self.doc.dir,
            .{
                .images = self.images_enabled,
                .dark = self.theme.dark,
                .background = self.theme.bg,
            },
        ) catch |err| {
            if (force) self.toast(.failure, "Reload failed: {s}", .{@errorName(err)});
            return;
        };
        self.probeImages(&doc);
        const new_layout = layout_mod.compute(self.gpa, &doc, self.layoutOptions()) catch |err| {
            doc.deinit();
            if (force) self.toast(.failure, "Reload failed: {s}", .{@errorName(err)});
            return;
        };
        self.clearImageCache();
        self.doc.deinit();
        self.layout.deinit();
        self.doc = doc;
        self.layout = new_layout;
        self.clearSelection();
        if (old_total > 0 and self.layout.rows.len > 0) {
            const old_scroll_f: f64 = @floatFromInt(old_scroll);
            const old_total_f: f64 = @floatFromInt(old_total);
            const new_total_f: f64 = @floatFromInt(self.layout.rows.len);
            self.scroll = @intFromFloat((old_scroll_f / old_total_f) * new_total_f);
        }
        self.clampScroll();
        self.hover_placed = null;
        self.focus_placed = null;
        self.recomputeMatches();
        self.outline_index = self.nearestHeading(self.scroll);
        ensureOutlineVisible(self.outline_index, &self.outline_top, self.outlineRows());
        self.refreshMtime();
        self.setTitle();
        self.reportIdleStatus();
        if (self.doc.problems.len > 0) {
            self.announceProblems();
        } else if (force) {
            self.toast(.success, "Reloaded", .{});
        }
    }

    fn clearBack(self: *Viewer) void {
        for (self.back.items) |entry| self.gpa.free(entry.path);
        self.back.clearRetainingCapacity();
    }

    fn clearForward(self: *Viewer) void {
        for (self.forward.items) |entry| self.gpa.free(entry.path);
        self.forward.clearRetainingCapacity();
    }

    fn goBack(self: *Viewer) void {
        const entry = self.back.pop() orelse {
            self.toast(.info, "No earlier document", .{});
            return;
        };
        self.forward.append(self.gpa, .{
            .path = self.gpa.dupe(u8, self.doc.path) catch {
                self.gpa.free(entry.path);
                return;
            },
            .scroll = self.scroll,
        }) catch {
            self.gpa.free(entry.path);
            return;
        };
        defer self.gpa.free(entry.path);
        self.openPath(entry.path, null, entry.scroll, false) catch |err| {
            self.toast(.failure, "Cannot open {s}: {s}", .{ entry.path, @errorName(err) });
        };
    }

    fn goForward(self: *Viewer) void {
        const entry = self.forward.pop() orelse {
            self.toast(.info, "No later document", .{});
            return;
        };
        self.back.append(self.gpa, .{
            .path = self.gpa.dupe(u8, self.doc.path) catch {
                self.gpa.free(entry.path);
                return;
            },
            .scroll = self.scroll,
        }) catch {
            self.gpa.free(entry.path);
            return;
        };
        defer self.gpa.free(entry.path);
        self.openPath(entry.path, null, entry.scroll, false) catch |err| {
            self.toast(.failure, "Cannot open {s}: {s}", .{ entry.path, @errorName(err) });
        };
    }

    fn followLink(self: *Viewer, link_index: u32) void {
        if (link_index >= self.doc.links.len) return;
        const link = self.doc.links[link_index];
        switch (link.target) {
            .external => |url| self.openExternal(url),
            .anchor => |fragment| {
                if (self.layout.findAnchor(fragment)) |row| {
                    self.scroll = row;
                    self.clampScroll();
                    self.clearToast();
                } else {
                    self.toast(.warning, "Anchor not found: {s}", .{fragment});
                }
            },
            .doc => |target| {
                if (mem.eql(u8, target.path, self.doc.path)) {
                    if (target.anchor) |fragment| {
                        if (self.layout.findAnchor(fragment)) |row| {
                            self.scroll = row;
                            self.clampScroll();
                        } else {
                            self.toast(.warning, "Anchor not found: {s}", .{fragment});
                        }
                    } else {
                        self.scroll = 0;
                    }
                    return;
                }
                self.openPath(target.path, target.anchor, null, true) catch |err| {
                    self.toast(.failure, "Cannot open {s}: {s}", .{ target.path, @errorName(err) });
                };
            },
        }
    }

    fn openExternal(self: *Viewer, url: []const u8) void {
        const opener: []const u8 = if (builtin.os.tag == .macos) "open" else "xdg-open";
        var child_env: ?std.process.Environ.Map = self.env.clone(self.gpa) catch null;
        defer if (child_env) |*env_copy| env_copy.deinit();
        var env_ptr: ?*const std.process.Environ.Map = null;
        if (child_env) |*env_copy| {
            _ = env_copy.swapRemove("OSC7577_TOKEN");
            env_ptr = env_copy;
        }
        var child = std.process.spawn(self.io, .{
            .argv = &.{ opener, url },
            .environ_map = env_ptr,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch |err| {
            self.toast(.failure, "Cannot open URL: {s}", .{@errorName(err)});
            return;
        };
        _ = child.wait(self.io) catch |err| ignoreErr(err);
        self.toast(.success, "Opened in browser", .{});
    }

    // ---- search ----

    fn searchVisible(self: *const Viewer) bool {
        return self.query.items.len > 0 and (self.mode == .find or self.search_active);
    }

    fn recomputeMatches(self: *Viewer) void {
        self.matches.clearRetainingCapacity();
        if (self.query.items.len == 0) return;
        const needle = self.query.items;
        for (self.layout.rows, 0..) |row, ri| {
            const hay = row.plain;
            if (hay.len < needle.len) continue;
            var offset: usize = 0;
            while (offset + needle.len <= hay.len) {
                const found = indexOfFold(hay[offset..], needle) orelse break;
                const start = offset + found;
                self.matches.append(self.gpa, .{
                    .row = @intCast(ri),
                    .start = @intCast(start),
                    .end = @intCast(start + needle.len),
                }) catch return;
                if (self.matches.items.len >= 20_000) break;
                offset = start + needle.len;
            }
        }
        if (self.matches.items.len == 0) {
            self.search_index = 0;
        } else if (self.search_index >= self.matches.items.len) {
            self.search_index = self.matches.items.len - 1;
        }
    }

    fn beginFind(self: *Viewer) void {
        self.mode = .find;
        self.query.clearRetainingCapacity();
        self.matches.clearRetainingCapacity();
        self.search_active = false;
        self.search_index = 0;
        self.find_anchor_row = self.scroll;
    }

    fn updateFind(self: *Viewer) void {
        self.recomputeMatches();
        if (self.matches.items.len == 0) {
            self.search_index = 0;
            return;
        }
        var chosen: usize = 0;
        for (self.matches.items, 0..) |m, idx| {
            if (m.row >= self.find_anchor_row) {
                chosen = idx;
                break;
            }
        }
        self.jumpToMatch(chosen);
    }

    fn jumpToMatch(self: *Viewer, idx: usize) void {
        if (self.matches.items.len == 0) return;
        self.search_index = idx % self.matches.items.len;
        const m = self.matches.items[self.search_index];
        const body = self.bodyHeight();
        if (m.row < self.scroll or m.row >= self.scroll + body) {
            const third: u32 = if (body >= 3) body / 3 else 0;
            self.scroll = if (m.row > third) m.row - third else 0;
            self.clampScroll();
        }
    }

    fn nextMatch(self: *Viewer, forward: bool) void {
        if (self.matches.items.len == 0) {
            if (self.query.items.len > 0) self.toast(.info, "No matches", .{});
            return;
        }
        self.search_active = true;
        if (forward) {
            self.jumpToMatch((self.search_index + 1) % self.matches.items.len);
        } else {
            const idx =
                if (self.search_index == 0) self.matches.items.len - 1 else self.search_index - 1;
            self.jumpToMatch(idx);
        }
    }

    fn clearSearch(self: *Viewer) void {
        self.query.clearRetainingCapacity();
        self.matches.clearRetainingCapacity();
        self.search_active = false;
        self.search_index = 0;
    }

    // ---- links ----

    fn placedAt(self: *const Viewer, row: u32, col: u16) ?PlacedLink {
        var lo: usize = 0;
        var hi: usize = self.layout.links.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const link = self.layout.links[mid];
            if (link.row < row or (link.row == row and link.col + link.width <= col)) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo >= self.layout.links.len) return null;
        const link = self.layout.links[lo];
        if (link.row != row) return null;
        if (col < link.col or col >= link.col + link.width) return null;
        return link;
    }

    fn imageLinkAt(self: *const Viewer, row: u32, col: u16) ?PlacedLink {
        for (self.layout.images) |img| {
            if (img.link == no_link) continue;
            const in_rows = row >= img.row and row < img.row + img.rows;
            const in_cols = col >= img.x and col < img.x + img.cols;
            if (in_rows and in_cols) {
                return .{ .row = img.row, .col = img.x, .width = img.cols, .link = img.link };
            }
        }
        return null;
    }

    fn updateHover(self: *Viewer, mouse: Mouse) void {
        if (self.mode == .help) return;
        const body = self.bodyHeight();
        if (mouse.row < 0 or mouse.row >= body) {
            self.hover_placed = null;
            self.vx.setMouseShape(.default);
            return;
        }
        const sw: i32 = self.sidebar_w;
        if (self.outline and mouse.col < sw) {
            self.hover_placed = null;
            self.vx.setMouseShape(.default);
            return;
        }
        const origin: i32 = sw + @as(i32, self.layout.margin_x);
        if (mouse.col < origin or mouse.col >= origin + @as(i32, self.layout.measure)) {
            self.hover_placed = null;
            self.vx.setMouseShape(.default);
            return;
        }
        const row = self.scroll + @as(u32, @intCast(mouse.row));
        const col: u16 = @intCast(mouse.col - origin);
        self.hover_placed = self.placedAt(row, col) orelse self.imageLinkAt(row, col);
        self.vx.setMouseShape(if (self.hover_placed != null) .pointer else .default);
    }

    fn cycleLink(self: *Viewer, direction: i32) void {
        const links = self.layout.links;
        if (links.len == 0) {
            self.toast(.info, "No links on this page", .{});
            return;
        }
        var idx: usize = if (direction >= 0) 0 else links.len - 1;
        if (self.focus_placed) |current| {
            for (links, 0..) |l, i| {
                if (l.row == current.row and l.col == current.col and l.link == current.link) {
                    idx = if (direction >= 0)
                        (i + 1) % links.len
                    else
                        (i + links.len - 1) % links.len;
                    break;
                }
            }
        }
        const link = links[idx];
        self.focus_placed = link;
        self.hover_placed = null;
        const body = self.bodyHeight();
        if (link.row < self.scroll or link.row >= self.scroll + body) {
            const third: u32 = if (body >= 3) body / 3 else 0;
            self.scroll = if (link.row > third) link.row - third else 0;
            self.clampScroll();
        }
    }

    // ---- input ----

    fn handleKey(self: *Viewer, key: Key) void {
        if (key.matches('c', .{ .ctrl = true })) {
            self.quit = true;
            return;
        }
        if (self.mode == .help) {
            self.mode = .normal;
            return;
        }
        if (self.mode == .find) {
            self.handleFindKey(key);
            return;
        }
        if (self.outline_focus) {
            self.handleOutlineKey(key);
            return;
        }
        self.handleNormalKey(key);
    }

    fn handlePaste(self: *Viewer, text: []const u8) void {
        if (self.mode == .find or self.outline_focus) {
            if (self.appendSearchBytes(text)) self.updateFind();
            return;
        }
        self.toast(.info, "Press / to paste into search", .{});
    }

    fn appendSearchBytes(self: *Viewer, bytes: []const u8) bool {
        var appended = false;
        for (bytes) |c| {
            const ch: u8 = if (c == '\n' or c == '\t' or c == '\r') ' ' else c;
            if (ch < 0x20 or ch == 0x7f) continue;
            self.query.append(self.gpa, ch) catch return false;
            appended = true;
        }
        return appended;
    }

    fn handleNormalKey(self: *Viewer, key: Key) void {
        const body = self.bodyHeight();
        if (key.matches('q', .{}) or key.matches('c', .{ .ctrl = true })) {
            self.quit = true;
            return;
        }
        if (key.matches(Key.escape, .{})) {
            if (self.search_active or self.query.items.len > 0) {
                self.clearSearch();
            } else if (self.focus_placed != null) {
                self.focus_placed = null;
            } else if (self.outline) {
                self.outline = false;
                self.relayout(true) catch |err| ignoreErr(err);
            } else if (self.selection_anchor != null) {
                self.clearSelection();
            } else {
                self.clearToast();
            }
            return;
        }
        if (key.matches('j', .{}) or key.matches(Key.down, .{})) {
            self.scrollBy(1);
            self.clearToast();
            return;
        }
        if (key.matches('k', .{}) or key.matches(Key.up, .{})) {
            self.scrollBy(-1);
            self.clearToast();
            return;
        }
        if (key.matches('d', .{ .ctrl = true }) or key.matches('d', .{})) {
            self.scrollBy(@intCast(body / 2));
            return;
        }
        if (key.matches('u', .{ .ctrl = true }) or key.matches('u', .{})) {
            self.scrollBy(-@as(i64, @intCast(body / 2)));
            return;
        }
        if (key.matches(Key.space, .{}) or key.matches(Key.page_down, .{}) or
            key.matches('f', .{ .ctrl = true }))
        {
            self.scrollBy(@intCast(body));
            return;
        }
        if (key.matches('b', .{}) or key.matches(Key.page_up, .{}) or
            key.matches('b', .{ .ctrl = true }))
        {
            self.scrollBy(-@as(i64, @intCast(body)));
            return;
        }
        if (key.matches('g', .{}) or key.matches(Key.home, .{})) {
            self.scroll = 0;
            return;
        }
        if (key.matches('G', .{}) or key.matches(Key.end, .{})) {
            self.scroll = self.maxScroll();
            return;
        }
        if (key.matches('/', .{}) or key.matches('f', .{})) {
            self.beginFind();
            return;
        }
        if (key.matches('n', .{})) {
            self.nextMatch(true);
            return;
        }
        if (key.matches('N', .{})) {
            self.nextMatch(false);
            return;
        }
        if (key.matches('t', .{})) {
            if (self.outline) {
                self.outline = false;
                self.outline_focus = false;
                self.relayout(true) catch |err| ignoreErr(err);
            } else {
                self.outline = true;
                self.outline_focus = true;
                self.relayout(true) catch |err| ignoreErr(err);
                self.outline_index = self.nearestHeading(self.scroll);
                self.outline_top = 0;
                ensureOutlineVisible(self.outline_index, &self.outline_top, self.outlineRows());
            }
            return;
        }
        if (key.matches(Key.tab, .{ .shift = true })) {
            self.cycleLink(-1);
            return;
        }
        if (key.matches(Key.tab, .{})) {
            self.cycleLink(1);
            return;
        }
        if (key.matches(Key.enter, .{}) or key.matches(Key.kp_enter, .{})) {
            if (self.focus_placed orelse self.hover_placed) |link| {
                self.followLink(link.link);
            } else {
                self.toast(.info, "No link selected; Tab cycles links", .{});
            }
            return;
        }
        if (key.matches('H', .{})) {
            self.goBack();
            return;
        }
        if (key.matches('L', .{})) {
            self.goForward();
            return;
        }
        if (key.matches('i', .{})) {
            self.images_enabled = !self.images_enabled;
            if (self.images_enabled) self.probeImages(&self.doc);
            self.relayout(true) catch |err| ignoreErr(err);
            return;
        }
        if (key.matches('<', .{})) {
            const cur = self.layout.measure;
            self.measure_override = if (cur > 36) cur - 4 else cur;
            self.relayout(true) catch |err| ignoreErr(err);
            return;
        }
        if (key.matches('>', .{})) {
            const cur = self.layout.measure;
            const cap: u16 = if (self.width > 4) self.width - 4 else self.width;
            self.measure_override = @min(cur + 4, @max(cap, cur));
            self.relayout(true) catch |err| ignoreErr(err);
            return;
        }
        if (key.matches('=', .{})) {
            self.measure_override = null;
            self.relayout(true) catch |err| ignoreErr(err);
            return;
        }
        if (key.matches('r', .{})) {
            self.reloadSelf(true);
            return;
        }
        if (key.matches('?', .{})) {
            self.mode = .help;
            return;
        }
    }

    fn handleOutlineKey(self: *Viewer, key: Key) void {
        if (key.matches('q', .{}) or key.matches('c', .{ .ctrl = true })) {
            self.quit = true;
            return;
        }
        if (key.matches(Key.escape, .{}) or key.matches(Key.tab, .{})) {
            self.leaveOutlineFocus();
            return;
        }
        if (key.matches('t', .{})) {
            self.outline = false;
            self.outline_focus = false;
            self.relayout(true) catch |err| ignoreErr(err);
            return;
        }
        const headings = self.layout.headings;
        if (headings.len == 0) {
            if (key.matches(Key.enter, .{})) self.leaveOutlineFocus();
            return;
        }
        const body = self.outlineRows();
        if (key.matches('j', .{}) or key.matches(Key.down, .{})) {
            if (self.outline_index + 1 < headings.len) self.outline_index += 1;
            return;
        }
        if (key.matches('k', .{}) or key.matches(Key.up, .{})) {
            if (self.outline_index > 0) self.outline_index -= 1;
            return;
        }
        if (key.matches('d', .{ .ctrl = true })) {
            self.outline_index = @min(headings.len - 1, self.outline_index + @max(1, body / 2));
            return;
        }
        if (key.matches('u', .{ .ctrl = true })) {
            self.outline_index -|= @max(1, body / 2);
            return;
        }
        if (key.matches('g', .{}) or key.matches(Key.home, .{})) {
            self.outline_index = 0;
            return;
        }
        if (key.matches('G', .{}) or key.matches(Key.end, .{})) {
            self.outline_index = headings.len - 1;
            return;
        }
        if (key.matches(Key.enter, .{})) {
            self.scroll = headings[self.outline_index].row;
            self.clampScroll();
            self.leaveOutlineFocus();
            return;
        }
        if (key.matches('/', .{})) {
            self.leaveOutlineFocus();
            self.beginFind();
            return;
        }
        if (key.matches('?', .{})) {
            self.mode = .help;
            return;
        }
    }

    fn handleFindKey(self: *Viewer, key: Key) void {
        if (key.matches(Key.escape, .{})) {
            self.clearSearch();
            self.mode = .normal;
            self.scroll = self.find_anchor_row;
            self.clampScroll();
            return;
        }
        if (key.matches(Key.enter, .{}) or key.matches(Key.kp_enter, .{})) {
            if (self.query.items.len == 0) {
                self.clearSearch();
            } else {
                self.search_active = true;
            }
            self.mode = .normal;
            return;
        }
        if (key.matches(Key.backspace, .{}) or key.matches(8, .{})) {
            trimLastCodepoint(&self.query);
            self.updateFind();
            return;
        }
        if (key.matches('u', .{ .ctrl = true })) {
            self.query.clearRetainingCapacity();
            self.updateFind();
            return;
        }
        const mods = key.mods;
        if (mods.ctrl or mods.alt or mods.super or mods.hyper or mods.meta) return;
        if (key.text) |text| {
            var appended = false;
            for (text) |c| {
                if (c < 0x20 or c == 0x7f) continue;
                self.query.append(self.gpa, c) catch return;
                appended = true;
            }
            if (appended) {
                self.updateFind();
                return;
            }
        }
        if (key.codepoint >= 0x20 and key.codepoint != 0x7f) {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(key.codepoint, &buf) catch return;
            self.query.appendSlice(self.gpa, buf[0..n]) catch return;
            self.updateFind();
        }
    }

    fn trimLastCodepoint(list: *std.ArrayList(u8)) void {
        if (list.items.len == 0) return;
        var n = list.items.len - 1;
        while (n > 0 and (list.items[n] & 0xC0) == 0x80) n -= 1;
        list.shrinkRetainingCapacity(n);
    }

    fn handleMouse(self: *Viewer, mouse: Mouse) void {
        if (self.mode == .help) {
            if (mouse.type == .press) self.mode = .normal;
            return;
        }
        if (self.mode == .find) return;
        if (mouse.button == .wheel_down) {
            self.scrollBy(3);
            self.hover_placed = null;
            return;
        }
        if (mouse.button == .wheel_up) {
            self.scrollBy(-3);
            self.hover_placed = null;
            return;
        }
        switch (mouse.type) {
            .motion => {
                if (!self.selection_dragging) self.updateHover(mouse);
            },
            .drag => {
                self.handleMouseDrag(mouse);
            },
            .press => {
                if (mouse.button == .left) self.handleMousePress(mouse);
            },
            .release => {
                if (mouse.button == .left or self.selection_dragging) {
                    self.handleMouseRelease(mouse);
                }
            },
        }
    }

    fn handleMousePress(self: *Viewer, mouse: Mouse) void {
        if (self.outline and mouse.col >= 0 and
            mouse.col < @as(i32, @intCast(self.sidebar_w)))
        {
            self.outline_focus = true;
            self.handleMouseOutlineClick(mouse);
            self.clearSelection();
            return;
        }
        self.clearSelection();
        self.pending_link = self.linkAtScreen(mouse);
        self.selection_anchor = self.selectionPoint(mouse, false);
        self.selection_focus = self.selection_anchor;
        self.selection_dragging = self.selection_anchor != null;
        self.hover_placed = null;
        self.vx.setMouseShape(if (self.selection_dragging) .text else .default);
    }

    fn handleMouseDrag(self: *Viewer, mouse: Mouse) void {
        if (!self.selection_dragging) {
            self.updateHover(mouse);
            return;
        }
        const point = self.selectionPoint(mouse, true) orelse return;
        if (self.selection_focus) |focus| {
            if (focus.row != point.row or focus.offset != point.offset) {
                self.selection_moved = true;
            }
        }
        self.selection_focus = point;
        self.hover_placed = null;
        self.vx.setMouseShape(.text);
    }

    fn handleMouseRelease(self: *Viewer, mouse: Mouse) void {
        if (!self.selection_dragging) return;
        if (self.selectionPoint(mouse, true)) |point| {
            if (self.selection_focus) |focus| {
                if (focus.row != point.row or focus.offset != point.offset) {
                    self.selection_moved = true;
                }
            }
            self.selection_focus = point;
        }
        self.selection_dragging = false;
        const copy = self.selection_moved and self.hasSelection();
        self.selection_moved = false;
        const pending_link = self.pending_link;
        self.pending_link = null;
        if (copy) {
            self.copySelection();
        } else {
            self.clearSelection();
            if (pending_link) |link| {
                self.followLink(link.link);
                return;
            }
        }
        self.vx.setMouseShape(.default);
        self.updateHover(mouse);
    }

    fn linkAtScreen(self: *Viewer, mouse: Mouse) ?PlacedLink {
        const body = self.bodyHeight();
        if (mouse.row < 0 or mouse.row >= @as(i32, @intCast(body))) return null;
        if (self.outline and mouse.col >= 0 and
            mouse.col < @as(i32, @intCast(self.sidebar_w))) return null;
        const origin = self.sidebarWidth() + self.layout.margin_x;
        if (mouse.col < @as(i32, @intCast(origin)) or
            mouse.col >= @as(i32, @intCast(origin + self.layout.measure))) return null;
        const row_idx = self.scroll + @as(u32, @intCast(mouse.row));
        if (row_idx >= self.layout.rows.len) return null;
        const col: u16 = @intCast(mouse.col - @as(i32, @intCast(origin)));
        return self.placedAt(row_idx, col) orelse self.imageLinkAt(row_idx, col);
    }

    fn selectionPoint(self: *Viewer, mouse: Mouse, clamp: bool) ?SelectionPoint {
        if (self.layout.rows.len == 0) return null;
        const body = self.bodyHeight();
        var row_i: i32 = mouse.row;
        if (row_i < 0 or row_i >= @as(i32, @intCast(body))) {
            if (!clamp) return null;
            row_i = std.math.clamp(row_i, 0, @as(i32, @intCast(body - 1)));
        }
        const origin: i32 = @intCast(self.sidebarWidth() + self.layout.margin_x);
        const end_col = origin + @as(i32, @intCast(self.layout.measure));
        var col_i: i32 = mouse.col;
        if (clamp) {
            col_i = std.math.clamp(col_i, origin, end_col);
        } else if (col_i < origin or col_i > end_col) {
            return null;
        }
        var doc_row = self.scroll + @as(u32, @intCast(row_i));
        if (doc_row >= self.layout.rows.len) {
            if (!clamp) return null;
            doc_row = @intCast(self.layout.rows.len - 1);
        }
        const cells: u16 = @intCast(col_i - origin);
        const row = self.layout.rows[doc_row];
        const col: u16 = if (row.scale > 1) cells / row.scale else cells;
        return .{
            .row = doc_row,
            .offset = plainOffsetAtCol(row, col),
        };
    }

    fn hasSelection(self: *const Viewer) bool {
        const anchor = self.selection_anchor orelse return false;
        const focus = self.selection_focus orelse return false;
        const range = normalizeSelection(anchor, focus);
        if (range.start.row != range.end.row) return true;
        return range.start.offset != range.end.offset;
    }

    fn selectionForRow(self: *const Viewer, row_idx: u32) ?RowSelection {
        const anchor = self.selection_anchor orelse return null;
        const focus = self.selection_focus orelse return null;
        const range = normalizeSelection(anchor, focus);
        if (row_idx < range.start.row or row_idx > range.end.row) return null;
        const plain_len: u32 = @intCast(self.layout.rows[row_idx].plain.len);
        const start: u32 = if (row_idx == range.start.row)
            @min(range.start.offset, plain_len)
        else
            0;
        const end: u32 = if (row_idx == range.end.row)
            @min(range.end.offset, plain_len)
        else
            plain_len;
        if (start >= end) return null;
        return .{ .start = start, .end = end };
    }

    fn clearSelection(self: *Viewer) void {
        self.selection_anchor = null;
        self.selection_focus = null;
        self.selection_dragging = false;
        self.selection_moved = false;
        self.pending_link = null;
    }

    fn copySelection(self: *Viewer) void {
        const anchor = self.selection_anchor orelse return;
        const focus = self.selection_focus orelse return;
        const text = selectionText(self.gpa, self.layout.rows, anchor, focus) catch {
            self.toast(.failure, "Copy failed", .{});
            return;
        };
        defer self.gpa.free(text);
        if (text.len == 0) return;
        self.vx.copyToSystemClipboard(self.tty.writer(), .{ .text = text }, self.gpa) catch |err| {
            self.toast(.failure, "Copy failed: {s}", .{@errorName(err)});
            return;
        };
        const lines = mem.countScalar(u8, text, '\n') + 1;
        if (lines > 1) {
            self.toast(.success, "Copied {d} bytes · {d} lines", .{ text.len, lines });
        } else {
            self.toast(.success, "Copied {d} bytes", .{text.len});
        }
    }

    fn handleMouseOutlineClick(self: *Viewer, mouse: Mouse) void {
        if (mouse.row < 0) return;
        const header: i32 = @intCast(self.outlineHeaderRows());
        if (mouse.row < header) return;
        const headings = self.layout.headings;
        if (headings.len == 0) return;
        const idx = self.outline_top + @as(usize, @intCast(mouse.row - header));
        if (idx >= headings.len) return;
        self.outline_index = idx;
        self.scroll = headings[idx].row;
        self.clampScroll();
        self.leaveOutlineFocus();
    }

    fn handleResize(self: *Viewer, ws: Winsize) bool {
        if (ws.cols == self.width and ws.rows == self.height and
            ws.x_pixel == self.pixel_w and ws.y_pixel == self.pixel_h)
        {
            return false;
        }
        self.vx.resize(self.gpa, self.tty.writer(), ws) catch return false;
        self.width = ws.cols;
        self.height = ws.rows;
        self.pixel_w = ws.x_pixel;
        self.pixel_h = ws.y_pixel;
        self.cell_w = if (ws.cols > 0 and ws.x_pixel > 0) @max(1, ws.x_pixel / ws.cols) else 8;
        self.cell_h = if (ws.rows > 0 and ws.y_pixel > 0) @max(1, ws.y_pixel / ws.rows) else 16;
        self.relayout(true) catch |err| ignoreErr(err);
        return true;
    }

    fn handleColorReport(self: *Viewer, report: Color.Report) void {
        var changed = false;
        switch (report.kind) {
            .fg => {
                if (!sameRgb(self.probe.fg, report.value)) {
                    self.probe.fg = report.value;
                    changed = true;
                }
            },
            .bg => {
                if (!sameRgb(self.probe.bg, report.value)) {
                    self.probe.bg = report.value;
                    changed = true;
                }
            },
            .index => |idx| {
                if (idx < 16 and !sameRgb(self.probe.palette[idx], report.value)) {
                    self.probe.palette[idx] = report.value;
                    changed = true;
                }
            },
            .cursor => return,
        }
        if (changed) self.theme_dirty = true;
    }

    fn handleColorScheme(self: *Viewer, scheme: Color.Scheme) void {
        _ = scheme;
        const w = self.tty.writer();
        var buf: [1024]u8 = undefined;
        var at: usize = 0;
        const head = "\x1b]10;?\x1b\\\x1b]11;?\x1b\\";
        @memcpy(buf[at..][0..head.len], head);
        at += head.len;
        for (0..16) |idx| {
            const part = mem.print(buf[at..], "\x1b]4;{d};?\x1b\\", .{idx}) catch break;
            at += part.len;
        }
        w.writeAll(buf[0..at]) catch return;
        w.flush() catch |err| ignoreErr(err);
    }

    fn handleTick(self: *Viewer) bool {
        self.advanceAnimations();
        var dirty = false;
        if (self.expireRemote()) dirty = true;
        if (self.remote_cache.pendingCount() > 0) dirty = true;
        if (self.toast_len > 0) {
            if (self.nowMs() > self.toast_until_ms) {
                self.clearToast();
                dirty = true;
            } else {
                const cells = self.toastProgressCells(self.toastInnerWidth());
                if (cells != self.toast_progress_cells) {
                    self.toast_progress_cells = cells;
                    dirty = true;
                }
            }
        }
        if (self.reload_enabled and !self.from_stdin) {
            const changed = if (self.watcher) |*watcher|
                watcher.changed() and self.fileChanged()
            else
                self.fileChanged();
            if (changed) {
                self.reloadSelf(false);
                dirty = true;
            }
        }
        return dirty;
    }

    fn handleEvent(self: *Viewer, event: Event) bool {
        switch (event) {
            .key_press => |key| {
                self.handleKey(key);
                return true;
            },
            .mouse => |mouse| {
                self.handleMouse(mouse);
                return true;
            },
            .mouse_leave => {
                self.hover_placed = null;
                self.vx.setMouseShape(.default);
                return true;
            },
            .winsize => |ws| return self.handleResize(ws),
            .color_report => |report| {
                self.handleColorReport(report);
                return true;
            },
            .color_scheme => |scheme| {
                self.handleColorScheme(scheme);
                return false;
            },
            .focus_in, .focus_out => return false,
            .tick => return self.handleTick(),
            .remote_done => |done| {
                self.finishRemoteSlot(done);
                return true;
            },
            .paste => |text| {
                defer if (self.vx.pasteAllocator()) |alloc| alloc.free(text);
                self.handlePaste(text);
                return true;
            },
            .cap_kitty_graphics => return true,
        }
    }

    // ---- rendering ----

    fn hyperlinkFor(self: *const Viewer, link: u32) vaxis.Cell.Hyperlink {
        if (link == no_link or link >= self.doc.links.len) return .{};
        return switch (self.doc.links[link].target) {
            .external => |url| .{ .uri = url },
            else => .{},
        };
    }

    fn applyMatchStyle(self: *const Viewer, style: Style, current: bool) Style {
        var s = style;
        const bg = if (current) self.theme.match_current_bg else self.theme.match_bg;
        if (!Color.eql(bg, .default)) {
            s.bg = bg;
        } else {
            s.reverse = true;
        }
        if (current) s.bold = true;
        return s;
    }

    fn linkHoverStyle(self: *const Viewer, style: Style) Style {
        var s = style;
        if (!Color.eql(self.theme.link_bg, .default)) {
            s.bg = self.theme.link_bg;
        } else {
            s.bold = true;
        }
        return s;
    }
    fn applySelectionStyle(self: *const Viewer, style: Style) Style {
        var s = style;
        if (!Color.eql(self.theme.selection_bg, .default)) {
            s.bg = self.theme.selection_bg;
        } else {
            s.reverse = true;
        }
        return s;
    }

    fn appendSpanSegments(
        self: *Viewer,
        segs: *std.ArrayList(Segment),
        frame: Allocator,
        span: Span,
        style: Style,
        link: vaxis.Cell.Hyperlink,
        row_matches: []const Match,
        selection: ?RowSelection,
    ) Allocator.Error!void {
        const span_start: u32 = span.plain_offset;
        const span_end: u32 = span_start + @as(u32, @intCast(span.text.len));
        if (selection) |sel| {
            if (sel.end > span_start and sel.start < span_end) {
                const local_start: usize = @intCast(@max(sel.start, span_start) - span_start);
                const local_end: usize = @intCast(@min(sel.end, span_end) - span_start);
                if (local_start > 0) {
                    try self.appendMatchSegments(
                        segs,
                        frame,
                        span.text[0..local_start],
                        span_start,
                        style,
                        link,
                        row_matches,
                    );
                }
                if (local_end > local_start) {
                    try self.appendMatchSegments(
                        segs,
                        frame,
                        span.text[local_start..local_end],
                        span_start + @as(u32, @intCast(local_start)),
                        self.applySelectionStyle(style),
                        link,
                        row_matches,
                    );
                }
                if (local_end < span.text.len) {
                    try self.appendMatchSegments(
                        segs,
                        frame,
                        span.text[local_end..],
                        span_start + @as(u32, @intCast(local_end)),
                        style,
                        link,
                        row_matches,
                    );
                }
                return;
            }
        }
        try self.appendMatchSegments(
            segs,
            frame,
            span.text,
            span_start,
            style,
            link,
            row_matches,
        );
    }

    fn appendMatchSegments(
        self: *Viewer,
        segs: *std.ArrayList(Segment),
        frame: Allocator,
        text: []const u8,
        plain_start: u32,
        style: Style,
        link: vaxis.Cell.Hyperlink,
        row_matches: []const Match,
    ) Allocator.Error!void {
        if (text.len == 0) return;
        if (row_matches.len == 0) {
            try segs.append(frame, .{ .text = text, .style = style, .link = link });
            return;
        }
        const span_start = plain_start;
        const span_end = span_start + @as(u32, @intCast(text.len));
        var at: usize = 0;
        for (row_matches) |m| {
            if (m.end <= span_start) continue;
            if (m.start >= span_end) break;
            const ms = @max(m.start, span_start);
            const me = @min(m.end, span_end);
            const local_start: usize = @intCast(ms - span_start);
            const local_end: usize = @intCast(me - span_start);
            if (local_start > at) {
                try segs.append(frame, .{
                    .text = text[at..local_start],
                    .style = style,
                    .link = link,
                });
                at = local_start;
            }
            if (local_end > at) {
                const current = self.matches.items.len > 0 and
                    m.row == self.matches.items[self.search_index].row and
                    m.start == self.matches.items[self.search_index].start;
                try segs.append(frame, .{
                    .text = text[at..local_end],
                    .style = self.applyMatchStyle(style, current),
                    .link = link,
                });
                at = local_end;
            }
        }
        if (at < text.len) {
            try segs.append(frame, .{ .text = text[at..], .style = style, .link = link });
        }
    }

    fn draw(self: *Viewer) void {
        const win = self.vx.window();
        win.clear();
        win.hideCursor();
        win.setCursorShape(.default);
        _ = self.frame_arena.reset(.retain_capacity);
        const frame = self.frame_arena.allocator();
        self.sidebar_w = self.sidebarWidth();
        const origin_base: u16 = self.sidebar_w;
        const origin_x: u16 = origin_base + self.layout.margin_x;
        const body_h = self.bodyHeight();
        self.draw_match_cursor = 0;
        const searching = self.searchVisible();
        var yi: u16 = 0;
        while (yi < body_h) : (yi += 1) {
            const row_idx = self.scroll + yi;
            if (row_idx >= self.layout.rows.len) break;
            self.drawRow(win, frame, row_idx, yi, origin_x, searching) catch |err| ignoreErr(err);
        }
        if (self.images_enabled and self.mode != .help) {
            self.drawImages(win, origin_x, body_h);
        } else {
            self.pauseKittyAnimations();
        }
        if (self.outline) self.drawOutline(win, body_h) catch |err| ignoreErr(err);
        self.drawFooter(win, frame) catch |err| ignoreErr(err);
        self.drawToast(win);
        if (self.mode == .help) self.drawHelp(win) catch |err| ignoreErr(err);
    }

    fn clearOverlayBackdrop(
        self: *const Viewer,
        win: Window,
        x: u16,
        y: u16,
        w: u16,
        h: u16,
    ) void {
        const x0: u16 = if (x > 0) x - 1 else 0;
        const y0: u16 = if (y > 0) y - 1 else 0;
        const x1: u16 = @min(win.width -| 1, x + w);
        const y1: u16 = @min(win.height -| 1, y + h);
        var yy: u16 = y0;
        while (yy <= y1) : (yy += 1) {
            var xx: u16 = x0;
            while (xx <= x1) : (xx += 1) {
                const cell = win.readCell(xx, yy) orelse continue;
                win.writeCell(xx, yy, .{
                    .char = .{ .grapheme = " ", .width = 1 },
                    .style = .{ .bg = cell.style.bg },
                });
            }
        }
        _ = self;
    }

    fn writeOverlayShadowCell(
        self: *const Viewer,
        win: Window,
        x: u16,
        y: u16,
        glyph: []const u8,
    ) void {
        const cell = win.readCell(x, y) orelse return;
        const base: [3]u8 = switch (cell.style.bg) {
            .rgb => |rgb| rgb,
            .index => |idx| self.theme.paletteRgb(idx),
            .default => if (self.theme.has_bg) self.theme.bg else return,
        };
        const percent: u16 = if (self.theme.dark) 25 else 8;
        const shadow = theme_mod.mix(base, .{ 0, 0, 0 }, percent);
        win.writeCell(x, y, .{
            .char = .{ .grapheme = glyph, .width = 1 },
            .style = .{ .fg = .{ .rgb = shadow }, .bg = .{ .rgb = base } },
        });
    }

    fn drawOverlayShadow(self: *const Viewer, win: Window, x: u16, y: u16, w: u16, h: u16) void {
        const right = x + w;
        const bottom = y + h;
        if (right < win.width) {
            var yy: u16 = y +| 1;
            const end = @min(win.height -| 1, bottom -| 1);
            while (yy <= end) : (yy += 1) {
                self.writeOverlayShadowCell(win, right, yy, "▌");
            }
        }
        if (bottom < win.height) {
            var xx: u16 = x +| 1;
            const end = @min(win.width -| 1, right -| 1);
            while (xx <= end) : (xx += 1) {
                self.writeOverlayShadowCell(win, xx, bottom, "▀");
            }
        }
        if (right < win.width and bottom < win.height) {
            self.writeOverlayShadowCell(win, right, bottom, "▘");
        }
    }

    fn drawToast(self: *const Viewer, win: Window) void {
        if (!self.toastActive() or self.mode == .help) return;
        if (win.width < 24 or win.height < 6) return;
        const cap: u16 = @min(win.width - 4, toast_max_width);
        const text = sliceToWidth(self.toastText(), cap -| 6);
        const w = toastOuterWidth(win.width, layout_mod.displayWidth(text));
        const h: u16 = 3;
        const x: u16 = win.width - w - 2;
        const y: u16 = if (win.height > h + 4) win.height - h - 4 else 0;
        const fg = self.toastFg(self.toast_kind);
        const bg = self.toastBg(self.toast_kind);
        self.clearOverlayBackdrop(win, x, y, w, h);
        self.drawOverlayShadow(win, x, y, w, h);
        const panel = win.child(.{
            .x_off = @intCast(x),
            .y_off = @intCast(y),
            .width = w,
            .height = h,
            .border = .{ .where = .all, .style = .{ .fg = fg, .bg = bg } },
        });
        panel.fill(.{
            .char = .{ .grapheme = " ", .width = 1 },
            .style = .{ .bg = bg },
        });
        const segs = [_]Segment{
            .{ .text = " ", .style = .{ .bg = bg } },
            .{ .text = toastIcon(self.toast_kind), .style = .{ .fg = fg, .bold = true, .bg = bg } },
            .{ .text = " ", .style = .{ .bg = bg } },
            .{ .text = text, .style = .{ .bg = bg } },
        };
        _ = panel.print(&segs, .{ .wrap = .none });
        self.drawToastProgress(win, x, y + h - 1, w, fg, bg);
    }

    fn drawToastProgress(
        self: *const Viewer,
        win: Window,
        x: u16,
        y: u16,
        w: u16,
        fg: Color,
        bg: Color,
    ) void {
        const inner = if (w > 2) w - 2 else 0;
        const filled = self.toastProgressCells(inner);
        var col: u16 = 0;
        while (col < inner) : (col += 1) {
            const on = col < filled;
            win.writeCell(x + 1 + col, y, .{
                .char = .{ .grapheme = if (on) "━" else "─", .width = 1 },
                .style = .{ .fg = if (on) fg else self.theme.border, .bg = bg },
            });
        }
    }

    fn drawRow(
        self: *Viewer,
        win: Window,
        frame: Allocator,
        row_idx: u32,
        y: u16,
        origin_x: u16,
        searching: bool,
    ) Allocator.Error!void {
        const row = self.layout.rows[row_idx];
        if (row.spans.len == 0) return;
        var row_matches: []const Match = &.{};
        if (searching and self.matches.items.len > 0) {
            while (self.draw_match_cursor < self.matches.items.len and
                self.matches.items[self.draw_match_cursor].row < row_idx)
            {
                self.draw_match_cursor += 1;
            }
            const start = self.draw_match_cursor;
            while (self.draw_match_cursor < self.matches.items.len and
                self.matches.items[self.draw_match_cursor].row == row_idx)
            {
                self.draw_match_cursor += 1;
            }
            row_matches = self.matches.items[start..self.draw_match_cursor];
        }
        var segs: std.ArrayList(Segment) = .empty;
        const selection = self.selectionForRow(row_idx);
        var col: u16 = 0;
        for (row.spans) |span| {
            const w = span.width;
            if (w == 0) continue;
            var style = self.layout.styles[span.style];
            const hovered = spanHighlighted(self.hover_placed, row_idx, col, w);
            const focused = spanHighlighted(self.focus_placed, row_idx, col, w);
            if (hovered or focused) style = self.linkHoverStyle(style);
            const link = self.hyperlinkFor(span.link);
            if (span.plain_offset == no_plain) {
                try segs.append(frame, .{ .text = span.text, .style = style, .link = link });
            } else {
                try self.appendSpanSegments(
                    &segs,
                    frame,
                    span,
                    style,
                    link,
                    row_matches,
                    selection,
                );
            }
            col += w;
        }
        if (segs.items.len == 0) return;
        const scale: u3 = if (row.scale > 1 and self.vx.caps.scaled_text and
            @as(u32, y) + row.scale <= self.bodyHeight()) row.scale else 1;
        self.printRowSegments(win, segs.items, scale, origin_x, y);
    }

    fn printRowSegments(
        self: *const Viewer,
        win: Window,
        segs: []const Segment,
        scale: u3,
        origin_x: u16,
        y: u16,
    ) void {
        _ = self;
        if (scale <= 1) {
            _ = win.print(segs, .{ .row_offset = y, .col_offset = origin_x, .wrap = .none });
            return;
        }
        const stretch: u16 = scale;
        var col: u16 = 0;
        for (segs) |seg| {
            var iter = vaxis.unicode.graphemeIterator(seg.text);
            while (iter.next()) |g| {
                const bytes = seg.text[g.start .. g.start + g.len];
                const w = layout_mod.displayWidth(bytes);
                if (w == 0) continue;
                win.writeCell(origin_x + col * stretch, y, .{
                    .char = .{ .grapheme = bytes, .width = @intCast(@min(w, 255)) },
                    .style = seg.style,
                    .link = seg.link,
                    .scale = .{ .scale = scale },
                });
                col += w;
            }
        }
    }

    fn spanHighlighted(placed: ?PlacedLink, row: u32, col: u16, width: u16) bool {
        const p = placed orelse return false;
        if (p.row != row) return false;
        return col < p.col + p.width and col + width > p.col;
    }

    fn findImageEntry(self: *Viewer, image_index: u32) ?*ImageEntry {
        for (self.images.items) |*entry| {
            if (entry.index == image_index) return entry;
        }
        const gop = self.images.addOne(self.gpa) catch return null;
        gop.* = .{ .index = image_index };
        return gop;
    }

    fn clearImageCache(self: *Viewer) void {
        for (self.images.items) |*entry| self.freeImageEntry(entry);
        self.images.clearRetainingCapacity();
        self.updateTickInterval();
    }

    fn releaseKitty(self: *Viewer, entry: *ImageEntry) void {
        if (entry.kitty_animation) |*animation| {
            animation.stream.deinit();
            self.gpa.free(animation.previous);
            entry.kitty_animation = null;
        }
        if (entry.kitty_id != 0) {
            self.vx.freeImage(self.tty.writer(), entry.kitty_id);
            entry.kitty_id = 0;
        }
        entry.kitty_animated = false;
        entry.kitty_running = false;
        entry.kitty_visible = false;
        entry.kitty_loops = 1;
    }

    fn freeImageEntry(self: *Viewer, entry: *ImageEntry) void {
        if (entry.decoded) |*decoded| decoded.deinit();
        if (entry.half_pixels) |pixels| self.gpa.free(pixels);
        self.releaseKitty(entry);
    }

    fn hasPendingAnimations(self: *const Viewer) bool {
        for (self.images.items) |entry| {
            if (entry.kitty_animation != null) return true;
        }
        return false;
    }

    fn updateTickInterval(self: *Viewer) void {
        if (self.tick_interval) |interval| {
            interval.store(if (self.hasPendingAnimations()) 16 else 100, .release);
        }
    }

    fn ensureDecoded(self: *Viewer, entry: *ImageEntry) bool {
        if (entry.decoded != null) return true;
        if (entry.failed) return false;
        const ref = &self.doc.images[entry.index];
        const fg = self.theme.fg;
        const current_color: u32 = 0xff000000 |
            (@as(u32, fg[0]) << 16) |
            (@as(u32, fg[1]) << 8) |
            @as(u32, fg[2]);
        entry.decoded = Imaging.decode(
            self.gpa,
            self.io,
            ref,
            current_color,
            self.theme.dark,
            &self.remote_cache,
        ) catch {
            entry.failed = true;
            return false;
        };
        return true;
    }

    fn encodeKittyFrame(
        self: *Viewer,
        pixels: []const u8,
        src_w: u32,
        src_h: u32,
        px_w: u16,
        px_h: u16,
    ) ![]u8 {
        const scaled = try Imaging.scaleFit(
            self.gpa,
            pixels,
            src_w,
            src_h,
            px_w,
            px_h,
            self.theme.bg,
        );
        defer self.gpa.free(scaled);
        return self.encodeKittyScaledRegion(scaled, px_w, .{
            .x = 0,
            .y = 0,
            .w = px_w,
            .h = px_h,
        });
    }

    fn encodeKittyScaledRegion(
        self: *Viewer,
        scaled: []const u8,
        image_w: u32,
        rect: PixelRect,
    ) ![]u8 {
        const rgb_len: usize = @as(usize, rect.w) * @as(usize, rect.h) * 3;
        const rgb = try self.gpa.alloc(u8, rgb_len);
        defer self.gpa.free(rgb);
        const bg = self.theme.bg;
        var y: u32 = 0;
        while (y < rect.h) : (y += 1) {
            var x: u32 = 0;
            while (x < rect.w) : (x += 1) {
                const src = (@as(usize, rect.y + y) * image_w + (rect.x + x)) * 4;
                const dst = (@as(usize, y) * rect.w + x) * 3;
                if (src + 4 > scaled.len) {
                    rgb[dst..][0..3].* = .{ 0, 0, 0 };
                    continue;
                }
                const alpha: u32 = scaled[src + 3];
                if (alpha == 255) {
                    rgb[dst] = scaled[src];
                    rgb[dst + 1] = scaled[src + 1];
                    rgb[dst + 2] = scaled[src + 2];
                } else {
                    for (0..3) |c| {
                        const value: u32 = scaled[src + c];
                        const base: u32 = bg[c];
                        rgb[dst + c] = @intCast(
                            (value * alpha + base * (255 - alpha)) / 255,
                        );
                    }
                }
            }
        }
        const zmax = compress.zlib.encode.maxCompressedLength(rgb.len);
        const zbuf = try self.gpa.alloc(u8, zmax);
        defer self.gpa.free(zbuf);
        const zlen = try compress.zlib.encode.compress(rgb, zbuf, .{});
        const payload = zbuf[0..zlen];
        const b64_len = stdx.base64.standard.encodedLen(payload.len);
        const b64 = try self.gpa.alloc(u8, b64_len);
        errdefer self.gpa.free(b64);
        _ = stdx.base64.standard.encode(b64, payload);
        return b64;
    }

    fn changedRect(
        previous: []const u8,
        current: []const u8,
        width: u32,
        height: u32,
    ) PixelRect {
        var min_x: u32 = width;
        var min_y: u32 = height;
        var max_x: u32 = 0;
        var max_y: u32 = 0;
        var found = false;
        var y: u32 = 0;
        while (y < height) : (y += 1) {
            const row = @as(usize, y) * width * 4;
            var x: u32 = 0;
            while (x < width) : (x += 1) {
                const offset = row + @as(usize, x) * 4;
                const a: u32 = @bitCast(previous[offset..][0..4].*);
                const b: u32 = @bitCast(current[offset..][0..4].*);
                if (a == b) continue;
                if (x < min_x) min_x = x;
                if (x > max_x) max_x = x;
                if (y < min_y) min_y = y;
                if (y > max_y) max_y = y;
                found = true;
            }
        }
        if (!found) return .{ .x = 0, .y = 0, .w = 1, .h = 1 };
        return .{
            .x = min_x,
            .y = min_y,
            .w = max_x - min_x + 1,
            .h = max_y - min_y + 1,
        };
    }

    fn kittyStorageLimit(self: *const Viewer) u64 {
        if (self.env.get("SKINK_KITTY_STORAGE_BYTES")) |value| {
            const trimmed = mem.trim(u8, value, " \t\r\n");
            if (std.fmt.parseInt(u64, trimmed, 10)) |limit| {
                if (limit > 0) return limit;
            } else |_| {}
        }
        if (self.env.get("REX_SESSION") != null or
            self.env.get("REX_SERVER") != null or
            self.env.get("REX_BLOCK") != null) return 10_000_000;
        if (self.env.get("TERM_PROGRAM")) |program| {
            if (mem.eql(u8, program, "rex")) return 10_000_000;
            if (mem.eql(u8, program, "kitty") or mem.eql(u8, program, "ghostty")) {
                return 320_000_000;
            }
        }
        if (self.env.get("KITTY_WINDOW_ID") != null or
            self.env.get("GHOSTTY_RESOURCES_DIR") != null) return 320_000_000;
        if (self.env.get("TERM")) |term| {
            if (mem.eql(u8, term, "xterm-kitty")) return 320_000_000;
            if (mem.find(u8, term, "rex") != null) return 10_000_000;
        }
        return 10_000_000;
    }

    fn maxAnimationFrames(
        self: *const Viewer,
        img: PlacedImage,
        px_w: u16,
        px_h: u16,
    ) u32 {
        const limit = self.kittyStorageLimit();
        const frame_bytes: u64 = @as(u64, px_w) * px_h * 4;
        if (frame_bytes == 0) return 1;
        var reserved: u64 = 0;
        for (self.layout.images) |other| {
            if (other.image == img.image) continue;
            const width = @as(u64, other.cols) * self.cell_w;
            const height = @as(u64, other.rows) * self.cell_h;
            reserved +|= width * height * 4;
        }
        if (reserved >= limit) return 1;
        const count = (limit - reserved) / frame_bytes;
        if (count == 0) return 1;
        if (count > 1024) return 1024;
        return @intCast(count);
    }

    fn startKittyAnimation(
        self: *Viewer,
        entry: *ImageEntry,
        img: PlacedImage,
        px_w: u16,
        px_h: u16,
    ) bool {
        const ref = &self.doc.images[entry.index];
        const stream = Imaging.Animation.open(
            self.gpa,
            self.io,
            ref,
            self.theme.dark,
            &self.remote_cache,
        ) catch return false;
        const first = (stream.next() catch {
            stream.deinit();
            return false;
        }) orelse {
            stream.deinit();
            return false;
        };
        const scaled = Imaging.scaleFit(
            self.gpa,
            first.pixels,
            first.width,
            first.height,
            px_w,
            px_h,
            self.theme.bg,
        ) catch {
            stream.deinit();
            return false;
        };
        const encoded = self.encodeKittyScaledRegion(scaled, px_w, .{
            .x = 0,
            .y = 0,
            .w = px_w,
            .h = px_h,
        }) catch {
            self.gpa.free(scaled);
            stream.deinit();
            return false;
        };
        defer self.gpa.free(encoded);
        const id = self.vx.next_img_id;
        self.vx.next_img_id += 1;
        const writer = self.tty.writer();
        self.writeKittyTransmit(id, px_w, px_h, encoded) catch {
            self.vx.freeImage(writer, id);
            self.gpa.free(scaled);
            stream.deinit();
            return false;
        };
        entry.kitty_id = id;
        entry.kitty_px_w = px_w;
        entry.kitty_px_h = px_h;
        entry.kitty_cols = img.cols;
        entry.kitty_rows = img.rows;
        entry.kitty_bg = self.theme.bg;
        entry.kitty_animated = false;
        entry.kitty_running = false;
        entry.kitty_visible = true;
        entry.kitty_loops = 1;
        const max_frames = self.maxAnimationFrames(img, px_w, px_h);
        if (max_frames <= 1) {
            self.gpa.free(scaled);
            stream.deinit();
            entry.kitty_animation = null;
        } else {
            entry.kitty_animation = .{
                .stream = stream,
                .previous = scaled,
                .max_frames = max_frames,
                .total_ms = first.duration_ms,
            };
        }
        writer.flush() catch |err| ignoreErr(err);
        self.updateTickInterval();
        return true;
    }

    fn finishKittyAnimation(self: *Viewer, entry: *ImageEntry, animated: bool) void {
        if (entry.kitty_animation) |*animation| {
            animation.stream.deinit();
            self.gpa.free(animation.previous);
            entry.kitty_animation = null;
        }
        if (!animated) {
            entry.kitty_animated = false;
            entry.kitty_running = false;
            entry.kitty_loops = 1;
        }
        self.updateTickInterval();
    }

    fn stepKittyAnimation(self: *Viewer, entry: *ImageEntry) bool {
        const animation = &entry.kitty_animation.?;
        if (animation.phase == .planning) {
            const next = animation.stream.next() catch {
                self.finishKittyAnimation(entry, false);
                return false;
            };
            const frame = next orelse {
                const ref = &self.doc.images[entry.index];
                const reopened = Imaging.Animation.open(
                    self.gpa,
                    self.io,
                    ref,
                    self.theme.dark,
                    &self.remote_cache,
                ) catch {
                    self.finishKittyAnimation(entry, false);
                    return false;
                };
                animation.stream.deinit();
                animation.stream = reopened;
                animation.phase = .sampling;
                animation.elapsed_ms = 0;
                animation.prev_start_ms = 0;
                animation.next_target_index = 1;
                animation.sample_all = animation.changed_count <= animation.max_frames;
                return true;
            };
            if (frame.changed) animation.changed_count +|= 1;
            animation.total_ms +|= frame.duration_ms;
            return true;
        }
        const next = animation.stream.next() catch {
            self.finishKittyAnimation(entry, false);
            return false;
        };
        const frame = next orelse {
            if (animation.frames_sent <= 1) {
                self.finishKittyAnimation(entry, false);
                return false;
            }
            const last_gap = animation.total_ms - animation.prev_start_ms;
            self.writeKittyGap(
                entry.kitty_id,
                animation.frames_sent,
                @intCast(@min(last_gap, std.math.maxInt(u32))),
            ) catch {
                self.finishKittyAnimation(entry, false);
                return false;
            };
            const loops = if (animation.stream.loopCount() == 0)
                1
            else if (animation.stream.loopCount() < std.math.maxInt(u32))
                animation.stream.loopCount() + 1
            else
                std.math.maxInt(u32);
            entry.kitty_animated = true;
            entry.kitty_loops = loops;
            entry.kitty_running = false;
            if (entry.kitty_visible) {
                self.writeKittyAnimationState(
                    entry.kitty_id,
                    true,
                    loops,
                ) catch {
                    self.finishKittyAnimation(entry, false);
                    return false;
                };
                entry.kitty_running = true;
            }
            self.finishKittyAnimation(entry, true);
            return false;
        };
        const start = animation.elapsed_ms;
        animation.elapsed_ms +|= frame.duration_ms;
        if (frame.index == 0 or !frame.changed) return true;
        var select = animation.sample_all;
        if (!select and animation.next_target_index < animation.max_frames) {
            const target = (animation.total_ms * animation.next_target_index) /
                animation.max_frames;
            if (start >= target) {
                select = true;
                while (animation.next_target_index < animation.max_frames) {
                    animation.next_target_index += 1;
                    const next_target = (animation.total_ms *
                        animation.next_target_index) / animation.max_frames;
                    if (next_target > start) break;
                }
            }
        }
        if (!select or animation.frames_sent >= animation.max_frames) return true;
        const gap = start - animation.prev_start_ms;
        self.writeKittyGap(
            entry.kitty_id,
            animation.frames_sent,
            @intCast(@min(gap, std.math.maxInt(u32))),
        ) catch {
            self.finishKittyAnimation(entry, false);
            return false;
        };
        const scaled = Imaging.scaleFit(
            self.gpa,
            frame.pixels,
            frame.width,
            frame.height,
            entry.kitty_px_w,
            entry.kitty_px_h,
            self.theme.bg,
        ) catch {
            self.finishKittyAnimation(entry, false);
            return false;
        };
        const rect = changedRect(
            animation.previous,
            scaled,
            entry.kitty_px_w,
            entry.kitty_px_h,
        );
        const encoded = self.encodeKittyScaledRegion(
            scaled,
            entry.kitty_px_w,
            rect,
        ) catch {
            self.gpa.free(scaled);
            self.finishKittyAnimation(entry, false);
            return false;
        };
        defer self.gpa.free(encoded);
        self.writeKittyFrameRect(
            entry.kitty_id,
            rect,
            animation.frames_sent,
            encoded,
        ) catch {
            self.gpa.free(scaled);
            self.finishKittyAnimation(entry, false);
            return false;
        };
        self.gpa.free(animation.previous);
        animation.previous = scaled;
        animation.prev_start_ms = start;
        animation.frames_sent += 1;
        return true;
    }

    fn advanceAnimations(self: *Viewer) void {
        var wrote = false;
        const start = Io.Timestamp.now(self.io, .awake);
        const budget_ns: i96 = 8_000_000;
        for (self.images.items) |*entry| {
            if (entry.kitty_animation == null) continue;
            while (entry.kitty_animation != null) {
                const more = self.stepKittyAnimation(entry);
                wrote = true;
                if (!more) break;
                if (start.durationTo(Io.Timestamp.now(self.io, .awake)).nanoseconds >= budget_ns) {
                    self.tty.writer().flush() catch |err| ignoreErr(err);
                    self.updateTickInterval();
                    return;
                }
            }
        }
        if (wrote) self.tty.writer().flush() catch |err| ignoreErr(err);
        self.updateTickInterval();
    }

    fn ensureKitty(self: *Viewer, entry: *ImageEntry, img: PlacedImage) bool {
        if (!self.vx.caps.kitty_graphics) return false;
        const px_w: u16 = @intCast(@min(@as(u32, img.cols) * self.cell_w, 4096));
        const px_h: u16 = @intCast(@min(@as(u32, img.rows) * self.cell_h, 4096));
        const same_size = entry.kitty_cols == img.cols and entry.kitty_rows == img.rows and
            entry.kitty_px_w == px_w and entry.kitty_px_h == px_h;
        const same_bg = mem.eql(u8, &entry.kitty_bg, &self.theme.bg);
        if (entry.kitty_id != 0 and same_size and same_bg) return true;
        if (entry.kitty_id != 0 or entry.kitty_animation != null) {
            self.releaseKitty(entry);
        }
        const ref = &self.doc.images[entry.index];
        if (Imaging.isGif(self.io, ref, self.theme.dark, &self.remote_cache)) {
            if (self.startKittyAnimation(entry, img, px_w, px_h)) return true;
        }
        if (!self.ensureDecoded(entry)) return false;
        const decoded = &entry.decoded.?;
        const encoded = self.encodeKittyFrame(
            decoded.pixels,
            decoded.width,
            decoded.height,
            px_w,
            px_h,
        ) catch return false;
        defer self.gpa.free(encoded);
        const id = self.vx.next_img_id;
        self.vx.next_img_id += 1;
        self.writeKittyTransmit(id, px_w, px_h, encoded) catch {
            self.vx.freeImage(self.tty.writer(), id);
            return false;
        };
        self.tty.writer().flush() catch |err| ignoreErr(err);
        entry.kitty_id = id;
        entry.kitty_px_w = px_w;
        entry.kitty_px_h = px_h;
        entry.kitty_cols = img.cols;
        entry.kitty_rows = img.rows;
        entry.kitty_bg = self.theme.bg;
        entry.kitty_animated = false;
        entry.kitty_running = false;
        entry.kitty_visible = true;
        entry.kitty_loops = 1;
        entry.kitty_animation = null;
        return true;
    }

    fn writeKittyTransmit(
        self: *Viewer,
        id: u32,
        width: u16,
        height: u16,
        encoded: []const u8,
    ) !void {
        const cmd: vaxis.graphics.kitty.Command = .{
            .op = .{ .transmit = .{
                .format = .rgb,
                .medium = .direct,
                .width = width,
                .height = height,
                .compression = .zlib,
            } },
            .image_id = id,
            .quiet = .all,
            .tmux = self.vx.tmux,
        };
        try cmd.writeChunked(self.tty.writer(), encoded);
    }

    fn writeKittyFrameRect(
        self: *Viewer,
        id: u32,
        rect: PixelRect,
        previous_frame: u32,
        encoded: []const u8,
    ) !void {
        const cmd: vaxis.graphics.kitty.Command = .{
            .op = .{ .frame = .{
                .transmission = .{
                    .format = .rgb,
                    .medium = .direct,
                    .width = rect.w,
                    .height = rect.h,
                    .compression = .zlib,
                },
                .x = rect.x,
                .y = rect.y,
                .base_frame = previous_frame,
                .overwrite = true,
            } },
            .image_id = id,
            .quiet = .all,
            .tmux = self.vx.tmux,
        };
        try cmd.writeChunked(self.tty.writer(), encoded);
    }

    fn writeKittyGap(
        self: *Viewer,
        id: u32,
        frame_index: u32,
        gap_ms: u32,
    ) !void {
        const gap: i32 = @intCast(@min(@max(gap_ms, 1), std.math.maxInt(i32)));
        const cmd: vaxis.graphics.kitty.Command = .{
            .op = .{ .animate = .{ .frame = frame_index, .gap = gap } },
            .image_id = id,
            .tmux = self.vx.tmux,
        };
        try cmd.write(self.tty.writer(), null);
    }

    fn writeKittyAnimationState(
        self: *Viewer,
        id: u32,
        running: bool,
        loops: u32,
    ) !void {
        const animate: vaxis.graphics.kitty.Animation = if (running)
            .{ .state = .loop, .loops = loops }
        else
            .{ .state = .stop };
        const cmd: vaxis.graphics.kitty.Command = .{
            .op = .{ .animate = animate },
            .image_id = id,
            .tmux = self.vx.tmux,
        };
        try cmd.write(self.tty.writer(), null);
    }

    fn syncKittyAnimations(self: *Viewer) void {
        for (self.images.items) |*entry| {
            if (!entry.kitty_animated or entry.kitty_id == 0) continue;
            if (entry.kitty_running == entry.kitty_visible) continue;
            self.writeKittyAnimationState(
                entry.kitty_id,
                entry.kitty_visible,
                entry.kitty_loops,
            ) catch continue;
            entry.kitty_running = entry.kitty_visible;
        }
    }

    fn pauseKittyAnimations(self: *Viewer) void {
        for (self.images.items) |*entry| entry.kitty_visible = false;
        self.syncKittyAnimations();
    }

    fn ensureHalf(self: *Viewer, entry: *ImageEntry, img: PlacedImage) bool {
        const target_w: u32 = img.cols;
        const target_h: u32 = @as(u32, img.rows) * 2;
        const same = entry.half_cols == img.cols and entry.half_rows == img.rows;
        if (entry.half_pixels != null and same) return true;
        if (!self.ensureDecoded(entry)) return false;
        const decoded = &entry.decoded.?;
        const scaled = Imaging.scaleFitAspect(
            self.gpa,
            decoded.pixels,
            decoded.width,
            decoded.height,
            target_w,
            target_h,
            @as(u64, decoded.width) * self.cell_h,
            @as(u64, decoded.height) * self.cell_w * 2,
            self.theme.bg,
        ) catch return false;
        if (entry.half_pixels) |old| self.gpa.free(old);
        entry.half_pixels = scaled;
        entry.half_cols = img.cols;
        entry.half_rows = img.rows;
        return true;
    }

    fn drawImages(self: *Viewer, win: Window, origin_x: u16, body_h: u16) void {
        for (self.images.items) |*entry| entry.kitty_visible = false;
        if (self.layout.images.len == 0) {
            self.syncKittyAnimations();
            return;
        }
        const view_top = self.scroll;
        const view_bot = self.scroll + body_h;
        for (self.layout.images) |img| {
            const img_top = img.row;
            const img_bot = img.row + img.rows;
            if (img_bot <= view_top or img_top >= view_bot) continue;
            const entry = self.findImageEntry(img.image) orelse continue;
            const top_visible = @max(img_top, view_top);
            const bot_visible = @min(img_bot, view_bot);
            if (top_visible >= bot_visible) continue;
            const vis_rows: u16 = @intCast(bot_visible - top_visible);
            const screen_y: u16 = @intCast(top_visible - view_top);
            const screen_x: u16 = origin_x + img.x;
            if (screen_x >= win.width or screen_y >= win.height) continue;
            if (self.vx.caps.kitty_graphics) {
                if (!self.ensureKitty(entry, img)) {
                    self.drawImagePlaceholder(win, img, screen_x, screen_y);
                    continue;
                }
                entry.kitty_visible = true;
                const crop_rows: u32 = top_visible - img_top;
                const crop_y: u16 = @intCast(@min(crop_rows * self.cell_h, 65535));
                const crop_h: u16 = @intCast(@min(@as(u32, vis_rows) * self.cell_h, 65535));
                const vis_cols: u16 = @min(img.cols, win.width - screen_x);
                const vis_h: u16 = @min(vis_rows, win.height - screen_y);
                if (vis_cols == 0 or vis_h == 0) continue;
                const handle = vaxis.Image.init(entry.kitty_id, entry.kitty_px_w, entry.kitty_px_h);
                const child = win.child(.{
                    .x_off = @intCast(screen_x),
                    .y_off = @intCast(screen_y),
                    .width = vis_cols,
                    .height = vis_h,
                });
                handle.draw(child, .{
                    .clip_region = .{ .y = crop_y, .height = crop_h },
                    .size = .{ .rows = vis_h, .cols = vis_cols },
                }) catch |err| ignoreErr(err);
            } else {
                if (!self.ensureHalf(entry, img)) {
                    self.drawImagePlaceholder(win, img, screen_x, screen_y);
                    continue;
                }
                self.drawImageHalf(win, entry, top_visible - img_top, vis_rows, screen_x, screen_y);
            }
        }
        self.syncKittyAnimations();
    }

    fn drawImagePlaceholder(self: *Viewer, win: Window, img: PlacedImage, x: u16, y: u16) void {
        const text = if (img.alt.len > 0) img.alt else "image";
        const label = self.frame_arena.allocator().print("[image: {s}]", .{text}) catch "[image]";
        const clipped = sliceToWidth(label, if (win.width > x) win.width - x else 0);
        const segs = [_]Segment{.{ .text = clipped, .style = .{ .dim = true, .italic = true } }};
        _ = win.print(&segs, .{ .row_offset = y, .col_offset = x, .wrap = .none });
    }

    fn drawImageHalf(
        self: *Viewer,
        win: Window,
        entry: *ImageEntry,
        crop_rows: u32,
        vis_rows: u16,
        screen_x: u16,
        screen_y: u16,
    ) void {
        const pixels = entry.half_pixels orelse return;
        const cols: u32 = entry.half_cols;
        const bg_rgb = self.theme.bg;
        var row: u32 = 0;
        while (row < vis_rows) : (row += 1) {
            const src_row = (crop_rows + row) * 2;
            if (src_row + 1 >= @as(u32, entry.half_rows) * 2) break;
            const out_y = screen_y + @as(u16, @intCast(row));
            if (out_y >= win.height) break;
            var col: u32 = 0;
            while (col < cols and screen_x + col < win.width) : (col += 1) {
                const top_off = (src_row * cols + col) * 4;
                const bot_off = ((src_row + 1) * cols + col) * 4;
                if (bot_off + 4 > pixels.len) break;
                const top = compositePixel(pixels[top_off..][0..4], bg_rgb);
                const bot = compositePixel(pixels[bot_off..][0..4], bg_rgb);
                win.writeCell(screen_x + @as(u16, @intCast(col)), out_y, .{
                    .char = .{ .grapheme = "▀", .width = 1 },
                    .style = .{ .fg = .{ .rgb = top }, .bg = .{ .rgb = bot } },
                });
            }
        }
    }

    fn compositePixel(px: []const u8, bg: [3]u8) [3]u8 {
        const a: u32 = px[3];
        if (a == 255) return .{ px[0], px[1], px[2] };
        var out: [3]u8 = undefined;
        for (0..3) |i| {
            const c: u32 = px[i];
            const b: u32 = bg[i];
            out[i] = @intCast((c * a + b * (255 - a)) / 255);
        }
        return out;
    }

    fn drawOutline(self: *Viewer, win: Window, body_h: u16) !void {
        const sw = self.sidebar_w;
        if (sw == 0) return;
        const full_w = @min(sw, win.width);
        const panel = win.child(.{
            .x_off = 0,
            .y_off = 0,
            .width = full_w,
            .height = @min(body_h, win.height),
        });
        panel.fill(.{
            .char = .{ .grapheme = " ", .width = 1 },
            .style = .{ .bg = self.theme.panel_bg },
        });
        if (sw < win.width) {
            var y: u16 = 0;
            while (y < body_h and y < win.height) : (y += 1) {
                win.writeCell(sw - 1, y, .{
                    .char = .{ .grapheme = "│", .width = 1 },
                    .style = .{ .fg = self.theme.border, .bg = self.theme.panel_bg },
                });
            }
        }
        const headings = self.layout.headings;
        const rows = @min(body_h, win.height);
        const header = self.outlineHeaderRows();
        if (header > 0) self.drawOutlineHeader(panel, full_w);
        const list_rows = rows -| header;
        if (headings.len == 0) {
            const segs = [_]Segment{.{
                .text = " No headings",
                .style = .{ .dim = true, .bg = self.theme.panel_bg },
            }};
            _ = panel.print(&segs, .{ .row_offset = header, .wrap = .none });
            return;
        }
        const max_index = headings.len - 1;
        if (self.outline_index > max_index) self.outline_index = max_index;
        ensureOutlineVisible(self.outline_index, &self.outline_top, list_rows);
        const current_idx = self.nearestHeading(self.scroll);
        var y: u16 = 0;
        while (y < list_rows) : (y += 1) {
            const idx = self.outline_top + y;
            if (idx >= headings.len) break;
            self.drawOutlineRow(panel, headings[idx], idx, y + header, full_w, idx == current_idx);
        }
        self.drawOutlineScrollbar(panel, full_w, header, list_rows, headings.len);
    }

    fn drawOutlineHeader(self: *Viewer, panel: Window, full_w: u16) void {
        const bg = self.theme.panel_bg;
        const title = [_]Segment{.{
            .text = " Outline",
            .style = .{ .fg = self.theme.accent, .bold = true, .bg = bg },
        }};
        _ = panel.print(&title, .{ .wrap = .none });
        const count = self.frame_arena.allocator().print("{d}", .{
            self.layout.headings.len,
        }) catch "";
        const cw = layout_mod.displayWidth(count);
        if (full_w > cw + 3) {
            const seg = [_]Segment{.{ .text = count, .style = .{ .dim = true, .bg = bg } }};
            _ = panel.print(&seg, .{ .col_offset = full_w - cw - 2, .wrap = .none });
        }
        var col: u16 = 1;
        while (col + 1 < full_w) : (col += 1) {
            panel.writeCell(col, 1, .{
                .char = .{ .grapheme = "─", .width = 1 },
                .style = .{ .fg = self.theme.border, .bg = bg },
            });
        }
    }

    fn drawOutlineRow(
        self: *const Viewer,
        panel: Window,
        h: layout_mod.HeadingEntry,
        idx: usize,
        y: u16,
        full_w: u16,
        current: bool,
    ) void {
        const bg = self.theme.panel_bg;
        const selected = idx == self.outline_index and self.outline_focus;
        const indent: u16 = @min(@as(u16, h.level -| 1) * 2, 4);
        var style: Style = .{ .bg = bg };
        if (selected) {
            style.bold = true;
            if (!Color.eql(self.theme.selection_bg, .default)) {
                style.bg = self.theme.selection_bg;
            } else {
                style.reverse = true;
            }
        } else if (current) {
            style.fg = self.theme.accent;
            style.bold = true;
        } else if (h.level == 1) {
            style.bold = true;
        } else if (h.level >= 3) {
            style.dim = true;
        }
        const marker: []const u8 = if (selected) "▸" else if (current) "▌" else " ";
        const marker_style: Style = .{
            .fg = self.theme.accent,
            .bg = style.bg,
            .reverse = style.reverse,
            .bold = selected,
        };
        const text_x = 2 + indent;
        const avail: u16 = if (full_w > text_x + 2) full_w - text_x - 2 else 0;
        const gap = "         "[0 .. 1 + indent];
        const text = sliceToWidth(h.text, avail);
        const segs = [_]Segment{
            .{ .text = marker, .style = marker_style },
            .{ .text = gap, .style = .{ .bg = style.bg, .reverse = style.reverse } },
            .{ .text = text, .style = style },
        };
        _ = panel.print(&segs, .{ .row_offset = y, .col_offset = 0, .wrap = .none });
    }

    fn drawOutlineScrollbar(
        self: *const Viewer,
        panel: Window,
        full_w: u16,
        top: u16,
        list_rows: u16,
        total: usize,
    ) void {
        if (total <= list_rows or list_rows == 0 or full_w < 6) return;
        const x = full_w - 2;
        const bg = self.theme.panel_bg;
        var y: u16 = 0;
        while (y < list_rows) : (y += 1) {
            panel.writeCell(x, top + y, .{
                .char = .{ .grapheme = "│", .width = 1 },
                .style = .{ .fg = self.theme.border, .bg = bg },
            });
        }
        const visible: usize = list_rows;
        const thumb_usize = @max(@as(usize, 1), (visible * visible) / total);
        const thumb: u16 = @intCast(@min(thumb_usize, visible));
        const max_top = total - visible;
        const span = visible - thumb;
        const pos: u16 = if (max_top == 0)
            0
        else
            @intCast((self.outline_top * span) / max_top);
        var i: u16 = 0;
        while (i < thumb) : (i += 1) {
            panel.writeCell(x, top + pos + i, .{
                .char = .{ .grapheme = "┃", .width = 1 },
                .style = .{ .fg = self.theme.accent, .bg = bg },
            });
        }
    }

    fn fillStatusBar(self: *const Viewer, win: Window, y: u16) void {
        if (Color.eql(self.theme.panel_bg, .default)) return;
        const row = win.child(.{ .y_off = @intCast(y), .height = 1 });
        row.fill(.{
            .char = .{ .grapheme = " ", .width = 1 },
            .style = .{ .bg = self.theme.panel_bg },
        });
    }

    fn drawFooter(self: *Viewer, win: Window, frame: Allocator) !void {
        if (self.height < 2) return;
        const y = self.height - 1;
        self.fillStatusBar(win, y);
        if (self.mode == .find) {
            try self.drawFindStatus(win, frame, y);
            return;
        }
        try self.drawNormalStatus(win, frame, y);
    }

    fn drawFindStatus(self: *Viewer, win: Window, frame: Allocator, y: u16) !void {
        const bg = self.theme.panel_bg;
        var segs: std.ArrayList(Segment) = .empty;
        try segs.append(frame, .{
            .text = " /",
            .style = .{ .fg = self.theme.accent, .bold = true, .bg = bg },
        });
        try segs.append(frame, .{ .text = self.query.items, .style = .{ .bg = bg } });
        const result = win.print(segs.items, .{ .row_offset = y, .wrap = .none });
        win.setCursorShape(.beam);
        win.showCursor(@min(result.col, win.width - 1), y);
        if (self.query.items.len == 0 or self.matches.items.len == 0) return;
        const text = frame.print("[{d}/{d}]", .{
            self.search_index + 1,
            self.matches.items.len,
        }) catch "";
        const w = layout_mod.displayWidth(text);
        const avail: u16 = if (win.width > result.col + 3) win.width - result.col - 3 else 0;
        if (w == 0 or w > avail) return;
        const seg = [_]Segment{.{ .text = text, .style = .{ .dim = true, .bg = bg } }};
        _ = win.print(&seg, .{ .row_offset = y, .col_offset = win.width - w - 1, .wrap = .none });
    }

    fn currentSectionName(self: *const Viewer) ?[]const u8 {
        const headings = self.layout.headings;
        if (headings.len == 0) return null;
        const probe = self.scroll + self.bodyHeight() / 2;
        const h = headings[self.nearestHeading(probe)];
        if (h.row > probe) return null;
        if (self.doc.title) |title| {
            if (mem.eql(u8, title, h.text)) return null;
        }
        return h.text;
    }

    fn drawStatusLeft(self: *Viewer, win: Window, frame: Allocator, y: u16) !u16 {
        const bg = self.theme.panel_bg;
        var segs: std.ArrayList(Segment) = .empty;
        try segs.append(frame, .{ .text = " ", .style = .{ .bg = bg } });
        const name = Io.Dir.path.basename(self.doc.path);
        try segs.append(frame, .{ .text = name, .style = .{ .bold = true, .bg = bg } });
        var used: u16 = 1 + layout_mod.displayWidth(name);
        if (self.doc.problems.len > 0) {
            const badge = frame.print(" ▲{d}", .{self.doc.problems.len}) catch "";
            try segs.append(frame, .{
                .text = badge,
                .style = .{ .fg = self.theme.alertFg(.caution), .bold = true, .bg = bg },
            });
            used += layout_mod.displayWidth(badge);
        }
        if (self.currentSectionName()) |section| {
            const limit: u16 = win.width / 2;
            if (limit > used + 6) {
                const clipped = sliceToWidth(section, limit - used - 5);
                const w = layout_mod.displayWidth(clipped);
                if (w > 0) {
                    try segs.append(frame, .{
                        .text = "  ·  ",
                        .style = .{ .dim = true, .bg = bg },
                    });
                    try segs.append(frame, .{
                        .text = clipped,
                        .style = .{ .dim = true, .bg = bg },
                    });
                    used += 5 + w;
                }
            }
        }
        const result = win.print(segs.items, .{ .row_offset = y, .wrap = .none });
        return result.col;
    }

    fn statusContext(self: *Viewer, frame: Allocator) StatusText {
        const bg = self.theme.panel_bg;
        if (self.focus_placed orelse self.hover_placed) |placed| {
            if (placed.link < self.doc.links.len) {
                return .{
                    .text = self.doc.links[placed.link].url,
                    .style = .{ .fg = self.theme.link, .bg = bg },
                };
            }
        }
        if (self.query.items.len > 0 and self.search_active) {
            const text = if (self.matches.items.len == 0)
                frame.print("/{s}  no matches", .{self.query.items}) catch ""
            else
                frame.print("/{s}  [{d}/{d}]", .{
                    self.query.items,
                    self.search_index + 1,
                    self.matches.items.len,
                }) catch "";
            return .{ .text = text, .style = .{ .dim = true, .bg = bg } };
        }
        if (self.remote_cache.pendingCount() > 0) {
            const frames = [_][]const u8{
                "⠋",
                "⠙",
                "⠹",
                "⠸",
                "⠼",
                "⠴",
                "⠦",
                "⠧",
                "⠇",
                "⠏",
            };
            const idx: usize = @intCast(@mod(@divTrunc(self.nowMs(), 100), frames.len));
            const count = self.remote_cache.pendingCount();
            const text = frame.print("{s} loading {d} image{s}", .{
                frames[idx],
                count,
                if (count == 1) "" else "s",
            }) catch "";
            return .{ .text = text, .style = .{ .dim = true, .bg = bg } };
        }
        return .{ .text = "? keys", .style = .{ .dim = true, .bg = bg } };
    }

    fn drawNormalStatus(self: *Viewer, win: Window, frame: Allocator, y: u16) !void {
        const bg = self.theme.panel_bg;
        const left_end = try self.drawStatusLeft(win, frame, y);
        const rows = self.layout.rows.len;
        const body = self.bodyHeight();
        const visible_end: usize = @min(rows, @as(usize, self.scroll) + body);
        const pct: usize = if (rows == 0) 100 else (visible_end * 100) / rows;
        const pct_text = frame.print("{d}%", .{@min(pct, 100)}) catch "";
        const pct_w = layout_mod.displayWidth(pct_text);
        const available: u16 = if (win.width > left_end + 2) win.width - left_end - 2 else 0;
        const bar_w: u16 = if (win.width >= 60 and available >= 8 + pct_w + 3) 8 else 0;
        if (available < pct_w + 1 or win.width <= pct_w + 1) return;
        const progress_w = if (bar_w > 0) bar_w + 1 + pct_w else pct_w;
        const progress_x = win.width - progress_w - 1;
        if (bar_w > 0) {
            const fill: u16 = @intCast(@min(@as(usize, bar_w), (@min(pct, 100) * bar_w) / 100));
            var i: u16 = 0;
            while (i < bar_w) : (i += 1) {
                win.writeCell(progress_x + i, y, .{
                    .char = .{ .grapheme = if (i < fill) "━" else "─", .width = 1 },
                    .style = .{
                        .fg = if (i < fill) self.theme.accent else self.theme.border,
                        .bg = bg,
                    },
                });
            }
        }
        const pct_seg = [_]Segment{.{ .text = pct_text, .style = .{ .dim = true, .bg = bg } }};
        _ = win.print(&pct_seg, .{
            .row_offset = y,
            .col_offset = win.width - pct_w - 1,
            .wrap = .none,
        });
        const ctx = self.statusContext(frame);
        if (ctx.text.len == 0) return;
        const ctx_limit: u16 = if (bar_w > 0) progress_x - 1 else win.width - pct_w - 2;
        if (ctx_limit <= left_end + 2) return;
        const clipped = sliceToWidth(ctx.text, ctx_limit - left_end - 2);
        const w = layout_mod.displayWidth(clipped);
        if (w == 0 or ctx_limit < w) return;
        const seg = [_]Segment{.{ .text = clipped, .style = ctx.style }};
        _ = win.print(&seg, .{ .row_offset = y, .col_offset = ctx_limit - w, .wrap = .none });
    }

    fn drawHelp(self: *Viewer, win: Window) !void {
        if (win.width < 24 or win.height < 8) return;
        const two_col = win.width >= 74;
        const left_h = helpColumnHeight(help_groups[0..2]);
        const right_h = helpColumnHeight(help_groups[2..4]);
        const body_rows: u16 = if (two_col)
            @max(left_h, right_h)
        else
            helpColumnHeight(&help_groups);
        const w: u16 = @min(win.width - 2, if (two_col) @as(u16, 78) else @as(u16, 62));
        const h: u16 = @min(win.height - 2, body_rows + 4);
        const x: u16 = (win.width - w) / 2;
        const y: u16 = (win.height - h) / 2;
        const bg = self.theme.overlay_bg;
        self.clearOverlayBackdrop(win, x, y, w, h);
        self.drawOverlayShadow(win, x, y, w, h);
        const card = win.child(.{
            .x_off = @intCast(x),
            .y_off = @intCast(y),
            .width = w,
            .height = h,
            .border = .{ .where = .all, .style = .{ .fg = self.theme.border, .bg = bg } },
        });
        card.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .bg = bg } });
        const title = [_]Segment{.{ .text = " Keys", .style = .{
            .fg = self.theme.accent,
            .bold = true,
            .bg = bg,
        } }};
        _ = card.print(&title, .{ .wrap = .none });
        const hint_text = "any key closes";
        const hint_w = layout_mod.displayWidth(hint_text);
        if (card.width > hint_w + 10) {
            const hint = [_]Segment{.{ .text = hint_text, .style = .{ .dim = true, .bg = bg } }};
            _ = card.print(&hint, .{ .col_offset = card.width - hint_w - 1, .wrap = .none });
        }
        var col: u16 = 0;
        while (col < card.width) : (col += 1) {
            card.writeCell(col, 1, .{
                .char = .{ .grapheme = "─", .width = 1 },
                .style = .{ .fg = self.theme.border, .bg = bg },
            });
        }
        if (two_col) {
            const col_w = (card.width - 4) / 2;
            self.drawHelpGroups(card, help_groups[0..2], 1, col_w) catch |err| ignoreErr(err);
            self.drawHelpGroups(card, help_groups[2..4], 1 + col_w + 2, col_w) catch |err|
                ignoreErr(err);
        } else {
            self.drawHelpGroups(card, &help_groups, 1, card.width - 2) catch |err| ignoreErr(err);
        }
    }

    fn drawHelpGroups(
        self: *const Viewer,
        card: Window,
        groups: []const HelpGroup,
        x: u16,
        width: u16,
    ) !void {
        const bg = self.theme.overlay_bg;
        const key_col: u16 = @min(11, width / 3);
        const desc_x = x + key_col;
        const desc_w = if (width > key_col) width - key_col else 0;
        var row: u16 = 2;
        for (groups, 0..) |group, gi| {
            if (gi > 0) row += 1;
            const head = [_]Segment{.{
                .text = group.title,
                .style = .{ .bold = true, .dim = true, .bg = bg },
            }};
            _ = card.print(&head, .{ .row_offset = row, .col_offset = x, .wrap = .none });
            row += 1;
            for (group.entries) |entry| {
                const key = sliceToWidth(entry.key, key_col -| 1);
                const desc = sliceToWidth(entry.desc, desc_w);
                const key_seg = [_]Segment{.{
                    .text = key,
                    .style = .{ .fg = self.theme.accent, .bold = true, .bg = bg },
                }};
                const desc_seg = [_]Segment{.{ .text = desc, .style = .{ .bg = bg } }};
                _ = card.print(&key_seg, .{
                    .row_offset = row,
                    .col_offset = x,
                    .wrap = .none,
                });
                _ = card.print(&desc_seg, .{
                    .row_offset = row,
                    .col_offset = desc_x,
                    .wrap = .none,
                });
                row += 1;
            }
        }
    }
};

/// Terminal writes and redraws have no recovery path; a failed one must not
/// take down the viewer.
fn ignoreErr(_: anyerror) void {}

fn sameRgb(a: ?[3]u8, b: [3]u8) bool {
    const value = a orelse return false;
    return value[0] == b[0] and value[1] == b[1] and value[2] == b[2];
}

fn indexOfFold(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var ok = true;
        for (needle, 0..) |nc, j| {
            if (ascii.toLower(haystack[i + j]) != ascii.toLower(nc)) {
                ok = false;
                break;
            }
        }
        if (ok) return i;
    }
    return null;
}

const SelectionRange = struct {
    start: SelectionPoint,
    end: SelectionPoint,
};

fn normalizeSelection(anchor: SelectionPoint, focus: SelectionPoint) SelectionRange {
    if (anchor.row < focus.row or
        (anchor.row == focus.row and anchor.offset <= focus.offset))
    {
        return .{ .start = anchor, .end = focus };
    }
    return .{ .start = focus, .end = anchor };
}

fn byteOffsetForCells(text: []const u8, cells: u16) usize {
    if (cells == 0) return 0;
    var iter = vaxis.unicode.graphemeIterator(text);
    var width: u16 = 0;
    var at: usize = 0;
    while (iter.next()) |g| {
        const bytes = text[g.start .. g.start + g.len];
        const w = layout_mod.displayWidth(bytes);
        if (width + w > cells) break;
        width += w;
        at = g.start + g.len;
    }
    return at;
}

fn plainOffsetAtCol(row: layout_mod.Row, col: u16) u32 {
    var layout_col: u16 = 0;
    var last_end: u32 = 0;
    for (row.spans) |span| {
        if (span.plain_offset != no_plain) {
            const span_end = layout_col +| span.width;
            if (col <= span_end) {
                const cells: u16 = if (col > layout_col) col - layout_col else 0;
                const local: u32 = @intCast(byteOffsetForCells(span.text, cells));
                return span.plain_offset + local;
            }
            last_end = span.plain_offset + @as(u32, @intCast(span.text.len));
        }
        layout_col +|= span.width;
    }
    return last_end;
}

fn selectionText(
    allocator: Allocator,
    rows: []const layout_mod.Row,
    anchor: SelectionPoint,
    focus: SelectionPoint,
) ![]u8 {
    const range = normalizeSelection(anchor, focus);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var row = range.start.row;
    while (row <= range.end.row and row < rows.len) : (row += 1) {
        const plain = rows[row].plain;
        const start: usize = if (row == range.start.row)
            @min(@as(usize, range.start.offset), plain.len)
        else
            0;
        const end: usize = if (row == range.end.row)
            @min(@as(usize, range.end.offset), plain.len)
        else
            plain.len;
        if (row > range.start.row) try out.append(allocator, '\n');
        if (end > start) try out.appendSlice(allocator, plain[start..end]);
    }
    return out.toOwnedSlice(allocator);
}

fn ensureOutlineVisible(index: usize, top: *usize, rows: anytype) void {
    const row_count: usize = @intCast(rows);
    if (row_count == 0) return;
    if (index < top.*) top.* = index;
    if (index >= top.* + row_count) top.* = index - row_count + 1;
}

fn appendClean(buf: []u8, at: *usize, text: []const u8) void {
    for (text) |c| {
        if (at.* >= buf.len) return;
        buf[at.*] = if (c < 0x20 or c == 0x7f) ' ' else c;
        at.* += 1;
    }
}

fn toastOuterWidth(win_w: u16, text_w: u16) u16 {
    const cap: u16 = if (win_w > 4) @min(win_w - 4, toast_max_width) else win_w;
    const want: u16 = @max(text_w + 6, 20);
    return @min(want, cap);
}

fn toastIcon(kind: ToastKind) []const u8 {
    return switch (kind) {
        .info => "●",
        .success => "✓",
        .warning => "▲",
        .failure => "✗",
    };
}

fn sliceToWidth(text: []const u8, max_w: u16) []const u8 {
    if (max_w == 0) return "";
    var iter = vaxis.unicode.graphemeIterator(text);
    var width: u16 = 0;
    var end: usize = 0;
    while (iter.next()) |g| {
        const bytes = text[g.start .. g.start + g.len];
        const w = layout_mod.displayWidth(bytes);
        if (width + w > max_w) break;
        width += w;
        end = g.start + g.len;
    }
    return text[0..end];
}

pub fn run(gpa: Allocator, io: Io, env: *std.process.Environ.Map, opts: Options) !void {
    var tty = Tty.init(io, opts.tty_buffer) catch |err| switch (err) {
        error.FileNotFound => return error.NotATerminal,
        else => return err,
    };
    defer tty.deinit();

    const probe = theme_mod.probeResult(&tty);
    const theme: Theme = .fromProbe(probe);

    var vx = try vaxis.init(io, gpa, env, .{});
    vx.setPasteAllocator(gpa);
    defer vx.deinit(gpa, tty.writer());

    var loop: Loop = .init(io, &tty, &vx);
    try loop.start();
    defer loop.stop();

    try vx.enterAltScreen(tty.writer());
    try vx.queryTerminal(tty.writer(), .fromMilliseconds(250));
    try vx.setMouseMode(tty.writer(), true);
    try vx.setBracketedPaste(tty.writer(), true);
    vx.subscribeToColorSchemeUpdates(tty.writer()) catch |err| ignoreErr(err);
    tty.writer().flush() catch |err| ignoreErr(err);

    const use_signal_resize = !vx.state.in_band_resize;
    if (use_signal_resize) try loop.installResizeHandler();
    defer if (use_signal_resize) loop.uninstallResizeHandler();

    const default_ws: Winsize = .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 };
    var ws: Winsize = tty.getWinsize() catch default_ws;
    if (ws.cols == 0) ws.cols = 80;
    if (ws.rows == 0) ws.rows = 24;
    vx.resize(gpa, tty.writer(), ws) catch |err| ignoreErr(err);
    tty.writer().flush() catch |err| ignoreErr(err);

    var tick_interval: std.atomic.Value(u32) = .init(100);
    var viewer: Viewer = .{
        .gpa = gpa,
        .io = io,
        .env = env,
        .tty = &tty,
        .vx = &vx,
        .doc = .{ .arena = .init(gpa) },
        .layout = .{ .arena = .init(gpa) },
        .theme = theme,
        .probe = probe,
        .measure_override = opts.measure,
        .images_enabled = opts.images,
        .remote_enabled = opts.remote_images,
        .reload_enabled = opts.reload,
        .remote_cache = .init(gpa),
        .remote_proxy_arena = .init(gpa),
        .width = ws.cols,
        .height = ws.rows,
        .cell_w = if (ws.cols > 0 and ws.x_pixel > 0) @max(1, ws.x_pixel / ws.cols) else 8,
        .cell_h = if (ws.rows > 0 and ws.y_pixel > 0) @max(1, ws.y_pixel / ws.rows) else 16,
        .pixel_w = ws.x_pixel,
        .pixel_h = ws.y_pixel,
        .frame_arena = .init(gpa),
        .tick_interval = &tick_interval,
        .from_stdin = mem.eql(u8, opts.path, "<stdin>"),
        .program = opts.program,
        .stats = opts.stats,
    };
    defer viewer.deinit();
    viewer.initDocument(opts.path, opts.dir, opts.source) catch |err| {
        var msg_buf: [256]u8 = undefined;
        const msg = mem.print(&msg_buf, "cannot open document: {s}", .{@errorName(err)}) catch
            @errorName(err);
        status.writeError(tty.writer(), Io.Dir.path.basename(opts.path), msg) catch |werr|
            ignoreErr(werr);
        tty.writer().flush() catch |ferr| ignoreErr(ferr);
        return err;
    };

    var running: std.atomic.Value(bool) = .init(true);
    const tick_ctx: TickCtx = .{
        .io = io,
        .loop = &loop,
        .running = &running,
        .interval_ms = &tick_interval,
    };
    const ticker = io.concurrent(tickLoop, .{tick_ctx}) catch null;
    defer {
        running.store(false, .release);
        if (ticker) |fut| {
            var f = fut;
            f.cancel(io);
        }
    }

    viewer.draw();
    try vx.render(tty.writer());
    try tty.writer().flush();
    viewer.startRemote(&loop);

    while (!viewer.quit) {
        const event = loop.nextEvent() catch |err| switch (err) {
            error.Closed => break,
            else => return err,
        };
        var dirty = viewer.handleEvent(event);
        var drained: usize = 0;
        while (drained < 128) : (drained += 1) {
            const next = loop.tryEvent() catch break;
            if (next) |ev| {
                if (viewer.handleEvent(ev)) dirty = true;
            } else break;
        }
        if (viewer.theme_dirty) {
            viewer.theme = .fromProbe(viewer.probe);
            viewer.theme_dirty = false;
            viewer.clearImageCache();
            viewer.probeImages(&viewer.doc);
            viewer.relayout(true) catch |err| ignoreErr(err);
            dirty = true;
        }
        if (viewer.remote_dirty) {
            viewer.remote_dirty = false;
            viewer.probeImages(&viewer.doc);
            viewer.relayout(true) catch |err| ignoreErr(err);
            dirty = true;
        }
        if (viewer.quit) break;
        viewer.startRemote(&loop);
        if (!dirty) continue;
        viewer.draw();
        try vx.render(tty.writer());
        try tty.writer().flush();
    }
    if (viewer.quit) viewer.reportUserQuit();

    if (viewer.stats) {
        stdio.err.print("parse {d:.2} ms, layout {d:.2} ms\n", .{
            @as(f64, @floatFromInt(viewer.init_parse_ns)) / 1e6,
            @as(f64, @floatFromInt(viewer.init_layout_ns)) / 1e6,
        });
        stdio.flush();
    }
}

test "indexOfFold is case insensitive" {
    try testing.expectEqual(@as(?usize, 4), indexOfFold("Hello World", "o w"));
    try testing.expectEqual(@as(?usize, null), indexOfFold("short", "much longer"));
}

test "sliceToWidth stops at grapheme boundaries" {
    try testing.expectEqualStrings("ab", sliceToWidth("abc", 2));
    try testing.expectEqualStrings("a", sliceToWidth("a界", 2));
}
test "plain offsets map terminal cells to row text" {
    const spans = [_]Span{
        .{ .text = "ab", .style = 0, .link = no_link, .plain_offset = 0, .width = 2 },
        .{ .text = "界", .style = 0, .link = no_link, .plain_offset = 2, .width = 2 },
        .{ .text = "c", .style = 0, .link = no_link, .plain_offset = 5, .width = 1 },
    };
    const row: layout_mod.Row = .{ .spans = &spans, .plain = "ab界c" };
    try testing.expectEqual(@as(u32, 0), plainOffsetAtCol(row, 0));
    try testing.expectEqual(@as(u32, 1), plainOffsetAtCol(row, 1));
    try testing.expectEqual(@as(u32, 2), plainOffsetAtCol(row, 2));
    try testing.expectEqual(@as(u32, 2), plainOffsetAtCol(row, 3));
    try testing.expectEqual(@as(u32, 5), plainOffsetAtCol(row, 4));
    try testing.expectEqual(@as(u32, 6), plainOffsetAtCol(row, 5));
}

test "selection text joins rows and handles a reversed range" {
    const rows = [_]layout_mod.Row{
        .{ .plain = "first row" },
        .{ .plain = "second row" },
    };
    const anchor: SelectionPoint = .{ .row = 1, .offset = 6 };
    const focus: SelectionPoint = .{ .row = 0, .offset = 2 };
    const text = try selectionText(testing.allocator, &rows, anchor, focus);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("rst row\nsecond", text);
}
test "outline stays anchored at the top until the selection needs scrolling" {
    var top: usize = 0;
    ensureOutlineVisible(5, &top, 10);
    try testing.expectEqual(@as(usize, 0), top);
    ensureOutlineVisible(10, &top, 10);
    try testing.expectEqual(@as(usize, 1), top);
    ensureOutlineVisible(8, &top, 10);
    try testing.expectEqual(@as(usize, 1), top);
    ensureOutlineVisible(15, &top, 10);
    try testing.expectEqual(@as(usize, 6), top);
    ensureOutlineVisible(5, &top, 10);
    try testing.expectEqual(@as(usize, 5), top);
}
