//! The files on disk. Everything here touches the system, so it stays out of
//! the core.
//!
//!     DIR/history.jsonl         the events, see log.zig
//!     DIR/packages/<hash>.txt   the store paths of one system
//!     DIR/available.json        the latest check for updates
//!     DIR/bisect.json           a search for a broken commit, while it lasts

const std = @import("std");
const core = @import("core");

const max_file_size: std.Io.Limit = .limited(64 * 1024 * 1024);

pub const Store = struct {
    io: std.Io,
    dir: std.Io.Dir,

    pub fn open(io: std.Io, path: []const u8) !Store {
        return .{ .io = io, .dir = try std.Io.Dir.cwd().openDir(io, path, .{}) };
    }

    /// For the default directory, which nobody has made on the first run.
    pub fn openOrCreate(io: std.Io, path: []const u8) !Store {
        const cwd = std.Io.Dir.cwd();
        const store: Store = .{ .io = io, .dir = try cwd.createDirPathOpen(io, path, .{}) };
        const file = try store.dir.createFile(io, "history.jsonl", .{ .truncate = false });
        file.close(io);
        return store;
    }

    pub fn close(self: *Store) void {
        self.dir.close(self.io);
        self.* = undefined;
    }

    pub fn attempts(self: Store, arena: std.mem.Allocator, diagnostics: *core.log.Diagnostics) ![]const core.history.Attempt {
        const bytes = try self.dir.readFileAlloc(self.io, "history.jsonl", arena, max_file_size);
        const log = try core.log.decode(arena, bytes, diagnostics);
        return core.history.attempts(arena, log.events);
    }

    /// Null when no package list was saved for this system.
    pub fn packages(self: Store, arena: std.mem.Allocator, system: core.StorePath) !?core.package.PackageSet {
        const name = try std.fmt.allocPrint(arena, "packages/{s}.txt", .{system.hash()});
        const text = self.dir.readFileAlloc(self.io, name, arena, max_file_size) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        return try core.package.PackageSet.parse(arena, text);
    }

    /// The latest result of a check for updates.
    pub fn available(self: Store, arena: std.mem.Allocator) !?core.available.Available {
        const text = self.dir.readFileAlloc(self.io, "available.json", arena, max_file_size) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        return core.available.Available.decode(arena, text);
    }

    pub fn saveAvailable(self: Store, scratch: std.mem.Allocator, value: core.available.Available) !void {
        var text: std.Io.Writer.Allocating = .init(scratch);
        try value.encode(&text.writer);
        try self.replace(scratch, "available.json", text.written());
    }

    /// The search for a broken commit that is under way, if any.
    pub fn session(self: Store, arena: std.mem.Allocator) !?core.bisect.Session {
        const text = self.dir.readFileAlloc(self.io, "bisect.json", arena, max_file_size) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        return try core.bisect.Session.decode(arena, text);
    }

    pub fn saveSession(self: Store, scratch: std.mem.Allocator, value: core.bisect.Session) !void {
        var text: std.Io.Writer.Allocating = .init(scratch);
        try value.encode(&text.writer);
        try self.replace(scratch, "bisect.json", text.written());
    }

    pub fn hasPackages(self: Store, scratch: std.mem.Allocator, system: core.StorePath) !bool {
        const name = try std.fmt.allocPrint(scratch, "packages/{s}.txt", .{system.hash()});
        self.dir.access(self.io, name, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        return true;
    }

    /// Saves the store paths of a system.
    pub fn savePackages(self: Store, scratch: std.mem.Allocator, system: core.StorePath, text: []const u8) !void {
        _ = try core.package.PackageSet.parse(scratch, text);
        const name = try std.fmt.allocPrint(scratch, "packages/{s}.txt", .{system.hash()});
        try self.dir.createDirPath(self.io, "packages");
        try self.replace(scratch, name, text);
    }

    /// The file gets its name when it is complete, so that a half-written one
    /// is never read.
    fn replace(self: Store, scratch: std.mem.Allocator, name: []const u8, text: []const u8) !void {
        const partial = try std.fmt.allocPrint(scratch, "{s}.partial", .{name});
        try self.dir.writeFile(self.io, .{ .sub_path = partial, .data = text });
        try self.dir.rename(partial, self.dir, name, self.io);
    }

    /// Adds one event. The lock keeps two running copies from writing over each other, and a line that was cut short earlier is removed.
    pub fn append(self: Store, scratch: std.mem.Allocator, event: core.event.Event) !void {
        var line: std.Io.Writer.Allocating = .init(scratch);
        try core.log.encode(&line.writer, event);

        const file = try self.dir.openFile(self.io, "history.jsonl", .{ .mode = .read_write, .lock = .exclusive });
        defer file.close(self.io);

        const bytes = try scratch.alloc(u8, @intCast(try file.length(self.io)));
        const len = try file.readPositionalAll(self.io, bytes, 0);
        var diagnostics: core.log.Diagnostics = .{};
        const log = try core.log.decode(scratch, bytes[0..len], &diagnostics);
        if (log.complete_len < len) try file.setLength(self.io, log.complete_len);
        try file.writePositionalAll(self.io, line.written(), log.complete_len);
        try file.sync(self.io);
    }
};

const testing = std.testing;

test "append repairs a line that was cut short" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const store: Store = .{ .io = testing.io, .dir = tmp.dir };

    const first: core.event.Event = .{
        .id = try core.event.Id.parse("01KD8Z00000000000000000001"),
        .body = .{ .started = .{ .action = .@"switch" } },
    };
    const second: core.event.Event = .{
        .id = try core.event.Id.parse("01KD8Z00000000000000000002"),
        .body = .{ .finished = .{ .attempt = first.id, .outcome = .cancelled } },
    };
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "history.jsonl", .data = "" });
    try store.append(a, first);
    const whole = try tmp.dir.readFileAlloc(testing.io, "history.jsonl", a, max_file_size);
    const damaged = try std.mem.concat(a, u8, &.{ whole, "{\"v\":1,\"id\":\"01KD8Z0000000000000000000000000000000000000000000000" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "history.jsonl", .data = damaged });
    try store.append(a, second);

    var diagnostics: core.log.Diagnostics = .{};
    const attempts = try store.attempts(a, &diagnostics);
    try testing.expectEqual(1, attempts.len);
    try testing.expectEqual(.cancelled, std.meta.activeTag(attempts[0].outcome.?));
}
