const std = @import("std");
const core = @import("core");
const vaxis = @import("vaxis");
const Bisector = @import("bisector.zig").Bisector;
const resolve = @import("bisector.zig").resolve;
const Checker = @import("checker.zig").Checker;
const Ids = @import("ids.zig").Ids;
const Recorder = @import("recorder.zig").Recorder;
const Setup = @import("setup.zig").Setup;
const Store = @import("store.zig").Store;
const Short = @import("time.zig").Short;
const Tui = @import("tui.zig").Tui;

const usage =
    \\usage: nixos-history [--dir DIR] [COMMAND]
    \\
    \\  (none)                              browse the history
    \\  log                                 print the history
    \\  switch, boot, test, build, rollback
    \\                                      rebuild and record it; what follows
    \\                                      goes to the rebuild tool
    \\  check                               build the newest versions, without
    \\                                      using them, and tell what changes
    \\  bisect [WORKED BROKE]               find the commit that broke something;
    \\                                      by default, between the latest marks
    \\  bisect worked, broke, skip          say how the commit under test went
    \\  bisect again, stop                  go on after a restart, or give up
    \\  config                              show which commands will run
    \\
    \\The history is in DIR, or else in ~/.local/state/nixos-history. Settings, if
    \\you need any, are in ~/.config/nixos-history/config.json.
    \\
;

/// libvaxis logs to stderr in debug builds, which would draw over the screen.
pub const std_options: std.Options = .{ .log_level = .warn };

const Command = union(enum) {
    browse,
    log,
    check,
    bisect: Bisect,
    config,
    record: struct { action: core.event.Action, args: []const []const u8 },
    help,
};

const Bisect = union(enum) {
    start: ?struct { worked: []const u8, broke: []const u8 },
    answer: core.bisect.Verdict,
    again,
    stop,

    fn parse(args: []const []const u8) ?Bisect {
        if (args.len == 0) return .{ .start = null };
        if (args.len == 2) return .{ .start = .{ .worked = args[0], .broke = args[1] } };
        if (args.len > 2) return null;
        if (std.meta.stringToEnum(core.bisect.Verdict, args[0])) |verdict| return .{ .answer = verdict };
        if (std.mem.eql(u8, args[0], "again")) return .again;
        if (std.mem.eql(u8, args[0], "stop")) return .stop;
        return null;
    }
};

const Arguments = struct {
    dir: ?[]const u8,
    command: Command,

    /// Null if they make no sense.
    fn parse(args: []const []const u8) ?Arguments {
        var rest = args;
        var dir: ?[]const u8 = null;
        if (rest.len > 0 and std.mem.eql(u8, rest[0], "--dir")) {
            if (rest.len < 2) return null;
            dir = rest[1];
            rest = rest[2..];
        }
        if (rest.len == 0) return .{ .dir = dir, .command = .browse };
        if (std.meta.stringToEnum(core.event.Action, rest[0])) |action|
            return .{ .dir = dir, .command = .{ .record = .{ .action = action, .args = rest[1..] } } };
        if (std.mem.eql(u8, rest[0], "bisect"))
            return .{ .dir = dir, .command = .{ .bisect = Bisect.parse(rest[1..]) orelse return null } };
        if (rest.len > 1) return null;
        if (std.mem.eql(u8, rest[0], "log")) return .{ .dir = dir, .command = .log };
        if (std.mem.eql(u8, rest[0], "check")) return .{ .dir = dir, .command = .check };
        if (std.mem.eql(u8, rest[0], "config")) return .{ .dir = dir, .command = .config };
        if (std.mem.eql(u8, rest[0], "--help")) return .{ .dir = dir, .command = .help };
        return null;
    }
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const arguments = Arguments.parse(args[1..]) orelse {
        std.debug.print(usage, .{});
        return 2;
    };
    if (arguments.command == .help) {
        std.debug.print(usage, .{});
        return 0;
    }

    const path = arguments.dir orelse try defaultDir(arena, init.environ_map);
    var store = (if (arguments.dir == null) Store.openOrCreate(init.io, path) else Store.open(init.io, path)) catch |err|
        std.process.fatal("{s}: {t}", .{ path, err });
    defer store.close();
    var ids: Ids = .init(init.io);

    switch (arguments.command) {
        .config => {
            const setup: Setup = try .load(init.io, arena, init.environ_map);
            try setup.print(init.io, arena, path);
            return 0;
        },
        .record => |record| {
            const setup: Setup = try .load(init.io, arena, init.environ_map);
            const recorder: Recorder = .{
                .io = init.io,
                .arena = arena,
                .store = store,
                .store_path = path,
                .commands = setup.commands,
                .repository = setup.repository,
                .ids = &ids,
            };
            return recorder.run(record.action, record.args) catch |err| std.process.fatal("the rebuild command did not start: {t}", .{err});
        },
        .check => return check(init.io, arena, try .load(init.io, arena, init.environ_map), store, &ids),
        .bisect => |what| {
            bisect(init.io, arena, try .load(init.io, arena, init.environ_map), store, what) catch |err|
                std.process.fatal("{s}", .{explain(err)});
            return 0;
        },
        .browse, .log => {
            // Read before the terminal is taken over, so that a damaged file
            // gives a readable error.
            var diagnostics: core.log.Diagnostics = .{};
            const attempts = store.attempts(arena, &diagnostics) catch |err|
                std.process.fatal("{s}/history.jsonl, line {d}: {t}", .{ path, diagnostics.line, err });
            if (arguments.command == .log) try print(init.io, attempts) else try browse(init, store, &ids);
            return 0;
        },
        .help => unreachable,
    }
}

