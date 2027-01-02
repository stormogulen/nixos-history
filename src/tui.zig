//! The terminal interface: attempts on the left, one attempt on the right.
//!
//! Files are read when the selection changes, never while drawing, so what is
//! on screen depends only on the fields of `Tui`.

const std = @import("std");
const core = @import("core");
const vaxis = @import("vaxis");
const Ids = @import("ids.zig").Ids;
const programs = @import("programs.zig");
const Store = @import("store.zig").Store;
const Long = @import("time.zig").Long;
const Short = @import("time.zig").Short;

const vxfw = vaxis.vxfw;
const Attempt = core.history.Attempt;
const Segment = vaxis.Segment;

const dim: vaxis.Style = .{ .dim = true };
const bold: vaxis.Style = .{ .bold = true };
const green: vaxis.Style = .{ .fg = .{ .index = 2 } };
const red: vaxis.Style = .{ .fg = .{ .index = 1 } };
const yellow: vaxis.Style = .{ .fg = .{ .index = 3 } };
const accent: vaxis.Style = .{ .fg = .{ .index = 4 } };

const browse_help = " j/k move   tab switch pane   w worked   b broke   u update   r reload   q quit";

/// In a narrower window there is only room for the pane in use.
const both_panes_width = 70;

/// The state of the interface.
pub const Tui = struct {
    store: Store,
    /// Makes the ids of the events written here.
    ids: *Ids,
    /// The link to the running system. Null if the history may be from another
    /// machine, as the two then have nothing to do with each other.
    current_system: ?[]const u8,

    /// Holds `attempts` and the rows made from them.
    history_arena: std.heap.ArenaAllocator,
    attempts: []const Attempt = &.{},
    /// The latest check for updates, while it still applies.
    available: ?core.available.Available = null,
    list: vxfw.ListView = .{ .children = .{ .slice = &.{} } },

    /// Holds the lines about the selected attempt.
    details_arena: std.heap.ArenaAllocator,
    details: vxfw.ListView = .{ .children = .{ .slice = &.{} } },

    /// Takes the cursor's place while the pane is not in use, so that the text
    /// stays put when it is.
    details_indent: vxfw.Padding = undefined,

    pane: enum { list, details } = .list,
    /// Set while the user types a note for this verdict.
    pending: ?core.event.Verdict = null,
    note: vxfw.TextField,
    /// Shown instead of the key help until the next key.
    message: ?[]const u8 = null,

    split: vxfw.SplitView = undefined,
    list_border: vxfw.Border = undefined,
    details_border: vxfw.Border = undefined,

    /// Reads the history and builds the interface. Free it with `destroy`, with
    /// the same allocator. `ids` has to outlive it.
    pub fn create(
        gpa: std.mem.Allocator,
        store: Store,
        ids: *Ids,
        current_system: ?[]const u8,
    ) !*Tui {
        const self = try gpa.create(Tui);
        self.* = .{
            .store = store,
            .ids = ids,
            .current_system = current_system,
            .history_arena = .init(gpa),
            .details_arena = .init(gpa),
            .note = .init(gpa),
        };
        errdefer self.destroy(gpa);
        // The widgets point at each other, so they are linked after `self`
        // has its final address.
        self.list_border = .{ .child = self.list.widget(), .labels = &.{.{ .text = " History ", .alignment = .top_left }} };
        self.details_indent = .{ .child = self.details.widget(), .padding = .{ .left = 2 } };
        self.details_border = .{ .child = self.details_indent.widget(), .labels = &.{.{ .text = " Details ", .alignment = .top_left }} };
        self.split = .{
            .first = self.list_border.widget(),
            .second = self.details_border.widget(),
            .size = .{ .first = 38 },
            .separator = false,
        };
        self.note.userdata = self;
        self.note.onSubmit = submitNote;
        try self.reload();
        return self;
    }

    /// Frees everything `create` made.
    pub fn destroy(self: *Tui, gpa: std.mem.Allocator) void {
        self.note.deinit();
        self.history_arena.deinit();
        self.details_arena.deinit();
        gpa.destroy(self);
    }

    /// The root widget, for the libvaxis app.
    pub fn widget(self: *Tui) vxfw.Widget {
        return .{ .userdata = self, .eventHandler = handleEvent, .drawFn = draw };
    }

    // State

    fn selected(self: *const Tui) ?usize {
        if (self.attempts.len == 0) return null;
        return self.attempts.len - 1 - self.list.cursor; // newest first
    }

    /// Reads the history again and keeps the same attempt selected.
    fn reload(self: *Tui) !void {
        var arena: std.heap.ArenaAllocator = .init(self.history_arena.child_allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var diagnostics: core.log.Diagnostics = .{};
        const attempts = try self.store.attempts(a, &diagnostics);
        const running = if (self.current_system) |path| programs.systemAt(self.store.io, a, path) else null;
        const available = if (try self.store.available(a)) |value| if (value.isCurrent(running, attempts)) value else null else null;
        const label = try a.create(vxfw.Border.BorderLabel);
        label.* = .{ .alignment = .top_left, .text = if (available) |value| switch (value.result) {
            .up_to_date => " History ",
            .update => " History · update ready, press u ",
            .failed => " History · update fails, press u ",
        } else " History " };
        const rows = try a.alloc(vxfw.Widget, attempts.len);
        var cursor: u32 = 0;
        const old = if (self.selected()) |i| self.attempts[i].id else null;
        for (rows, 0..) |*row, i| {
            const attempt = attempts[attempts.len - 1 - i];
            row.* = try historyRow(a, attempt);
            if (old) |id| if (id.eql(attempt.id)) {
                cursor = @intCast(i);
            };
        }

        self.history_arena.deinit();
        self.history_arena = arena;
        self.attempts = attempts;
        self.available = available;
        self.list_border.labels = label[0..1];
        self.list.children = .{ .slice = rows };
        self.list.item_count = @intCast(rows.len);
        self.list.cursor = cursor;
        if (rows.len > 0) self.list.ensureScroll();
        try self.showSelected();
    }

    fn showUpdate(self: *Tui) !void {
        const available = self.available orelse {
            self.message = " Nothing known. Run `nixos-history check` to look for updates.";
            return;
        };
        var lines = self.newDetails();
        try describeUpdate(&lines, self.store, available);
        self.showDetails(lines);
    }

    fn showSelected(self: *Tui) !void {
        var lines = self.newDetails();
        if (self.selected()) |i| {
            try describe(&lines, self.store, self.attempts, i);
        } else {
            try lines.add(&.{.{ .text = "Nothing recorded yet.", .style = dim }});
        }
        self.showDetails(lines);
    }

    fn newDetails(self: *Tui) Lines {
        _ = self.details_arena.reset(.retain_capacity);
        // The rows are gone now, even if making new ones fails.
        self.details.children = .{ .slice = &.{} };
        self.details.item_count = 0;
        self.details.jumpToItem(0);
        return .{ .arena = self.details_arena.allocator() };
    }

    fn showDetails(self: *Tui, lines: Lines) void {
        self.details.children = .{ .slice = lines.widgets.items };
        self.details.item_count = @intCast(lines.widgets.items.len);
        self.details.jumpToItem(0);
    }

    // Events

    fn handleEvent(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const self: *Tui = @ptrCast(@alignCast(ptr));
        const key = switch (event) {
            .key_press => |key| key,
            else => return,
        };
        if (key.matches('c', .{ .ctrl = true })) {
            ctx.quit = true;
            return;
        }
        ctx.consumeAndRedraw();
        self.message = null;

        if (self.pending != null) {
            if (key.matches(vaxis.Key.escape, .{})) return self.closeNote(ctx);
            // The note field gets the focus with the next frame. Keys typed
            // before that arrive here first.
            if (ctx.phase == .at_target) try self.note.handleEvent(ctx, event);
            return;
        }
        if (key.matches('q', .{})) {
            ctx.quit = true;
        } else if (key.matches(vaxis.Key.tab, .{})) {
            self.pane = switch (self.pane) {
                .list => .details,
                .details => .list,
            };
        } else if (key.matches('r', .{})) {
            self.reload() catch |err| self.report(err);
        } else if (key.matches('u', .{})) {
            self.showUpdate() catch |err| self.report(err);
        } else if (key.matches('w', .{})) {
            try self.openNote(ctx, .good);
        } else if (key.matches('b', .{})) {
            try self.openNote(ctx, .bad);
        } else {
            try self.move(ctx, key);
        }
    }

    fn move(self: *Tui, ctx: *vxfw.EventContext, key: vaxis.Key) !void {
        const pane = switch (self.pane) {
            .list => &self.list,
            .details => &self.details,
        };
        const count = pane.item_count orelse 0;
        if (count == 0) return;
        const before = pane.cursor;
        if (key.matches('g', .{}) or key.matches(vaxis.Key.home, .{})) {
            pane.jumpToItem(0);
        } else if (key.matches('G', .{}) or key.matches(vaxis.Key.end, .{})) {
            pane.cursor = count - 1;
            pane.ensureScroll();
        } else {
            try pane.handleEvent(ctx, .{ .key_press = key });
        }
        if (self.pane == .list and pane.cursor != before)
            self.showSelected() catch |err| self.report(err);
    }

    fn openNote(self: *Tui, ctx: *vxfw.EventContext, verdict: core.event.Verdict) !void {
        const i = self.selected() orelse return;
        const outcome = self.attempts[i].outcome;
        if (outcome == null or outcome.? != .succeeded) {
            self.message = " Only an attempt that succeeded can be marked.";
            return;
        }
        self.pending = verdict;
        try ctx.requestFocus(self.note.widget());
    }

    fn closeNote(self: *Tui, ctx: *vxfw.EventContext) !void {
        self.pending = null;
        self.note.clearAndFree();
        try ctx.requestFocus(self.widget());
    }

    fn submitNote(ptr: ?*anyopaque, ctx: *vxfw.EventContext, text: []const u8) anyerror!void {
        const self: *Tui = @ptrCast(@alignCast(ptr.?));
        const verdict = self.pending orelse return;
        self.mark(verdict, text) catch |err| self.report(err);
        try self.closeNote(ctx);
    }

    fn mark(self: *Tui, verdict: core.event.Verdict, note: []const u8) !void {
        const i = self.selected() orelse return;
        var scratch: std.heap.ArenaAllocator = .init(self.history_arena.child_allocator);
        defer scratch.deinit();
        try self.store.append(scratch.allocator(), .{
            .id = try self.ids.next(),
            .body = .{ .marked = .{ .attempt = self.attempts[i].id, .verdict = verdict, .note = note } },
        });
        try self.reload();
    }

    fn report(self: *Tui, err: anyerror) void {
        self.message = @errorName(err);
    }

    // Drawing

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Tui = @ptrCast(@alignCast(ptr));
        const size = ctx.max.size();
        self.list_border.style = if (self.pane == .list) accent else dim;
        self.details_border.style = if (self.pane == .details) accent else dim;
        self.details.draw_cursor = self.pane == .details;
        self.details_indent.padding.left = if (self.pane == .details) 0 else 2;

        // Borders need a few cells to draw in.
        if (size.height < 4 or size.width < 10) return .empty(self.widget());

        const children = try ctx.arena.alloc(vxfw.SubSurface, 2);
        const panes: vxfw.Size = .{ .width = size.width, .height = size.height - 1 };
        const content = if (size.width >= both_panes_width) self.split.widget() else switch (self.pane) {
            .list => self.list_border.widget(),
            .details => self.details_border.widget(),
        };
        children[0] = .{
            .origin = .{ .row = 0, .col = 0 },
            .surface = try content.draw(ctx.withConstraints(panes, .fromSize(panes))),
        };
        const footer: vxfw.Size = .{ .width = size.width, .height = 1 };
        children[1] = .{
            .origin = .{ .row = size.height - 1, .col = 0 },
            .surface = try self.drawFooter(ctx.withConstraints(footer, .fromSize(footer))),
        };
        return .{ .size = size, .widget = self.widget(), .buffer = &.{}, .children = children };
    }

    fn drawFooter(self: *Tui, ctx: vxfw.DrawContext) !vxfw.Surface {
        const verdict = self.pending orelse {
            const text = try ctx.arena.create(vxfw.Text);
            text.* = .{ .text = self.message orelse browse_help, .style = if (self.message == null) dim else yellow, .softwrap = false };
            return text.draw(ctx);
        };
        const row = try ctx.arena.create(vxfw.FlexRow);
        const prompt = try ctx.arena.create(vxfw.Text);
        prompt.* = switch (verdict) {
            .good => .{ .text = " It worked. Note (optional): ", .style = green, .softwrap = false },
            .bad => .{ .text = " It broke. What happened? ", .style = red, .softwrap = false },
        };
        row.* = .{ .children = try ctx.arena.dupe(vxfw.FlexItem, &.{
            .init(prompt.widget(), 0),
            .init(self.note.widget(), 1),
        }) };
        return row.draw(ctx);
    }
};

