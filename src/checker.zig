//! Finds out what an update would bring, without touching the running system
//! or the repository: it updates and builds a copy.

const std = @import("std");
const core = @import("core");
const programs = @import("programs.zig");
const Ids = @import("ids.zig").Ids;
const Store = @import("store.zig").Store;

const Available = core.available.Available;

/// The command behind `nixos-history check`. What it allocates lives in `arena`.
pub const Checker = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    store: Store,
    /// The absolute path of the store's directory.
    store_path: []const u8,
    commands: core.config.Check,
    repository: core.config.Directory,
    highlight: []const []const u8,
    ids: *Ids,
    machine: programs.Machine = .{},

    /// What was found, and how to say it.
    pub const Report = struct {
        available: Available,
        message: core.available.Message,
    };

    /// Checks, saves the result, and sends a notification if it is news.
    /// `Interrupted` after Ctrl-C, and `SystemChanged` if another system was put
    /// in use meanwhile. What was known before then stays.
    pub fn check(self: Checker) !Report {
        const id = try self.ids.next(); // now, as a check can take hours
        const base = programs.systemAt(self.io, self.arena, self.machine.current_system) orelse return error.NoRunningSystem;
        const result = try self.find(base);
        const running = programs.systemAt(self.io, self.arena, self.machine.current_system) orelse return error.NoRunningSystem;
        if (!running.eql(base)) return error.SystemChanged;
        const available: Available = .{ .id = id, .base = base, .result = result };
        const message = try core.available.message(self.arena, result, try self.changes(available), self.highlight);

        const previous = try self.store.available(self.arena);
        try self.store.saveAvailable(self.arena, available);
        if (core.available.isNews(previous, available)) self.notify(message);
        return .{ .available = available, .message = message };
    }

    fn find(self: Checker, base: core.StorePath) !core.available.Result {
        const dir = try std.fs.path.join(self.arena, &.{ self.store_path, "checking" });
        // Stays after the check, so that Nix keeps the build until the next.
        const link = try std.fs.path.join(self.arena, &.{ self.store_path, "available" });
        try self.store.dir.deleteTree(self.io, "checking");
        // Best effort: the next check deletes it first.
        defer self.store.dir.deleteTree(self.io, "checking") catch {};
        try self.copyRepository(dir);

        const values = [_]core.template.Value{ .{ .name = "{dir}", .text = dir }, .{ .name = "{link}", .text = link } };
        const update = try self.run(self.commands.update, &values, dir);
        if (update != 0) return .{ .failed = .{ .step = .update, .status = update } };

        try self.store.remove("available");
        const build = try self.run(self.commands.build, &values, dir);
        if (build != 0) return .{ .failed = .{ .step = .build, .status = build } };

        const system = programs.systemAt(self.io, self.arena, link) orelse return error.NoSystemBuilt;
        if (system.eql(base)) return .up_to_date;
        for ([_]core.StorePath{ base, system }) |s| try programs.savePackages(self.store, self.arena, self.machine, s);
        return .{ .update = .{ .system = system, .changes = (try self.compare(base, system)).len } };
    }

    /// Returns the exit code. Ctrl-C says nothing about the update, so it ends
    /// the check.
    fn run(self: Checker, words: []const []const u8, values: []const core.template.Value, dir: []const u8) !u8 {
        return switch (try programs.wait(self.io, try core.template.render(self.arena, words, values), .{ .path = dir })) {
            .code => |code| code,
            .interrupted => error.Interrupted,
        };
    }

    /// With everything in it, also files that Git does not know yet: that is
    /// what a rebuild would use.
    fn copyRepository(self: Checker, dir: []const u8) !void {
        try self.store.dir.createDirPath(self.io, "checking");
        const source = try std.fs.path.join(self.arena, &.{ self.repository.path, "." });
        // -P copies links as links, or a `result` link would copy a system.
        const exit = try programs.wait(self.io, &.{ "cp", "-R", "-P", source, dir }, .inherit);
        if (programs.exitCode(exit) != 0) return error.CannotCopyRepository;
    }

    fn changes(self: Checker, available: Available) ![]const core.diff.Change {
        return switch (available.result) {
            .up_to_date, .failed => &.{},
            .update => |update| self.compare(available.base, update.system),
        };
    }

    fn compare(self: Checker, before: core.StorePath, after: core.StorePath) ![]const core.diff.Change {
        return core.diff.diff(
            self.arena,
            (try self.store.packages(self.arena, before)) orelse return error.NoPackageList,
            (try self.store.packages(self.arena, after)) orelse return error.NoPackageList,
        );
    }

    /// Nobody may be there to see it, so a failure does not matter: the result
    /// is saved and printed as well.
    fn notify(self: Checker, message: core.available.Message) void {
        _ = programs.output(self.io, self.arena, &.{ self.machine.notify_send, "--app-name=nixos-history", message.title, message.body }, .hide) catch {};
    }
};

