//! Running other programs.

const std = @import("std");
const core = @import("core");
const Store = @import("store.zig").Store;

const output_limit: std.Io.Limit = .limited(64 * 1024 * 1024);

/// Where to find the system. The tests point these somewhere else.
pub const Machine = struct {
    nix_store: []const u8 = "nix-store",
    journalctl: []const u8 = "journalctl",
    git: []const u8 = "git",
    sudo: []const u8 = "sudo",
    notify_send: []const u8 = "notify-send",
    current_system: []const u8 = "/run/current-system",
    booted_kernel: []const u8 = "/run/booted-system/kernel",
    system_profile: []const u8 = "/nix/var/nix/profiles/system",
    /// Linux makes up a new one at every start.
    boot_id: []const u8 = "/proc/sys/kernel/random/boot_id",
};

/// What to do with the complaints of a program that fails.
pub const Complaints = enum { show, hide };

/// Runs a program and returns what it prints, which lives in `arena`.
/// `CommandFailed` if it reports a failure.
pub fn output(io: std.Io, arena: std.mem.Allocator, argv: []const []const u8, complaints: Complaints) ![]const u8 {
    const result = try std.process.run(arena, io, .{ .argv = argv, .stdout_limit = output_limit });
    if (result.term.success()) return result.stdout;
    switch (complaints) {
        .show => std.debug.print("{s}", .{result.stderr}),
        .hide => {},
    }
    return error.CommandFailed;
}

/// Runs a program with the terminal to itself. Ctrl-C goes to every program in
/// the terminal, but only that one should stop for it: this one still has to
/// write down how it ended.
pub fn wait(io: std.Io, argv: []const []const u8, cwd: std.process.Child.Cwd) !core.verdict.Exit {
    const shield: Shield = .raise();
    defer shield.lower();
    interrupted.store(false, .monotonic);

    var child = try std.process.spawn(io, .{ .argv = argv, .cwd = cwd });
    const code: u8 = switch (try child.wait(io)) {
        .exited => |code| code,
        .signal => |signal| if (signal == .INT) return .interrupted else signalCode(signal),
        .stopped => |signal| signalCode(signal),
        .unknown => 1,
    };
    // Nix answers Ctrl-C with an ordinary 1, so the code does not tell.
    if (code != 0 and interrupted.load(.monotonic)) return .interrupted;
    return .{ .code = code };
}

/// As shells do it, so that a program that was killed does not look like one
/// that was stopped with Ctrl-C.
fn signalCode(signal: std.posix.SIG) u8 {
    return std.math.lossyCast(u8, 128 + @as(u32, @backingInt(signal)));
}

/// Keeps Ctrl-C from ending this program while it is up. Programs started
/// meanwhile stop for it as usual.
pub const Shield = struct {
    previous: std.posix.Sigaction,

    /// Put it down with `lower`.
    pub fn raise() Shield {
        var previous: std.posix.Sigaction = undefined;
        std.posix.sigaction(.INT, &.{
            // A handler, as an ignored signal would stay ignored in the
            // programs that are started.
            .handler = .{ .handler = noteInterrupt },
            .mask = std.posix.sigemptyset(),
            .flags = std.posix.SA.RESTART,
        }, &previous);
        return .{ .previous = previous };
    }

    /// Makes Ctrl-C do what it did before.
    pub fn lower(self: Shield) void {
        std.posix.sigaction(.INT, &self.previous, null);
    }
};

/// The one global here: a signal handler has nowhere else to write.
var interrupted: std.atomic.Value(bool) = .init(false);

fn noteInterrupt(_: std.posix.SIG) callconv(.c) void {
    interrupted.store(true, .monotonic);
}

/// The code to pass on. 130 for Ctrl-C, as shells do.
pub fn exitCode(exit: core.verdict.Exit) u8 {
    return switch (exit) {
        .code => |code| code,
        .interrupted => core.verdict.interrupted_code,
    };
}

/// Where a link points. Null if there is no such link.
pub fn readLink(io: std.Io, arena: std.mem.Allocator, path: []const u8) ?[]const u8 {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = std.Io.Dir.cwd().readLink(io, path, &buffer) catch return null;
    return arena.dupe(u8, buffer[0..len]) catch null;
}

/// The system a link points at. Null if there is none.
pub fn systemAt(io: std.Io, arena: std.mem.Allocator, path: []const u8) ?core.StorePath {
    return core.StorePath.parse(readLink(io, arena, path) orelse return null) catch null;
}

/// Tells whether the machine was restarted in between. `NoBootId` rather than
/// an empty one, as that would make all boots look the same.
pub fn bootId(io: std.Io, arena: std.mem.Allocator, machine: Machine) ![]const u8 {
    const file = try std.Io.Dir.cwd().openFile(io, machine.boot_id, .{});
    defer file.close(io);
    // The kernel says that the file has 0 bytes, so read until it ends.
    var buffer: [64]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    const text = try reader.interface.allocRemaining(arena, .limited(1024));
    const id = std.mem.trim(u8, text, "\n");
    return if (id.len > 0) id else error.NoBootId;
}

/// The system that boots by default. The profile points at a generation, which
/// points at the system.
pub fn bootDefault(io: std.Io, arena: std.mem.Allocator, machine: Machine) ?core.StorePath {
    const target = readLink(io, arena, machine.system_profile) orelse return null;
    const dir = std.fs.path.dirname(machine.system_profile) orelse return null;
    return systemAt(io, arena, std.fs.path.resolve(arena, &.{ dir, target }) catch return null);
}

/// Saves the package list of a system, unless that has been done. A damaged
/// list counts as none, so this also repairs it.
pub fn savePackages(store: Store, arena: std.mem.Allocator, machine: Machine, system: core.StorePath) !void {
    const saved = store.packages(arena, system) catch null;
    if (saved != null) return;
    const text = try output(store.io, arena, &.{ machine.nix_store, "--query", "--requisites", system.text }, .show);
    try store.savePackages(arena, system, text);
}

test "a program that was killed was not stopped with Ctrl-C" {
    const cases = [_]struct { []const u8, core.verdict.Exit }{
        .{ "exit 3", .{ .code = 3 } },
        .{ "kill -KILL $$", .{ .code = 137 } },
        .{ "kill -INT $$", .interrupted },
        // Ctrl-C reaches both, and the program answers as Nix does.
        .{ "kill -INT $PPID; sleep 0.1; exit 1", .interrupted },
        // It went on and finished all the same.
        .{ "kill -INT $PPID; sleep 0.1; exit 0", .{ .code = 0 } },
    };
    for (cases) |case|
        try std.testing.expectEqual(case[1], try wait(std.testing.io, &.{ "sh", "-c", case[0] }, .inherit));
}

test "reads the boot id from the kernel" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const id = try bootId(std.testing.io, arena.allocator(), .{});
    try std.testing.expectEqual(36, id.len); // a UUID
    try std.testing.expectError(error.NoBootId, bootId(std.testing.io, arena.allocator(), .{ .boot_id = "/dev/null" }));
}