const Look = struct { icon: []const u8, text: []const u8, style: vaxis.Style };

fn look(status: core.history.Status) Look {
    return switch (status) {
        .worked => .{ .icon = "✓", .text = "worked", .style = green },
        .broke => .{ .icon = "!", .text = "broke something", .style = red },
        .unjudged => .{ .icon = "○", .text = "succeeded, not marked yet", .style = .{} },
        .build_failed => .{ .icon = "✗", .text = "build failed, nothing changed", .style = red },
        .activation_failed => .{ .icon = "✗", .text = "built, but activation failed", .style = red },
        .boot_entry_failed => .{ .icon = "!", .text = "running, but gone after a restart", .style = red },
        .not_applied => .{ .icon = "–", .text = "stopped before it was applied", .style = yellow },
        .cancelled => .{ .icon = "–", .text = "cancelled", .style = dim },
        .no_result => .{ .icon = "?", .text = "no result: still running, or cut off", .style = yellow },
    };
}

fn historyRow(arena: std.mem.Allocator, attempt: Attempt) !vxfw.Widget {
    const status = look(core.history.status(attempt));
    const generation = generationOf(attempt);
    var lines: Lines = .{ .arena = arena };
    try lines.add(&.{
        .{ .text = status.icon, .style = status.style },
        .{ .text = try lines.print(" {f}  ", .{Short{ .unix_millis = attempt.id.unixMillis() }}), .style = dim },
        .{ .text = try lines.print("{t:<9}", .{attempt.action}) },
        .{ .text = if (generation) |n| try lines.print("gen {d}", .{n}) else "", .style = dim },
    });
    return lines.widgets.items[0];
}

