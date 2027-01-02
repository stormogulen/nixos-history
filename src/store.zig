//! The files on disk. Everything here touches the system, so it stays out of
//! the core.
//!
//!     DIR/history.jsonl         the events, see log.zig
//!     DIR/packages/<hash>.txt   the store paths of one system
//!     DIR/available.json        the latest check for updates
//!     DIR/bisect.json           a search for a broken commit, while it lasts
//!     DIR/*.lock                held while a rebuild, check or search runs

const std = @import("std");
const core = @import("core");

const max_file_size: std.Io.Limit = .limited(64 * 1024 * 1024);

/// `packages/<hash>.txt`
const PackagesPath = struct {
    buffer: ["packages/".len + core.StorePath.hash_len + ".txt".len]u8,

    fn init(system: core.StorePath) PackagesPath {
        var self: PackagesPath = .{ .buffer = undefined };
        // It always fits, as every hash has the same length.
        _ = std.fmt.bufPrint(&self.buffer, "packages/{s}.txt", .{system.hash()}) catch unreachable;
        return self;
    }
};

/// The open directory with the history.
pub const Store = struct {
    io: std.Io,
    dir: std.Io.Dir,

    /// Opens a directory that exists. `close` it afterwards.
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

    /// Closes the directory.
    pub fn close(self: *Store) void {
        self.dir.close(self.io);
        self.* = undefined;
    }

    /// Reads the whole history, which lives in `arena`. If a line is damaged,
    /// `diagnostics` says which.
    pub fn attempts(self: Store, arena: std.mem.Allocator, diagnostics: *core.log.Diagnostics) ![]const core.history.Attempt {
        const bytes = try self.dir.readFileAlloc(self.io, "history.jsonl", arena, max_file_size);
        const log = try core.log.decode(arena, bytes, diagnostics);
        return core.history.attempts(arena, log.events, diagnostics);
    }

    /// Lets one program at a time do something. `WouldBlock` if another one is at
    /// it. Closing the file ends it, and so does the end of the program.
    pub fn lock(self: Store, name: []const u8) !std.Io.File {
        return self.dir.createFile(self.io, name, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true });
    }

    /// Null when no package list was saved for this system. An empty one is what
    /// a power cut can leave behind, as every system has packages.
    pub fn packages(self: Store, arena: std.mem.Allocator, system: core.StorePath) !?core.package.PackageSet {
        const name: PackagesPath = .init(system);
        const text = self.dir.readFileAlloc(self.io, &name.buffer, arena, max_file_size) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        const set = try core.package.PackageSet.parse(arena, text);
        return if (set.sorted.len > 0) set else null;
    }

    /// The latest result of a check for updates.
    pub fn available(self: Store, arena: std.mem.Allocator) !?core.available.Available {
        const text = self.dir.readFileAlloc(self.io, "available.json", arena, max_file_size) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        return core.available.Available.decode(arena, text);
    }

    /// Replaces the latest result of a check.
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

    /// Replaces the search under way.
    pub fn saveSession(self: Store, scratch: std.mem.Allocator, value: core.bisect.Session) !void {
        var text: std.Io.Writer.Allocating = .init(scratch);
        try value.encode(&text.writer);
        try self.replace(scratch, "bisect.json", text.written());
    }

    /// Deletes a file or a link. It is fine if there is none, but one that stays
    /// is an error, as it would be taken for a new one.
    pub fn remove(self: Store, name: []const u8) !void {
        self.dir.deleteFile(self.io, name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }

    /// Saves the store paths of a system. `NoPackages` if there are none.
    pub fn savePackages(self: Store, scratch: std.mem.Allocator, system: core.StorePath, text: []const u8) !void {
        const set = try core.package.PackageSet.parse(scratch, text);
        if (set.sorted.len == 0) return error.NoPackages;
        const name: PackagesPath = .init(system);
        try self.dir.createDirPath(self.io, "packages");
        try self.replace(scratch, &name.buffer, text);
    }

    /// The file gets its name when all of it is on the disk, so that a
    /// half-written one is never read, not even after a power cut.
    fn replace(self: Store, scratch: std.mem.Allocator, name: []const u8, text: []const u8) !void {
        const partial = try std.fmt.allocPrint(scratch, "{s}.partial", .{name});
        {
            const file = try self.dir.createFile(self.io, partial, .{});
            defer file.close(self.io);
            try file.writeStreamingAll(self.io, text);
            try file.sync(self.io);
        }
        try self.dir.rename(partial, self.dir, name, self.io);
        // The new name is in the directory, which is written apart from the file.
        const parent = try self.dir.openDir(self.io, std.fs.path.dirname(name) orelse ".", .{ .iterate = true });
        defer parent.close(self.io);
        try (std.Io.File{ .handle = parent.handle, .flags = .{ .nonblocking = false } }).sync(self.io);
    }

    /// Adds one event. The lock keeps two running copies from writing over each
    /// other, and a line that was cut short earlier is removed.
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
    const damaged = try std.mem.concat(a, u8, &.{ whole, "{\"v\":1,\"id\":\"01KD8Z", &@as([500]u8, @splat('0')) });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "history.jsonl", .data = damaged });
    try store.append(a, second);
    const repaired = try tmp.dir.readFileAlloc(testing.io, "history.jsonl", a, max_file_size);
    try testing.expect(std.mem.startsWith(u8, repaired, whole));
    try testing.expect(std.mem.endsWith(u8, repaired, "\n")); // nothing is left of the broken line

    var diagnostics: core.log.Diagnostics = .{};
    const attempts = try store.attempts(a, &diagnostics);
    try testing.expectEqual(1, attempts.len);
    try testing.expectEqual(.cancelled, std.meta.activeTag(attempts[0].outcome.?));
}

test "a link that cannot be deleted is an error, a missing one is not" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store: Store = .{ .io = testing.io, .dir = tmp.dir };
    try store.remove("available");
    try tmp.dir.symLink(testing.io, "/nix/store/old", "available", .{});
    try store.remove("available");
    var buffer: [64]u8 = undefined;
    try testing.expectError(error.FileNotFound, tmp.dir.readLink(testing.io, "available", &buffer));
    // Only a file or a link can be deleted this way.
    try tmp.dir.createDirPath(testing.io, "available");
    try testing.expectError(error.IsDir, store.remove("available"));
}

test "a package list that a power cut emptied counts as none" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const store: Store = .{ .io = testing.io, .dir = tmp.dir };
    const system: core.StorePath = .{ .text = "/nix/store/00000000000000000000000000000001-nixos-system-vm-26.11" };
    try testing.expectError(error.NoPackages, store.savePackages(a, system, ""));
    try tmp.dir.createDirPath(testing.io, "packages");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "packages/00000000000000000000000000000001.txt", .data = "" });
    try testing.expectEqual(null, try store.packages(a, system));
    try store.savePackages(a, system, system.text);
    try testing.expectEqual(1, (try store.packages(a, system)).?.sorted.len);
}

test "only one program at a time holds a lock" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store: Store = .{ .io = testing.io, .dir = tmp.dir };
    const first = try store.lock("x.lock");
    try testing.expectError(error.WouldBlock, store.lock("x.lock"));
    first.close(testing.io);
    (try store.lock("x.lock")).close(testing.io);
}
