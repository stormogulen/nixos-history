//! Runs a rebuild and writes down how it went.
//!
//! Recording must never stand in the way of a rebuild: when something here
//! fails, it is a warning, and the rebuild runs all the same.

const std = @import("std");
const core = @import("core");
const Ids = @import("ids.zig").Ids;
const programs = @import("programs.zig");
const Store = @import("store.zig").Store;

const StorePath = core.StorePath;

pub const Recorder = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    store: Store,
    /// The path of the store's directory, for the build link.
    store_path: []const u8,
    commands: core.config.Commands,
    /// Where the NixOS config is, if known.
    repository: ?core.config.Directory,
    ids: *Ids,
    machine: programs.Machine = .{},

    /// Returns the exit code of the command.
    pub fn run(self: Recorder, action: core.event.Action, args: []const []const u8) !u8 {
        const link = try std.fs.path.resolve(self.arena, &.{ self.store_path, "building" });
        self.removeLink();
        defer self.removeLink();
        const argv = try std.mem.concat(self.arena, []const u8, &.{ try self.commands.render(self.arena, action, link), args });
        // A dry run does nothing, so there is nothing to remember.
        if (isDryRun(args)) return programs.exitCode(try self.wait(argv));

        const start = std.Io.Timestamp.now(self.io, .real);
        const attempt = self.begin(action) catch |err| blk: {
            std.log.warn("this attempt will not be recorded: {t}", .{err});
            break :blk null;
        };
        const before = self.systemAt(self.machine.current_system);

        const exit = try self.wait(argv);

        if (attempt) |id| self.finish(id, .{
            .action = action,
            .exit = exit,
            .built = self.built(action, link),
            .current_before = before,
            .current_after = self.systemAt(self.machine.current_system),
            .boot_default = self.bootDefault(),
            .generation = self.generation(),
            .journal = self.switches(start),
        }) catch |err| std.log.warn("the result was not recorded: {t}", .{err});
        return programs.exitCode(exit);
    }

    fn begin(self: Recorder, action: core.event.Action) !core.event.Id {
        const id = try self.ids.next();
        try self.store.append(self.arena, .{ .id = id, .body = .{ .started = .{
            .action = action,
            .revision = self.revision(),
        } } });
        return id;
    }

    fn finish(self: Recorder, attempt: core.event.Id, evidence: core.verdict.Evidence) !void {
        const outcome = try core.verdict.outcome(evidence);
        try self.store.append(self.arena, .{
            .id = try self.ids.next(),
            .body = .{ .finished = .{ .attempt = attempt, .outcome = outcome } },
        });
        const system = core.history.system(.{ .id = attempt, .action = evidence.action, .revision = null, .outcome = outcome }) orelse return;
        programs.savePackages(self.store, self.arena, self.machine, system) catch |err|
            std.log.warn("the package list was not saved, so this system cannot be compared: {t}", .{err});
    }

    /// Runs a command with the terminal to itself.
    fn wait(self: Recorder, argv: []const []const u8) !core.verdict.Exit {
        // Ctrl-C goes to every program in the terminal. Only the rebuild should
        // stop for it, so that its result can still be written down.
        var previous: std.posix.Sigaction = undefined;
        std.posix.sigaction(.INT, &.{
            .handler = .{ .handler = ignoreSignal },
            .mask = std.posix.sigemptyset(),
            .flags = std.posix.SA.RESTART,
        }, &previous);
        defer std.posix.sigaction(.INT, &previous, null);

        return programs.wait(self.io, argv, .inherit);
    }

    // --- evidence ---

    fn built(self: Recorder, action: core.event.Action, link: []const u8) core.verdict.Built {
        if (action == .rollback) return .unknown;
        if (self.commands.rebuild.hasLink())
            return if (self.systemAt(link)) |system| .{ .system = system } else .nothing;
        // By custom, a plain build leaves a link called `result`.
        if (action == .build) if (self.systemAt("result")) |system| return .{ .system = system };
        return .unknown;
    }

    /// The profile points at a generation, which points at the system.
    fn bootDefault(self: Recorder) ?StorePath {
        const target = programs.readLink(self.io, self.arena, self.machine.system_profile) orelse return null;
        const dir = std.fs.path.dirname(self.machine.system_profile) orelse return null;
        return self.systemAt(std.fs.path.resolve(self.arena, &.{ dir, target }) catch return null);
    }

    fn systemAt(self: Recorder, path: []const u8) ?StorePath {
        return programs.systemAt(self.io, self.arena, path);
    }

    /// `/nix/var/nix/profiles/system` points at `system-42-link`.
    fn generation(self: Recorder) ?u32 {
        const target = programs.readLink(self.io, self.arena, self.machine.system_profile) orelse return null;
        const rest = std.mem.cutPrefix(u8, std.fs.path.basename(target), "system-") orelse return null;
        const number = std.mem.cutSuffix(u8, rest, "-link") orelse return null;
        return std.fmt.parseInt(u32, number, 10) catch null;
    }

    fn removeLink(self: Recorder) void {
        self.store.dir.deleteFile(self.io, "building") catch {};
    }

    /// Empty when the journal cannot be read.
    fn switches(self: Recorder, start: std.Io.Timestamp) []const core.journal.Switch {
        const since = std.fmt.allocPrint(self.arena, "--since=@{d}", .{@divFloor(start.nanoseconds, std.time.ns_per_s)}) catch return &.{};
        const text = programs.output(self.io, self.arena, &.{ self.machine.journalctl, "--identifier=nixos", "--output=cat", "--quiet", "--no-pager", since }) catch return &.{};
        var found: std.ArrayList(core.journal.Switch) = .empty;
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (core.journal.parseSwitch(line)) |entry| found.append(self.arena, entry) catch return &.{};
        }
        return found.items;
    }

    /// Null when the config is not in a Git repository.
    fn revision(self: Recorder) ?core.event.Revision {
        const dir = (self.repository orelse return null).path;
        const head = programs.output(self.io, self.arena, &.{ self.machine.git, "-C", dir, "rev-parse", "HEAD" }) catch return null;
        const status = programs.output(self.io, self.arena, &.{ self.machine.git, "-C", dir, "status", "--porcelain" }) catch return null;
        const commit = core.event.Commit.parse(std.mem.trim(u8, head, "\n")) catch return null;
        return .{ .commit = commit, .dirty = status.len > 0 };
    }
};

