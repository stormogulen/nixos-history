//! Runs the search in bisect.zig on the real system.
//!
//! Each commit is built in a clone, so the repository stays as it is. NixOS
//! only gets it as a `test`, so a restart always brings the usual system back.

const std = @import("std");
const core = @import("core");
const programs = @import("programs.zig");
const Store = @import("store.zig").Store;

const Session = core.bisect.Session;
const Commit = core.event.Commit;

/// The commands behind `nixos-history bisect`. What it allocates lives in `arena`.
pub const Bisector = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    store: Store,
    /// The absolute path of the store's directory.
    store_path: []const u8,
    /// The command that builds the config in `{dir}`, if known.
    build: ?[]const []const u8,
    out: *std.Io.Writer,
    machine: programs.Machine = .{},

    /// Begins a search and runs the first commit to test. `AlreadySearching`,
    /// `SameCommit`, `UnknownBuild` and `CommitsNotInLine` say why it cannot.
    pub fn start(self: Bisector, repository: []const u8, ends: core.bisect.Ends) !void {
        if (try self.store.session(self.arena) != null) return error.AlreadySearching;
        if (std.mem.eql(u8, ends.worked.text, ends.broke.text)) return error.SameCommit;
        if (self.build == null) return error.UnknownBuild;
        const ancestor = try programs.wait(self.io, &.{ self.machine.git, "-C", repository, "merge-base", "--is-ancestor", ends.worked.text, ends.broke.text }, .inherit);
        if (programs.exitCode(ancestor) != 0) return error.CommitsNotInLine;

        const range = try std.fmt.allocPrint(self.arena, "{s}..{s}", .{ ends.worked.text, ends.broke.text });
        // Only the main line: what was merged came in with the merge.
        const text = try self.git(repository, &.{ "rev-list", "--reverse", "--first-parent", range });
        var commits: std.ArrayList(Commit) = .empty;
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| try commits.append(self.arena, try .parse(line));
        const verdicts = try self.arena.alloc(?core.bisect.Verdict, commits.items.len);
        @memset(verdicts, null);

        try self.proceed(.{ .repository = repository, .commits = commits.items, .verdicts = verdicts });
    }

    /// Records the answer for the commit under test. `NothingRan`,
    /// `OtherSystem` and `Restarted` say why it cannot be about that commit.
    pub fn answer(self: Bisector, verdict: core.bisect.Verdict) !void {
        const session = (try self.store.session(self.arena)) orelse return error.NotSearching;
        const candidate = programs.systemAt(self.io, self.arena, try self.path("bisect-system")) orelse return error.NothingRan;
        const boot = session.boot orelse return error.NothingRan;
        if (std.mem.eql(u8, boot, try programs.bootId(self.io, self.arena, self.machine))) {
            const running = programs.systemAt(self.io, self.arena, self.machine.current_system) orelse return error.OtherSystem;
            if (!running.eql(candidate)) return error.OtherSystem;
        } else switch (verdict) {
            // A restart ends the test, so what works now is the usual system.
            .worked => return error.Restarted,
            // It may have crashed, which is an answer too.
            .broke, .skip => {},
        }
        switch (try core.bisect.next(session.verdicts)) {
            .candidate => |i| try self.proceed(try session.with(self.arena, i, verdict)),
            .found, .one_of => try self.proceed(session),
        }
    }

    /// Goes on after a restart, which has ended the test.
    pub fn again(self: Bisector) !void {
        try self.proceed((try self.store.session(self.arena)) orelse return error.NotSearching);
    }

    /// Gives up and brings the usual system back. Does not read the saved
    /// search, so that it also gets rid of a damaged one.
    pub fn stop(self: Bisector) !void {
        self.store.dir.access(self.io, "bisect.json", .{}) catch |err| return if (err == error.FileNotFound) error.NotSearching else err;
        try self.finish();
        try self.out.writeAll("The search is over.\n");
    }

    /// Goes on until there is something to test or the answer is known.
    fn proceed(self: Bisector, first: Session) !void {
        var session = first;
        while (true) {
            const step = core.bisect.next(session.verdicts) catch |err| {
                try self.finish();
                return err;
            };
            try self.store.saveSession(self.arena, session);
            switch (step) {
                .candidate => |i| {
                    const commit = session.commits[i];
                    try self.out.print("Building {s} ({d} more to test at most)\n", .{ try self.title(session, commit), try core.bisect.testsLeft(session.verdicts) });
                    try self.out.flush();
                    if (try self.tryOut(session, commit)) return;
                    try self.out.writeAll("It does not build, so it is skipped.\n");
                    session = try session.with(self.arena, i, .skip);
                },
                .found => |i| {
                    try self.out.print("\nFound it. This is where it broke:\n\n{s}\n", .{try self.git(session.repository, &.{ "show", "--stat", "--format=%h  %s%n%an, %ad", "--date=short", session.commits[i].text })});
                    return self.finish();
                },
                .one_of => |range| {
                    try self.out.writeAll("\nIt broke in one of these. The others could not be tested:\n\n");
                    for (session.commits[range.first .. range.last + 1]) |commit| try self.out.print("  {s}\n", .{try self.title(session, commit)});
                    return self.finish();
                },
            }
        }
    }

    /// Builds a commit and lets NixOS switch to it. False if it does not build.
    fn tryOut(self: Bisector, session: Session, commit: Commit) !bool {
        const repository = session.repository;
        const build = self.build orelse return error.UnknownBuild;
        // The config can be in a directory of a larger repository.
        const root = std.mem.trimEnd(u8, try self.git(repository, &.{ "rev-parse", "--show-toplevel" }), "\n");
        const inside = std.mem.trimEnd(u8, try self.git(repository, &.{ "rev-parse", "--show-prefix" }), "/\n");
        const clone = try self.path("bisecting");
        const dir = if (inside.len > 0) try std.fs.path.join(self.arena, &.{ clone, inside }) else clone;
        const link = try self.path("bisect-system");
        try self.store.dir.deleteTree(self.io, "bisecting");
        // Best effort: the next build deletes it first.
        defer self.store.dir.deleteTree(self.io, "bisecting") catch {};
        // A clone rather than plain files, as flakes want a repository.
        _ = try programs.output(self.io, self.arena, &.{ self.machine.git, "clone", "--quiet", "--shared", "--no-checkout", root, clone }, .show);
        _ = try self.git(clone, &.{ "checkout", "--quiet", commit.text });
        // The directory of the config may be younger than the commit.
        std.Io.Dir.cwd().access(self.io, dir, .{}) catch return false;

        try self.store.remove("bisect-system");
        const command = try core.template.render(self.arena, build, &.{ .{ .name = "{dir}", .text = dir }, .{ .name = "{link}", .text = link } });
        switch (try programs.wait(self.io, command, .{ .path = dir })) {
            .code => |code| if (code != 0) return false,
            .interrupted => return error.Interrupted, // not a verdict on the commit
        }
        const system = programs.systemAt(self.io, self.arena, link) orelse return error.NoSystemBuilt;

        // Before the switch, as that may be the last thing this boot does.
        var tested = session;
        tested.boot = try programs.bootId(self.io, self.arena, self.machine);
        try self.store.saveSession(self.arena, tested);
        const status = try self.activate(system.text);
        // With a wrong password or Ctrl-C, NixOS never began to switch. A
        // verdict would then be about another system.
        const running = programs.systemAt(self.io, self.arena, self.machine.current_system);
        if (running == null or !running.?.eql(system)) {
            try self.store.remove("bisect-system");
            return error.NotSwitched;
        }
        if (status != 0) try self.out.print("NixOS reported a problem while switching (status {d}).\n", .{status});
        if (self.hasOtherKernel(system)) try self.out.writeAll("Note: this system has another kernel, which a test does not load.\n");
        try self.out.writeAll(
            \\
            \\It is running now. Try it, and then say how it went:
            \\
            \\  nixos-history bisect worked
            \\  nixos-history bisect broke
            \\  nixos-history bisect skip     if you cannot tell
            \\
        );
        return true;
    }

    fn activate(self: Bisector, system: []const u8) !u8 {
        const program = try std.fs.path.join(self.arena, &.{ system, "bin/switch-to-configuration" });
        return programs.exitCode(try programs.wait(self.io, &.{ self.machine.sudo, program, "test" }, .inherit));
    }

    fn hasOtherKernel(self: Bisector, system: core.StorePath) bool {
        const booted = programs.readLink(self.io, self.arena, self.machine.booted_kernel) orelse return false;
        const name = std.fs.path.join(self.arena, &.{ system.text, "kernel" }) catch return false;
        const kernel = programs.readLink(self.io, self.arena, name) orelse return false;
        return !std.mem.eql(u8, booted, kernel);
    }

    /// Brings back the system that boots by default.
    fn finish(self: Bisector) !void {
        try self.store.dir.deleteFile(self.io, "bisect.json");
        // Best effort: without a session, nothing reads it.
        self.store.dir.deleteFile(self.io, "bisect-system") catch {};
        try self.out.flush();
        // After a restart, or when nothing had to be tested, it never left.
        const usual = programs.bootDefault(self.io, self.arena, self.machine);
        const running = programs.systemAt(self.io, self.arena, self.machine.current_system);
        if (usual != null and running != null and usual.?.eql(running.?)) return self.out.writeAll("Your usual system is running.\n");
        try self.out.writeAll(if (try self.activate(self.machine.system_profile) == 0)
            "Your usual system is back.\n"
        else
            "Your usual system did not come back cleanly. A restart brings it back.\n");
    }

    fn title(self: Bisector, session: Session, commit: Commit) ![]const u8 {
        const text = try self.git(session.repository, &.{ "show", "--no-patch", "--format=%h  %s", commit.text });
        return std.mem.trim(u8, text, "\n");
    }

    fn git(self: Bisector, dir: []const u8, args: []const []const u8) ![]const u8 {
        const command = [_][]const u8{ self.machine.git, "-C", dir };
        return programs.output(self.io, self.arena, try std.mem.concat(self.arena, []const u8, &.{ &command, args }), .show);
    }

    fn path(self: Bisector, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena, &.{ self.store_path, name });
    }
};