const testing = std.testing;
const old = "/nix/store/00000000000000000000000000000001-nixos-system-vm-26.11";
const new = "/nix/store/00000000000000000000000000000002-nixos-system-vm-26.11";

test "checks a copy, and tells about each update once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const at = struct {
        fn at(allocator: std.mem.Allocator, dir: []const u8, name: []const u8) ![]const u8 {
            return std.fs.path.join(allocator, &.{ dir, name });
        }
    }.at;

    try tmp.dir.createDirPath(testing.io, "repo/.tack");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "repo/.tack/lock", .data = "old" });
    try tmp.dir.symLink(testing.io, "/does/not/exist", "repo/result", .{});
    try tmp.dir.symLink(testing.io, old, "current", .{});
    // The list of a system depends on its name, as with the real nix-store.
    const scripts = [_]struct { []const u8, []const u8 }{
        .{ "nix-store", "echo $3; case $3 in *2-nixos*) V=147;; *) V=146;; esac; echo /nix/store/00000000000000000000000000000009-firefox-$V" },
        .{ "notify", try std.fmt.allocPrint(a, "echo \"$2|$3\" >> '{s}/told'", .{root}) },
        // The build only succeeds if the update reached the copy.
        .{ "build", try std.fmt.allocPrint(a, "[ \"$(cat .tack/lock)\" = new ] && [ ! -e '{s}/broken' ] && ln -s $(cat '{s}/next') \"$1\"", .{ root, root }) },
    };
    for (scripts) |script| try tmp.dir.writeFile(testing.io, .{
        .sub_path = script[0],
        .data = try std.fmt.allocPrint(a, "#!/bin/sh\n{s}\n", .{script[1]}),
        .flags = .{ .permissions = .executable_file },
    });

    const state = try at(a, root, "state");
    var store: Store = try .openOrCreate(testing.io, state);
    defer store.close();
    var ids: Ids = .init(testing.io);
    const checker: Checker = .{
        .io = testing.io,
        .arena = a,
        .store = store,
        .store_path = state,
        .commands = .{ .update = &.{ "sh", "-c", "printf new > .tack/lock" }, .build = &.{ try at(a, root, "build"), "{link}", "{dir}" } },
        .repository = .{ .path = try at(a, root, "repo") },
        .highlight = &.{"firefox"},
        .ids = &ids,
        .machine = .{ .nix_store = try at(a, root, "nix-store"), .notify_send = try at(a, root, "notify"), .current_system = try at(a, root, "current") },
    };

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "next", .data = new });
    for (0..2) |_| {
        const report = try checker.check();
        try testing.expectEqual(1, report.available.result.update.changes);
        try testing.expectEqualStrings("firefox 146 → 147", report.message.body);
    }
    // The repository is as it was, and the copy is gone.
    try testing.expectEqualStrings("old", try tmp.dir.readFileAlloc(testing.io, "repo/.tack/lock", a, .unlimited));
    try testing.expectError(error.FileNotFound, store.dir.access(testing.io, "checking", .{}));

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "broken", .data = "" });
    try testing.expectEqual(.build, (try checker.check()).available.result.failed.step);
    try tmp.dir.deleteFile(testing.io, "broken");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "next", .data = old });
    try testing.expectEqual(.up_to_date, std.meta.activeTag((try checker.check()).available.result));

    // Ctrl-C is not news, and what was known before stays.
    var interrupted = checker;
    interrupted.commands.update = &.{ "sh", "-c", "kill -INT $$" };
    try testing.expectError(error.Interrupted, interrupted.check());
    try testing.expectEqual(.up_to_date, std.meta.activeTag((try store.available(a)).?.result));

    // Nor is a comparison with a system that is no longer in use.
    var overtaken = checker;
    overtaken.commands.update = &.{ "sh", "-c", try std.fmt.allocPrint(a, "printf new > .tack/lock; ln -sfn {s} '{s}/current'", .{ new, root }) };
    const known = (try store.available(a)).?;
    try testing.expectError(error.SystemChanged, overtaken.check());
    try testing.expect(known.id.eql((try store.available(a)).?.id));

    // The id says when a check began, so what happens during it is newer.
    var slow = checker;
    slow.commands.update = &.{ "sh", "-c", "printf new > .tack/lock; sleep 0.2" };
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "next", .data = new });
    const before = std.Io.Timestamp.now(testing.io, .real).toMilliseconds();
    const report = try slow.check();
    try testing.expect(report.available.id.unixMillis() < @as(u64, @intCast(before)) + 200);

    const told = try tmp.dir.readFileAlloc(testing.io, "told", a, .unlimited);
    try testing.expectEqualStrings(
        "Update ready: 1 package would change|firefox 146 → 147\n" ++
            "The newest versions do not build|Your system is unchanged. Wait a few days before you update.\n",
        told,
    );
}