fn isDryRun(args: []const []const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--")) return false; // the rest is for nix
        for ([_][]const u8{ "--dry", "-n", "--dry-run" }) |flag| if (std.mem.eql(u8, arg, flag)) return true;
    }
    return false;
}

fn ignoreSignal(_: std.posix.SIG) callconv(.c) void {}

// The tests run the real recorder against shell scripts that play the part of
// the rebuild tool, nix-store and journalctl.

const testing = std.testing;
const old = "/nix/store/00000000000000000000000000000001-nixos-system-vm-26.11";
const new = "/nix/store/00000000000000000000000000000002-nixos-system-vm-26.11";

const Scene = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,

    const Tool = enum { with_link, without_link };

    fn init() Scene {
        return .{ .tmp = testing.tmpDir(.{}), .arena = .init(testing.allocator) };
    }

    fn deinit(self: *Scene) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn script(self: *Scene, root: []const u8, name: []const u8, body: []const u8) ![]const u8 {
        const a = self.arena.allocator();
        // $R is the scene's directory, $LINK where the build link goes.
        const text = try std.fmt.allocPrint(a, "#!/bin/sh\nR='{s}'\nLINK=$2\n{s}\n", .{ root, body });
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = text, .flags = .{ .permissions = .executable_file } });
        return std.fs.path.join(a, &.{ root, name });
    }

    /// Plays one attempt and returns the history afterwards.
    fn play(self: *Scene, tool: Tool, action: core.event.Action, body: []const u8, expected_code: u8) ![]const core.history.Attempt {
        const a = self.arena.allocator();
        const root = try self.tmp.dir.realPathFileAlloc(testing.io, ".", a);
        try self.tmp.dir.symLink(testing.io, old, "current", .{});
        try self.tmp.dir.symLink(testing.io, "system-7-link", "profile", .{});
        try self.tmp.dir.symLink(testing.io, old, "system-7-link", .{});
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = "journal", .data = "" });

        const state = try std.fs.path.join(a, &.{ root, "state" });
        var store: Store = try .openOrCreate(testing.io, state);
        defer store.close();
        var ids: Ids = .init(testing.io);
        const rebuild = try self.script(root, "rebuild", body);
        const recorder: Recorder = .{
            .io = testing.io,
            .arena = a,
            .store = store,
            .store_path = state,
            .commands = .{
                .rebuild = .{ .words = if (tool == .with_link) &.{ rebuild, "{action}", "{link}" } else &.{ rebuild, "{action}" } },
                .rollback = .{ .words = &.{ rebuild, "back" } },
            },
            .repository = null,
            .ids = &ids,
            .machine = .{
                .nix_store = try self.script(root, "nix-store", "echo \"$3\"; echo /nix/store/00000000000000000000000000000003-bash-5.3"),
                .journalctl = try self.script(root, "journalctl", "cat \"$R/journal\""),
                .current_system = try std.fs.path.join(a, &.{ root, "current" }),
                .system_profile = try std.fs.path.join(a, &.{ root, "profile" }),
            },
        };
        try testing.expectEqual(expected_code, try recorder.run(action, &.{}));
        var buffer: [256]u8 = undefined;
        try testing.expectError(error.FileNotFound, store.dir.readLink(testing.io, "building", &buffer));

        var diagnostics: core.log.Diagnostics = .{};
        const attempts = try store.attempts(a, &diagnostics);
        try testing.expectEqual(1, attempts.len);
        if (core.history.system(attempts[0])) |system|
            try testing.expectEqual(2, (try store.packages(a, system)).?.sorted.len);
        return attempts;
    }
};

