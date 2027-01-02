//! The command line: reads the arguments, does what they say and prints errors.

const std = @import("std");
const core = @import("core");
const vaxis = @import("vaxis");
const Bisector = @import("bisector.zig").Bisector;
const resolve = @import("bisector.zig").resolve;
const Checker = @import("checker.zig").Checker;
const Ids = @import("ids.zig").Ids;
const programs = @import("programs.zig");
const Recorder = @import("recorder.zig").Recorder;
const onlyTalks = @import("recorder.zig").onlyTalks;
const Setup = @import("setup.zig").Setup;
const Store = @import("store.zig").Store;
const Long = @import("time.zig").Long;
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
    \\  --help, --version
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
    record: Record,
    help,
    version,
};

const Record = struct { action: core.event.Action, args: []const []const u8 };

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
        for ([_][]const u8{ "--help", "-h", "help" }) |word| if (std.mem.eql(u8, rest[0], word)) return .{ .dir = dir, .command = .help };
        if (std.mem.eql(u8, rest[0], "--version")) return .{ .dir = dir, .command = .version };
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
    // These need no history, so they also work where there is none.
    if (arguments.command == .help or arguments.command == .version) {
        const text = if (arguments.command == .help) usage else "nixos-history " ++ @import("build_options").version ++ "\n";
        try std.Io.File.stdout().writeStreamingAll(init.io, text);
        return 0;
    }

    const path = arguments.dir orelse try defaultDir(arena, init.environ_map);
    if (arguments.command == .config) {
        const setup: Setup = try .load(init.io, arena, init.environ_map);
        try setup.print(init.io, arena, path orelse "(unknown, as HOME is not set)");
        return 0;
    }
    var ids: Ids = .init(init.io);
    var opened = openStore(init.io, arguments.dir, path);
    defer if (opened) |*store| store.close() else |_| {};
    if (arguments.command == .record) return rebuild(init, arguments.command.record, opened, path, &ids);

    const store = opened catch |err| switch (err) {
        error.HomeNotSet => std.process.fatal("HOME is not set, so use --dir", .{}),
        else => std.process.fatal("{s}: {t}", .{ path.?, err }),
    };
    switch (arguments.command) {
        .check => {
            const lock = lockOrExit(store, "check.lock", "check");
            defer lock.close(init.io);
            return check(init.io, arena, try .load(init.io, arena, init.environ_map), store, &ids);
        },
        .bisect => |what| {
            const lock = lockOrExit(store, "bisect.lock", "bisect");
            defer lock.close(init.io);
            bisect(init.io, arena, try .load(init.io, arena, init.environ_map), store, what) catch |err|
                std.process.fatal("{s}", .{explain(err)});
            return 0;
        },
        .browse, .log => {
            // Read before the terminal is taken over, so that a damaged file
            // gives a readable error.
            var diagnostics: core.log.Diagnostics = .{};
            const attempts = store.attempts(arena, &diagnostics) catch |err|
                std.process.fatal("{s}/history.jsonl, line {d}: {t}", .{ path.?, diagnostics.line, err });
            if (arguments.command == .log) try printLog(init.io, attempts) else try browse(init, store, &ids, if (arguments.dir == null) (programs.Machine{}).current_system else null);
            return 0;
        },
        .config, .record, .help, .version => unreachable, // done above
    }
}

/// `path` is null when there is no home directory to put the history in.
fn openStore(io: std.Io, chosen: ?[]const u8, path: ?[]const u8) !Store {
    if (chosen) |dir| return .open(io, dir);
    return .openOrCreate(io, path orelse return error.HomeNotSet);
}

/// A rebuild goes on whatever happens to the history.
fn rebuild(init: std.process.Init, record: Record, opened: anyerror!Store, path: ?[]const u8, ids: *Ids) !u8 {
    const arena = init.arena.allocator();
    const setup: Setup = try .load(init.io, arena, init.environ_map);
    const recorder: Recorder = .{
        .io = init.io,
        .arena = arena,
        .commands = setup.commands,
        .repository = setup.repository,
        .ids = ids,
    };
    if (!onlyTalks(record.args)) {
        if (openAndLock(opened)) |to| {
            defer to.lock.close(init.io);
            return recorder.record(.{ .store = to.store, .path = path.? }, record.action, record.args);
        } else |err| switch (err) {
            error.WouldBlock => std.log.warn("another rebuild is being recorded, so this one is not", .{}),
            else => std.log.warn("this rebuild is not recorded, as the history cannot be opened: {t}", .{err}),
        }
    }
    const chosen = init.environ_map.get("TMPDIR") orelse "";
    const temporary = if (chosen.len > 0) chosen else "/tmp";
    const id = try ids.next(); // so that nobody can guess the name
    const link = try std.fmt.allocPrint(arena, "{s}/nixos-history-{s}", .{ temporary, &id.ulid.toString() });
    return recorder.runOnly(record.action, record.args, link);
}