fn generationOf(attempt: Attempt) ?u32 {
    return switch (attempt.outcome orelse return null) {
        .succeeded => |s| s.generation,
        .build_failed, .activation_failed, .boot_entry_failed, .not_applied, .cancelled => null,
    };
}

fn describe(lines: *Lines, store: Store, attempts: []const Attempt, index: usize) !void {
    const attempt = attempts[index];
    const status = look(core.history.status(attempt));
    try lines.field("Result", status.text, status.style);
    if (core.history.status(attempt) == .not_applied and core.history.system(attempt) == null and attempt.action != .rollback)
        try lines.field("", "The build may have failed; the tool does not say.", dim);
    if (attempt.outcome) |outcome| switch (outcome) {
        .build_failed => |f| try lines.field("Exit code", try lines.print("{d}", .{f.status}), .{}),
        .activation_failed => |f| try lines.field("Exit code", try lines.print("{d}", .{f.status}), .{}),
        .boot_entry_failed => |f| try lines.field("Exit code", try lines.print("{d}", .{f.status}), .{}),
        .not_applied => |n| try lines.field("Exit code", try lines.print("{d}", .{n.status}), .{}),
        .succeeded, .cancelled => {},
    };
    if (attempt.mark) |mark| if (mark.note.len > 0) try lines.field("Note", mark.note, .{});
    try lines.field("When", try lines.print("{f} UTC", .{Long{ .unix_millis = attempt.id.unixMillis() }}), .{});
    if (attempt.revision) |revision| try lines.field("Commit", try lines.print("{s}{s}", .{
        revision.commit.short(),
        if (revision.dirty) " plus uncommitted changes" else "",
    }), .{});
    const system = core.history.system(attempt) orelse return;
    try lines.field("System", system.name(), .{});
    try lines.add(&.{});

    const previous = core.history.previousInUse(attempts, index) orelse
        return lines.add(&.{.{ .text = "The first system in the history.", .style = dim }});
    const before = try store.packages(lines.arena, core.history.system(previous).?);
    const after = try store.packages(lines.arena, system);
    if (before == null or after == null)
        return lines.add(&.{.{ .text = "No package list was saved, so there is nothing to compare.", .style = dim }});

    const changes = try core.diff.diff(lines.arena, before.?, after.?);
    try lines.add(&.{.{
        .text = try lines.print("{d} package change{s} since {f}", .{ changes.len, if (changes.len == 1) "" else "s", Long{ .unix_millis = previous.id.unixMillis() } }),
        .style = bold,
    }});
    try addChanges(lines, changes);
}

