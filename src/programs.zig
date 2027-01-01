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
};

pub fn output(io: std.Io, arena: std.mem.Allocator, argv: []const []const u8) ![]const u8 {
    const result = try std.process.run(arena, io, .{ .argv = argv, .stdout_limit = output_limit });
    if (!result.term.success()) return error.CommandFailed;
    return result.stdout;
}

/// Runs a program with the terminal to itself.
pub fn wait(io: std.Io, argv: []const []const u8, cwd: std.process.Child.Cwd) !core.verdict.Exit {
    var child = try std.process.spawn(io, .{ .argv = argv, .cwd = cwd });
    return switch (try child.wait(io)) {
        .exited => |code| .{ .code = code },
        .signal, .stopped, .unknown => .signal,
    };
}

pub fn exitCode(exit: core.verdict.Exit) u8 {
    return switch (exit) {
        .code => |code| code,
        .signal => 130,
    };
}

/// Where a link points. Null if there is no such link.
pub fn readLink(io: std.Io, arena: std.mem.Allocator, path: []const u8) ?[]const u8 {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = std.Io.Dir.cwd().readLink(io, path, &buffer) catch return null;
    return arena.dupe(u8, buffer[0..len]) catch null;
}

pub fn systemAt(io: std.Io, arena: std.mem.Allocator, path: []const u8) ?core.StorePath {
    return core.StorePath.parse(readLink(io, arena, path) orelse return null) catch null;
}

/// Saves the package list of a system, unless that has been done.
pub fn savePackages(store: Store, arena: std.mem.Allocator, machine: Machine, system: core.StorePath) !void {
    if (try store.hasPackages(arena, system)) return;
    const text = try output(store.io, arena, &.{ machine.nix_store, "--query", "--requisites", system.text });
    try store.savePackages(arena, system, text);
}