/// Turns what the user typed, such as `HEAD~5`, into a commit.
pub fn resolve(io: std.Io, arena: std.mem.Allocator, machine: programs.Machine, repository: []const u8, name: []const u8) !Commit {
    const spec = try std.fmt.allocPrint(arena, "{s}^{{commit}}", .{name});
    const text = try programs.output(io, arena, &.{ machine.git, "-C", repository, "rev-parse", "--verify", "--quiet", "--end-of-options", spec }, .hide);
    return .parse(std.mem.trim(u8, text, "\n"));
}

const testing = std.testing;

// The tests search a real Git repository. Shell scripts play the part of the
// build and of sudo: a commit "runs" when the link `current` points at it.
const Scene = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8 = "",
    repository: []const u8 = "repo",
    boots: u8 = 0,
    store: Store = undefined,
    text: std.Io.Writer.Allocating = undefined,

    const usual = "/nix/store/00000000000000000000000000000000-usual";

    fn init() Scene {
        return .{ .tmp = testing.tmpDir(.{}), .arena = .init(testing.allocator) };
    }

    fn deinit(self: *Scene) void {
        self.store.close();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    /// Makes eight commits. In each, the file `n` holds its number.
    fn setUp(self: *Scene) !void {
        const a = self.arena.allocator();
        self.root = try self.tmp.dir.realPathFileAlloc(testing.io, ".", a);
        self.store = try .openOrCreate(testing.io, try self.at("state"));
        self.text = .init(a);
        try self.restart();
        try self.script("build", "[ $(cat \"$1/n\") = \"$(cat \"$R/unbuildable\" 2>/dev/null)\" ] && exit 1; ln -s /nix/store/0000000000000000000000000000000$(cat \"$1/n\")-system \"$2\"");
        try self.script("sudo", "[ -e \"$R/locked\" ] && exit 1; S=${1%/bin/*}; [ \"$S\" = \"$R/profile\" ] && S=" ++ usual ++ "; ln -sfn \"$S\" \"$R/current\"");
        try self.script("commit", "cd \"$R\"; git init -q repo; cd repo; for i in 1 2 3 4 5 6 7 8; do echo $i > n; git add n; git -c user.name=t -c user.email=t@t commit -qm \"change $i\"; done");
        _ = try programs.output(testing.io, a, &.{try self.at("commit")}, .show);
    }

    fn at(self: *Scene, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena.allocator(), &.{ self.root, name });
    }

    fn script(self: *Scene, name: []const u8, body: []const u8) !void {
        const text = try std.fmt.allocPrint(self.arena.allocator(), "#!/bin/sh\nR='{s}'\n{s}\n", .{ self.root, body });
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = text, .flags = .{ .permissions = .executable_file } });
    }

    fn bisector(self: *Scene) !Bisector {
        return .{
            .io = testing.io,
            .arena = self.arena.allocator(),
            .store = self.store,
            .store_path = try self.at("state"),
            .build = try self.arena.allocator().dupe([]const u8, &.{ try self.at("build"), "{dir}", "{link}" }),
            .out = &self.text.writer,
            .machine = .{ .sudo = try self.at("sudo"), .current_system = try self.at("current"), .system_profile = try self.at("profile"), .boot_id = try self.at("boot_id") },
        };
    }

    fn start(self: *Scene, worked: []const u8, broke: []const u8) !void {
        const b = try self.bisector();
        const repository = try self.at(self.repository);
        const a = self.arena.allocator();
        try b.start(repository, .{
            .worked = try resolve(testing.io, a, b.machine, repository, worked),
            .broke = try resolve(testing.io, a, b.machine, repository, broke),
        });
    }

    /// The number of the commit that is running.
    fn running(self: *Scene) !u8 {
        const system = programs.systemAt(testing.io, self.arena.allocator(), try self.at("current")) orelse return error.NothingRuns;
        return std.fmt.charToDigit(system.hash()[31], 10);
    }

    /// The usual system comes back, in a new boot.
    fn restart(self: *Scene) !void {
        self.boots += 1;
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = "boot_id", .data = &.{ '0' + self.boots, '\n' } });
        try self.run(usual);
    }

    /// Something else puts a system in use.
    fn run(self: *Scene, system: []const u8) !void {
        self.tmp.dir.deleteFile(testing.io, "current") catch |err| if (err != error.FileNotFound) return err;
        try self.tmp.dir.symLink(testing.io, system, "current", .{});
    }

    fn answers(self: *Scene) !usize {
        var count: usize = 0;
        for ((try self.store.session(self.arena.allocator())).?.verdicts) |verdict| count += @intFromBool(verdict != null);
        return count;
    }

    /// Answers truthfully until the search is over.
    fn search(self: *Scene, culprit: u8) !void {
        while (try self.store.session(self.arena.allocator()) != null)
            try (try self.bisector()).answer(if (try self.running() >= culprit) .broke else .worked);
    }

    fn said(self: *Scene, text: []const u8) bool {
        return std.mem.find(u8, self.text.written(), text) != null;
    }
};

