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

pub const Bisector = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    store: Store,
    /// The absolute path of the store's directory.
    store_path: []const u8,
    /// The command that builds the config in `{dir}`.
    build: []const []const u8,
    out: *std.Io.Writer,
    machine: programs.Machine = .{},

    pub fn start(self: Bisector, repository: []const u8, ends: core.bisect.Ends) !void {
        if (try self.store.session(self.arena) != null) return error.AlreadySearching;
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

    /// Records the answer for the commit that is running now.
    pub fn answer(self: Bisector, verdict: core.bisect.Verdict) !void {
        const session = (try self.store.session(self.arena)) orelse return error.NotSearching;
        switch (try core.bisect.next(session.verdicts)) {
            .candidate => |i| try self.proceed(try session.with(self.arena, i, verdict)),
            .found, .one_of => try self.proceed(session),
        }
    }

    /// Goes on after a restart, which has ended the test.
    pub fn again(self: Bisector) !void {
        try self.proceed((try self.store.session(self.arena)) orelse return error.NotSearching);
    }

    pub fn stop(self: Bisector) !void {
        if (try self.store.session(self.arena) == null) return error.NotSearching;
        try self.finish();
        try self.out.writeAll("The search is over, and your usual system is back.\n");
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
                    if (try self.tryOut(session.repository, commit)) return;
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
    fn tryOut(self: Bisector, repository: []const u8, commit: Commit) !bool {
        const dir = try self.path("bisecting");
        const link = try self.path("bisect-system");
        try self.store.dir.deleteTree(self.io, "bisecting");
        defer self.store.dir.deleteTree(self.io, "bisecting") catch {};
        // A clone rather than plain files, as flakes want a repository.
        _ = try programs.output(self.io, self.arena, &.{ self.machine.git, "clone", "--quiet", "--shared", "--no-checkout", repository, dir });
        _ = try self.git(dir, &.{ "checkout", "--quiet", commit.text });

        self.store.dir.deleteFile(self.io, "bisect-system") catch {};
        const command = try core.template.render(self.arena, self.build, &.{ .{ .name = "{dir}", .text = dir }, .{ .name = "{link}", .text = link } });
        const built = programs.exitCode(try programs.wait(self.io, command, .{ .path = dir }));
        // Ctrl-C is not a verdict on the commit.
        if (built == 130) return error.Interrupted;
        if (built != 0) return false;
        const system = programs.systemAt(self.io, self.arena, link) orelse return error.NoSystemBuilt;

        const status = try self.activate(system.text);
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
        self.store.dir.deleteFile(self.io, "bisect-system") catch {};
        try self.out.flush();
        if (try self.activate(self.machine.system_profile) != 0)
            try self.out.writeAll("Your usual system did not come back cleanly. A restart brings it back.\n");
    }

    fn title(self: Bisector, session: Session, commit: Commit) ![]const u8 {
        const text = try self.git(session.repository, &.{ "show", "--no-patch", "--format=%h  %s", commit.text });
        return std.mem.trim(u8, text, "\n");
    }

    fn git(self: Bisector, dir: []const u8, args: []const []const u8) ![]const u8 {
        const command = [_][]const u8{ self.machine.git, "-C", dir };
        return programs.output(self.io, self.arena, try std.mem.concat(self.arena, []const u8, &.{ &command, args }));
    }

    fn path(self: Bisector, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena, &.{ self.store_path, name });
    }
};

/// Turns what the user typed, such as `HEAD~5`, into a commit.
pub fn resolve(io: std.Io, arena: std.mem.Allocator, machine: programs.Machine, repository: []const u8, name: []const u8) !Commit {
    const spec = try std.fmt.allocPrint(arena, "{s}^{{commit}}", .{name});
    const text = try programs.output(io, arena, &.{ machine.git, "-C", repository, "rev-parse", "--verify", "--quiet", "--end-of-options", spec });
    return .parse(std.mem.trim(u8, text, "\n"));
}