fn describeUpdate(lines: *Lines, store: Store, available: core.available.Available) !void {
    const checked = try lines.print("{f} UTC", .{Long{ .unix_millis = available.id.unixMillis() }});
    switch (available.result) {
        .up_to_date => try lines.field("Update", "everything is up to date", green),
        .failed => |failed| {
            try lines.field("Update", switch (failed.step) {
                .update => "the newest versions could not be looked up",
                .build => "the newest versions do not build",
            }, red);
            try lines.field("Exit code", try lines.print("{d}", .{failed.status}), .{});
        },
        .update => try lines.field("Update", "built and ready", green),
    }
    try lines.field("Checked", checked, .{});
    const update = switch (available.result) {
        .update => |update| update,
        .up_to_date, .failed => return,
    };
    try lines.add(&.{});
    const before = try store.packages(lines.arena, available.base) orelse return;
    const after = try store.packages(lines.arena, update.system) orelse return;
    try lines.add(&.{.{ .text = try lines.print("{d} package{s} would change", .{ update.changes, if (update.changes == 1) "" else "s" }), .style = bold }});
    try addChanges(lines, try core.diff.diff(lines.arena, before, after));
}

fn addChanges(lines: *Lines, changes: []const core.diff.Change) !void {
    for (changes) |change| try lines.add(switch (change.kind()) {
        .added => &.{
            .{ .text = "+ ", .style = green },
            .{ .text = change.name },
            .{ .text = try lines.versions(change.after), .style = green },
        },
        .removed => &.{
            .{ .text = "- ", .style = red },
            .{ .text = change.name },
            .{ .text = try lines.versions(change.before), .style = red },
        },
        .changed => &.{
            .{ .text = "~ ", .style = yellow },
            .{ .text = change.name },
            .{ .text = try lines.versions(change.before), .style = dim },
            .{ .text = " →" },
            .{ .text = try lines.versions(change.after) },
        },
    });
}