test "finds the commit and brings the usual system back" {
    for (2..9) |culprit| {
        var scene: Scene = .init();
        defer scene.deinit();
        try scene.setUp();
        try scene.start("HEAD~7", "HEAD");
        try scene.search(@intCast(culprit));
        try testing.expect(scene.said("Found it."));
        const name = try std.fmt.allocPrint(scene.arena.allocator(), "  change {d}\nt, ", .{culprit});
        try testing.expect(scene.said(name));
        try testing.expectEqual(0, try scene.running());
    }
}

test "skips a commit that does not build" {
    var scene: Scene = .init();
    defer scene.deinit();
    try scene.setUp();
    try scene.tmp.dir.writeFile(testing.io, .{ .sub_path = "unbuildable", .data = "5" });
    try scene.start("HEAD~7", "HEAD");
    try scene.search(5);
    try testing.expect(scene.said("It does not build, so it is skipped."));
    try testing.expect(scene.said("It broke in one of these."));
    try testing.expect(scene.said("change 5") and scene.said("change 6"));
}

test "does not ask about a system that never started" {
    var scene: Scene = .init();
    defer scene.deinit();
    try scene.setUp();
    try scene.tmp.dir.writeFile(testing.io, .{ .sub_path = "locked", .data = "" });
    try testing.expectError(error.NotSwitched, scene.start("HEAD~7", "HEAD"));
    try testing.expect(!scene.said("It is running now."));
    try testing.expectError(error.NothingRan, (try scene.bisector()).answer(.worked));
    // The search is still there, and goes on once the password is right.
    try scene.tmp.dir.deleteFile(testing.io, "locked");
    try (try scene.bisector()).again();
    try scene.search(3);
    try testing.expect(scene.said("change 3"));
}