fn check(io: std.Io, arena: std.mem.Allocator, setup: Setup, store: Store, ids: *Ids) !u8 {
    const checker: Checker = .{
        .io = io,
        .arena = arena,
        .store = store,
        .store_path = try store.dir.realPathFileAlloc(io, ".", arena),
        .commands = setup.check orelse
            std.process.fatal("it is not clear how to update this config; see \"check\" in the README", .{}),
        .repository = setup.repository orelse std.process.fatal("the repository is not known; see the README", .{}),
        .highlight = setup.highlight,
        .ids = ids,
    };
    const report = checker.run() catch |err| std.process.fatal("the check stopped: {t}", .{err});
    var buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    try stdout.interface.print("{s}\n{s}{s}", .{ report.message.title, report.message.body, if (report.message.body.len > 0) "\n" else "" });
    try stdout.interface.flush();
    return if (report.available.result == .failed) 1 else 0;
}

fn bisect(io: std.Io, arena: std.mem.Allocator, setup: Setup, store: Store, what: Bisect) !void {
    var buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    const bisector: Bisector = .{
        .io = io,
        .arena = arena,
        .store = store,
        .store_path = try store.dir.realPathFileAlloc(io, ".", arena),
        .build = (setup.check orelse return error.UnknownBuild).build,
        .out = &stdout.interface,
    };
    // Also what led up to an error is worth reading.
    defer stdout.interface.flush() catch {};
    switch (what) {
        .answer => |verdict| try bisector.answer(verdict),
        .again => try bisector.again(),
        .stop => try bisector.stop(),
        .start => |names| {
            const repository = (setup.repository orelse return error.UnknownRepository).path;
            const ends: core.bisect.Ends = if (names) |n| .{
                .worked = resolve(io, arena, bisector.machine, repository, n.worked) catch return error.UnknownCommit,
                .broke = resolve(io, arena, bisector.machine, repository, n.broke) catch return error.UnknownCommit,
            } else blk: {
                var diagnostics: core.log.Diagnostics = .{};
                break :blk try core.bisect.endsFrom(try store.attempts(arena, &diagnostics));
            };
            try bisector.start(repository, ends);
        },
    }
}

fn explain(err: anyerror) []const u8 {
    return switch (err) {
        error.NothingBroke => "nothing is marked as broken. Press b on the attempt that broke something, or name two commits",
        error.NothingWorkedBefore => "nothing before it is marked as working. Press w on the last attempt that worked, or name two commits",
        error.NoCommit => "one of the two marked attempts was not built from a clean commit. Name two commits instead",
        error.SameCommit => "both marked attempts were built from the same commit, so the config did not break it",
        error.CommitsNotInLine => "the commit that worked does not come before the one that broke",
        error.UnknownCommit => "there is no such commit in the repository",
        error.AlreadySearching => "a search is under way. Say worked, broke or skip, or use stop to give up",
        error.NotSearching => "no search is under way",
        error.Contradiction => "an older commit broke and a newer one worked, so the problem comes and goes. The search is over",
        error.Interrupted => "interrupted. Use again to go on, or stop to give up",
        error.UnknownBuild => "it is not clear how to build this config; see \"check\" in the README",
        error.UnknownRepository => "the repository is not known; see the README",
        else => @errorName(err),
    };
}

fn defaultDir(arena: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]const u8 {
    if (environ.get("XDG_STATE_HOME")) |state| if (state.len > 0) return std.fs.path.join(arena, &.{ state, "nixos-history" });
    const home = environ.get("HOME") orelse std.process.fatal("HOME is not set, so use --dir", .{});
    return std.fs.path.join(arena, &.{ home, ".local/state/nixos-history" });
}

fn browse(init: std.process.Init, store: Store, ids: *Ids) !void {
    const tui: *Tui = try .create(init.gpa, store, ids);
    defer tui.destroy(init.gpa);

    var buffer: [4096]u8 = undefined;
    var app: vaxis.vxfw.App = try .init(init.io, init.gpa, init.environ_map, &buffer);
    defer app.deinit();
    try app.run(tui.widget(), .{});
}

fn print(io: std.Io, attempts: []const core.history.Attempt) !void {
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    const out = &stdout.interface;
    var newest_first = std.mem.reverseIterator(attempts);
    while (newest_first.next()) |attempt| {
        try out.print("{f}  {t:<8}  {t}", .{
            Short{ .unix_millis = attempt.id.unixMillis() },
            attempt.action,
            core.history.status(attempt),
        });
        if (attempt.mark) |mark| if (mark.note.len > 0) try out.print(": {s}", .{mark.note});
        try out.writeByte('\n');
    }
    try out.flush();
}

test "arguments" {
    const parse = Arguments.parse;
    try std.testing.expectEqual(.browse, std.meta.activeTag(parse(&.{}).?.command));
    try std.testing.expectEqualStrings("d", parse(&.{ "--dir", "d", "log" }).?.dir.?);
    const record = parse(&.{ "switch", "--ask", "--dir" }).?.command.record;
    try std.testing.expectEqual(.@"switch", record.action);
    try std.testing.expectEqual(2, record.args.len);
    for ([_][]const []const u8{ &.{"--dir"}, &.{"swich"}, &.{ "log", "x" }, &.{ "bisect", "god" }, &.{ "bisect", "a", "b", "c" } }) |bad|
        try std.testing.expectEqual(null, parse(bad));
}

test {
    _ = @import("bisector.zig");
    _ = @import("checker.zig");
    _ = @import("recorder.zig");
    _ = @import("setup.zig");
    _ = @import("store.zig");
    _ = @import("time.zig");
    _ = @import("tui.zig");
}