const build = "ln -s " ++ new ++ " \"$LINK\"\n";
const logged = "switching to system configuration " ++ new;

test "records a switch, its generation and its packages" {
    var scene: Scene = .init();
    defer scene.deinit();
    const attempts = try scene.play(.with_link, .@"switch", build ++ "ln -sfn " ++ new ++ " \"$R/current\"; ln -sfn system-8-link \"$R/profile\"", 0);
    const result = attempts[0].outcome.?.succeeded;
    try testing.expectEqualStrings(new, result.system.text);
    try testing.expectEqual(8, result.generation);
}

test "records a rollback" {
    var scene: Scene = .init();
    defer scene.deinit();
    const attempts = try scene.play(.with_link, .rollback, "[ $1 = back ] || exit 9; ln -sfn system-6-link \"$R/profile\"", 0);
    try testing.expectEqual(6, attempts[0].outcome.?.succeeded.generation);
}

test "records a failed build, a failed activation and a no" {
    const cases = [_]struct { []const u8, core.history.Status }{
        .{ "exit 1", .build_failed },
        .{ build ++ "echo '" ++ logged ++ "' > \"$R/journal\"; echo '" ++ logged ++ " failed (status 4)' >> \"$R/journal\"; exit 1", .activation_failed },
        .{ build ++ "exit 1", .not_applied },
        .{ "kill -INT $$", .cancelled },
    };
    for (cases) |case| {
        var scene: Scene = .init();
        defer scene.deinit();
        const attempts = try scene.play(.with_link, .@"switch", case[0], if (case[1] == .cancelled) 130 else 1);
        try testing.expectEqual(case[1], core.history.status(attempts[0]));
    }
}

test "records a tool that gives no link, like nixos-rebuild" {
    const cases = [_]struct { core.event.Action, []const u8, u8, core.history.Status }{
        .{ .@"switch", "ln -sfn " ++ new ++ " \"$R/current\"", 0, .unjudged },
        .{ .boot, "ln -s " ++ new ++ " \"$R/system-8-link\"; ln -sfn system-8-link \"$R/profile\"", 0, .unjudged },
        .{ .@"switch", "exit 1", 1, .not_applied },
        .{ .build, "exit 1", 1, .build_failed },
    };
    for (cases) |case| {
        var scene: Scene = .init();
        defer scene.deinit();
        const attempts = try scene.play(.without_link, case[0], case[1], case[2]);
        try testing.expectEqual(case[3], core.history.status(attempts[0]));
        if (case[3] == .unjudged) try testing.expectEqualStrings(new, core.history.system(attempts[0]).?.text);
    }
}