test "refuses ends that cannot be searched" {
    var scene: Scene = .init();
    defer scene.deinit();
    try scene.setUp();
    try testing.expectError(error.SameCommit, scene.start("HEAD", "HEAD"));
    try testing.expectError(error.CommitsNotInLine, scene.start("HEAD", "HEAD~1"));
    try testing.expectError(error.NotSearching, (try scene.bisector()).stop());
}

test "tests a config that is in a directory of a larger repository" {
    var scene: Scene = .init();
    defer scene.deinit();
    try scene.setUp();
    const a = scene.arena.allocator();
    try scene.script("move", "cd \"$R/repo\"; for i in 1 2 3; do mkdir -p nixos; echo $i > nixos/n; git add .; git -c user.name=t -c user.email=t@t commit -qm \"nixos $i\"; done");
    _ = try programs.output(testing.io, a, &.{try scene.at("move")}, .show);
    scene.repository = "repo/nixos";
    try scene.start("HEAD~2", "HEAD");
    try testing.expectEqual(2, try scene.running());
    try scene.search(3);
    try testing.expect(scene.said("nixos 3\nt, "));
}

test "a damaged search can be given up, and the usual system is left alone if it runs" {
    var scene: Scene = .init();
    defer scene.deinit();
    try scene.setUp();
    try scene.store.dir.writeFile(testing.io, .{ .sub_path = "bisect.json", .data = "{" });
    try testing.expectError(error.InvalidSession, (try scene.bisector()).again());
    try scene.run(Scene.usual ++ "-system");
    try scene.tmp.dir.symLink(testing.io, Scene.usual ++ "-system", "system-1-link", .{});
    try scene.tmp.dir.symLink(testing.io, "system-1-link", "profile", .{});
    try scene.tmp.dir.writeFile(testing.io, .{ .sub_path = "locked", .data = "" }); // sudo would fail
    try (try scene.bisector()).stop();
    try testing.expect(scene.said("Your usual system is running."));
    try testing.expectError(error.NotSearching, (try scene.bisector()).stop());
}