/// Collects styled lines as widgets. Everything lives in `arena`.
const Lines = struct {
    arena: std.mem.Allocator,
    widgets: std.ArrayList(vxfw.Widget) = .empty,

    fn add(self: *Lines, segments: []const Segment) !void {
        const line = try self.arena.create(vxfw.RichText);
        // An empty line still needs a space to get a height.
        line.* = .{ .text = try self.arena.dupe(Segment, if (segments.len == 0) &.{.{ .text = " " }} else segments) };
        try self.widgets.append(self.arena, line.widget());
    }

    fn field(self: *Lines, name: []const u8, value: []const u8, style: vaxis.Style) !void {
        try self.add(&.{
            .{ .text = try self.print("{s:<11}", .{name}), .style = dim },
            .{ .text = value, .style = style },
        });
    }

    fn print(self: Lines, comptime format: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(self.arena, format, args);
    }

    fn versions(self: Lines, packages: []const core.package.Package) ![]const u8 {
        var text: std.Io.Writer.Allocating = .init(self.arena);
        for (packages, 0..) |package, i| {
            try text.writer.writeAll(if (i == 0) " " else ", ");
            try text.writer.writeAll(package.version);
        }
        return text.written();
    }
};

const testing = std.testing;

/// The interface on a copy of the sample history, without a terminal.
const Harness = struct {
    tmp: testing.TmpDir,
    ids: Ids,
    tui: *Tui,

    fn init(self: *Harness, sample: bool) !void {
        const io = testing.io;
        self.* = .{ .tmp = testing.tmpDir(.{}), .ids = .init(io), .tui = undefined };
        const to = self.tmp.dir;
        if (sample) {
            const from = try std.Io.Dir.cwd().openDir(io, "testdata/state", .{});
            defer from.close(io);
            try to.createDirPath(io, "packages");
            const files = [_][]const u8{
                "history.jsonl",
                "packages/00000000000000000000000000000001.txt",
                "packages/00000000000000000000000000000002.txt",
                "packages/00000000000000000000000000000003.txt",
            };
            for (files) |file| try from.copyFile(file, to, file, io, .{});
        } else try to.writeFile(io, .{ .sub_path = "history.jsonl", .data = "" });
        self.tui = try .create(testing.allocator, .{ .io = io, .dir = to }, &self.ids, null);
    }

    fn deinit(self: *Harness) void {
        self.tui.destroy(testing.allocator);
        self.tmp.cleanup();
    }

    fn press(self: *Harness, key: vaxis.Key) !bool {
        var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty };
        defer ctx.cmds.deinit(testing.allocator);
        try self.tui.widget().handleEvent(&ctx, .{ .key_press = key });
        return ctx.quit;
    }

    fn typed(char: u21) vaxis.Key {
        return .{ .codepoint = char, .text = switch (char) {
            inline 0x20...0x7e => |c| &.{c},
            else => null,
        } };
    }

    /// What is on a screen of this size, as text. Lives in `arena`.
    fn screen(self: *Harness, arena: std.mem.Allocator, width: u16, height: u16) ![]const u8 {
        vxfw.DrawContext.init(.unicode);
        const surface = try self.tui.widget().draw(.{
            .arena = arena,
            .min = .{},
            .max = .{ .width = width, .height = height },
            .cell_size = .{ .width = 10, .height = 20 },
            .now = .zero,
        });
        var buffer: vaxis.Screen = try .init(arena, .{ .rows = height, .cols = width, .x_pixel = 0, .y_pixel = 0 });
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = height, .screen = &buffer };
        surface.render(window, self.tui.widget());
        var text: std.Io.Writer.Allocating = .init(arena);
        for (buffer.buf, 1..) |cell, i| {
            try text.writer.writeAll(cell.char.grapheme);
            if (i % width == 0) try text.writer.writeByte('\n');
        }
        return text.written();
    }
};