fn openAndLock(opened: anyerror!Store) !struct { store: Store, lock: std.Io.File } {
    const store = try opened;
    return .{ .store = store, .lock = try store.lock("rebuild.lock") };
}

/// Two at a time would delete each other's files.
fn lockOrExit(store: Store, name: []const u8, what: []const u8) std.Io.File {
    return store.lock(name) catch |err| switch (err) {
        error.WouldBlock => std.process.fatal("another {s} is running", .{what}),
        else => std.process.fatal("{s}: {t}", .{ name, err }),
    };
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
    const report = checker.check() catch |err| switch (err) {
        error.Interrupted => return core.verdict.interrupted_code,
        error.SystemChanged => std.process.fatal("another system was put in use during the check, so its result says nothing. Run it again", .{}),
        else => std.process.fatal("the check stopped: {t}", .{err}),
    };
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
        .build = if (setup.check) |c| c.build else null,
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
        error.SameCommit => "it worked and broke with the same commit, so the config did not break it",
        error.CommitsNotInLine => "the commit that worked does not come before the one that broke",
        error.UnknownCommit => "there is no such commit in the repository",
        error.AlreadySearching => "a search is under way. Say worked, broke or skip, or use stop to give up",
        error.NotSearching => "no search is under way",
        error.Contradiction => "an older commit broke and a newer one worked, so the problem comes and goes. The search is over",
        error.NotSwitched => "NixOS did not switch to it, so there is nothing to try yet. Use again to try once more, or stop to give up",
        error.NothingRan => "the commit under test has not run yet. Use again to start it",
        error.OtherSystem => "another system is running than the one under test, so the answer would be about that one. Use again to go back to the test",
        error.NoBootId => "the kernel does not say which boot this is, so a restart would go unnoticed",
        error.Restarted => "the computer was restarted, which ended the test, so it is your usual system that works. Use again to run the commit once more. If it crashed, say broke",
        error.InvalidSession => "the saved search is damaged. Use stop to give up",
        error.CommandFailed => "git did not do what was asked of it; it says why above",
        error.Interrupted => "interrupted. Use again to go on, or stop to give up",
        error.UnknownBuild => "it is not clear how to build this config; see \"check\" in the README",
        error.UnknownRepository => "the repository is not known; see the README",
        else => @errorName(err),
    };
}

/// Null when there is no home directory.
fn defaultDir(arena: std.mem.Allocator, environ: *const std.process.Environ.Map) error{OutOfMemory}!?[]const u8 {
    if (environ.get("XDG_STATE_HOME")) |state| if (state.len > 0) return try std.fs.path.join(arena, &.{ state, "nixos-history" });
    const home = environ.get("HOME") orelse return null;
    return try std.fs.path.join(arena, &.{ home, ".local/state/nixos-history" });
}

fn browse(init: std.process.Init, store: Store, ids: *Ids, current_system: ?[]const u8) !void {
    const tui: *Tui = try .create(init.gpa, store, ids, current_system);
    defer tui.destroy(init.gpa);

    var buffer: [4096]u8 = undefined;
    var app: vaxis.vxfw.App = try .init(init.io, init.gpa, init.environ_map, &buffer);
    defer app.deinit();
    try app.run(tui.widget(), .{});
}

fn printLog(io: std.Io, attempts: []const core.history.Attempt) !void {
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    writeLog(&stdout.interface, attempts) catch |err| {
        // `log | head` has seen enough, which is not an error.
        const cause = stdout.err orelse return err;
        if (cause != error.BrokenPipe) std.process.fatal("the history was not printed: {t}", .{cause});
    };
}

fn writeLog(out: *std.Io.Writer, attempts: []const core.history.Attempt) std.Io.Writer.Error!void {
    var newest_first = std.mem.reverseIterator(attempts);
    while (newest_first.next()) |attempt| {
        try out.print("{f}  {t:<8}  {t}", .{
            Long{ .unix_millis = attempt.id.unixMillis() },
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
    try std.testing.expectEqual(.help, std.meta.activeTag(parse(&.{"-h"}).?.command));
    for ([_][]const []const u8{ &.{"--dir"}, &.{"swich"}, &.{ "log", "x" }, &.{ "bisect", "god" }, &.{ "bisect", "a", "b", "c" } }) |bad|
        try std.testing.expectEqual(null, parse(bad));
}

test {
    _ = @import("bisector.zig");
    _ = @import("checker.zig");
    _ = @import("programs.zig");
    _ = @import("recorder.zig");
    _ = @import("setup.zig");
    _ = @import("store.zig");
    _ = @import("time.zig");
    _ = @import("tui.zig");
}