test "Ctrl-C at the password question is not a test of the commit" {
    var scene: Scene = .init();
    defer scene.deinit();
    try scene.setUp();
    try scene.script("sudo", "kill -INT $PPID; sleep 0.1; exit 1");
    try testing.expectError(error.NotSwitched, scene.start("HEAD~7", "HEAD"));
    try testing.expectError(error.NothingRan, (try scene.bisector()).answer(.worked));
}

test "Ctrl-C during a build does not skip the commit" {
    var scene: Scene = .init();
    defer scene.deinit();
    try scene.setUp();
    try scene.script("build", "kill -INT $PPID; sleep 0.1; exit 1");
    try testing.expectError(error.Interrupted, scene.start("HEAD~7", "HEAD"));
    for ((try scene.store.session(scene.arena.allocator())).?.verdicts) |verdict| try testing.expectEqual(null, verdict);
}

test "refuses an answer about another system than the one under test" {
    var scene: Scene = .init();
    defer scene.deinit();
    try scene.setUp();
    try scene.start("HEAD~7", "HEAD");
    try scene.run(Scene.usual); // a rebuild in between, for one
    for ([_]core.bisect.Verdict{ .worked, .broke, .skip }) |verdict|
        try testing.expectError(error.OtherSystem, (try scene.bisector()).answer(verdict));
    try testing.expectEqual(0, try scene.answers());
    try (try scene.bisector()).again();
    try scene.search(3);
    try testing.expect(scene.said("change 3\nt, "));
}

test "after a restart, a commit can have broken but not worked" {
    for ([_]core.bisect.Verdict{ .broke, .skip }) |verdict| {
        var scene: Scene = .init();
        defer scene.deinit();
        try scene.setUp();
        try scene.start("HEAD~7", "HEAD");
        try scene.restart();
        try testing.expectError(error.Restarted, (try scene.bisector()).answer(.worked));
        try testing.expectEqual(0, try scene.answers());
        try (try scene.bisector()).answer(verdict);
        try testing.expectEqual(1, try scene.answers());
    }
}

test "after a restart, again makes every answer possible" {
    var scene: Scene = .init();
    defer scene.deinit();
    try scene.setUp();
    try scene.start("HEAD~7", "HEAD");
    try scene.restart();
    try (try scene.bisector()).again();
    try (try scene.bisector()).answer(.worked);
    try testing.expectEqual(1, try scene.answers());
}

test "a crash during the switch is an answer" {
    var scene: Scene = .init();
    defer scene.deinit();
    try scene.setUp();
    // What is on the disk when NixOS begins to switch is all that survives.
    try scene.script("sudo", "cp \"$R/state/bisect.json\" \"$R/survives\"; ln -sfn \"${1%/bin/*}\" \"$R/current\"");
    try scene.start("HEAD~7", "HEAD");
    const a = scene.arena.allocator();
    try scene.store.dir.writeFile(testing.io, .{ .sub_path = "bisect.json", .data = try scene.tmp.dir.readFileAlloc(testing.io, "survives", a, .unlimited) });
    try scene.restart();
    try (try scene.bisector()).answer(.broke);
    try testing.expectEqual(1, try scene.answers());
}

test "a search that was saved without its boot has to run the commit again" {
    var scene: Scene = .init();
    defer scene.deinit();
    try scene.setUp();
    try scene.start("HEAD~7", "HEAD");
    const a = scene.arena.allocator();
    var session = (try scene.store.session(a)).?;
    session.boot = null; // as version 0.3.0 left it
    try scene.store.saveSession(a, session);
    try testing.expectError(error.NothingRan, (try scene.bisector()).answer(.broke));
}