fn expectShown(text: []const u8, wanted: []const []const u8) !void {
    for (wanted) |part| if (std.mem.find(u8, text, part) == null) {
        std.debug.print("\"{s}\" is not in:\n{s}\n", .{ part, text });
        return error.NotShown;
    };
}

test "shows what an update changed, and marks an attempt" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();

    try expectShown(try h.screen(a, 100, 24), &.{ "History", "Details", "no result", "q quit" });
    for (0..3) |_| _ = try h.press(Harness.typed('j'));
    try expectShown(try h.screen(a, 100, 24), &.{ "broke something", "no sound after the update", "8 package changes", "firefox 146.0" });

    _ = try h.press(Harness.typed('w'));
    for ("fine") |c| _ = try h.press(Harness.typed(c));
    try expectShown(try h.screen(a, 100, 24), &.{ "It worked.", "fine" });
    _ = try h.press(.{ .codepoint = vaxis.Key.enter });
    try expectShown(try h.screen(a, 100, 24), &.{ "worked", "fine", "27 Dec 2026 10:40 UTC" });

    try testing.expect(try h.press(Harness.typed('q')));
}

test "shows one pane at a time in a narrow window" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const list = try h.screen(a, 45, 20);
    try expectShown(list, &.{ "History", "rollback" });
    try testing.expectEqual(null, std.mem.find(u8, list, "Details"));
    _ = try h.press(.{ .codepoint = vaxis.Key.tab });
    const details = try h.screen(a, 45, 20);
    try expectShown(details, &.{ "Details", "Result" });
    try testing.expectEqual(null, std.mem.find(u8, details, "History"));
}

test "can be made any size while scrolled down" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    for ("jjj") |c| _ = try h.press(Harness.typed(c));
    _ = try h.press(.{ .codepoint = vaxis.Key.tab });
    for (1..121) |width| for ([_]u16{ 1, 4, 10, 30 }) |height| {
        _ = try h.press(Harness.typed('g'));
        _ = try h.screen(arena.allocator(), 100, 10);
        _ = try h.press(Harness.typed('G'));
        _ = try h.screen(arena.allocator(), 100, 10);
        _ = try h.screen(arena.allocator(), @intCast(width), height);
        _ = arena.reset(.retain_capacity);
    };
}

test "an empty history can be browsed too" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var h: Harness = undefined;
    try h.init(false);
    defer h.deinit();
    for ("jkgGwbur") |c| _ = try h.press(Harness.typed(c));
    _ = try h.press(.{ .codepoint = vaxis.Key.tab });
    for ("jkgGwb") |c| _ = try h.press(Harness.typed(c));
    try expectShown(try h.screen(arena.allocator(), 80, 24), &.{"Nothing recorded yet."});
}

test "survives any keys in a window of any size" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    const special = [_]u21{ vaxis.Key.tab, vaxis.Key.enter, vaxis.Key.escape, vaxis.Key.up, vaxis.Key.down, vaxis.Key.home, vaxis.Key.end, vaxis.Key.backspace, vaxis.Key.page_down, vaxis.Key.page_up };
    const letters = "jjkkgGwbur xq";

    for (0..1_000) |i| {
        defer _ = arena.reset(.retain_capacity);
        errdefer std.debug.print("step {d}\n", .{i});
        _ = try h.press(if (random.boolean())
            Harness.typed(letters[random.uintLessThan(usize, letters.len)])
        else
            .{ .codepoint = special[random.uintLessThan(usize, special.len)] });
        _ = try h.screen(arena.allocator(), random.intRangeAtMost(u16, 1, 120), random.intRangeAtMost(u16, 1, 40));
        if (h.tui.selected()) |s| try testing.expect(s < h.tui.attempts.len);
    }
}
