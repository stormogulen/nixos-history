//! Combines the config file with what can be found out about this machine.

const std = @import("std");
const core = @import("core");

const Commands = core.config.Commands;
const Directory = core.config.Directory;
const Environ = std.process.Environ.Map;

/// How to rebuild and check here.
pub const Setup = struct {
    commands: Commands,
    repository: ?Directory,
    /// Null if it is not clear how to check for updates here.
    check: ?core.config.Check,
    highlight: []const []const u8,

    /// A mistake in the config file ends the program: the file says what to
    /// run, so guessing would be worse.
    pub fn load(io: std.Io, arena: std.mem.Allocator, environ: *const Environ) !Setup {
        const config = try readConfig(io, arena, try configPath(arena, environ));
        const repository = config.repository orelse findRepository(environ);
        return .{
            .commands = config.commands orelse
                if (try isInstalled(io, arena, environ, "nh")) .nh else .nixos_rebuild,
            .repository = repository,
            .check = config.check orelse
                if (repository) |r| try detectCheck(io, arena, environ, r) else null,
            .highlight = config.highlight,
        };
    }

    /// Prints what `nixos-history config` shows.
    pub fn print(self: Setup, io: std.Io, arena: std.mem.Allocator, history: []const u8) !void {
        var buffer: [1024]u8 = undefined;
        var stdout = std.Io.File.stdout().writer(io, &buffer);
        const out = &stdout.interface;
        try out.print("rebuild     {s}\n", .{try std.mem.join(arena, " ", self.commands.rebuild.words)});
        try out.print("rollback    {s}\n", .{try std.mem.join(arena, " ", self.commands.rollback.words)});
        try out.print("repository  {s}\n", .{if (self.repository) |r| r.path else "(unknown)"});
        if (self.check) |check| {
            try out.print("update      {s}\n", .{try std.mem.join(arena, " ", check.update)});
            try out.print("build       {s}\n", .{try std.mem.join(arena, " ", check.build)});
        } else try out.writeAll("update      (unknown)\n");
        try out.print("history     {s}\n", .{history});
        try out.flush();
    }
};

fn detectCheck(io: std.Io, arena: std.mem.Allocator, environ: *const Environ, repository: Directory) !?core.config.Check {
    var host: [std.posix.HOST_NAME_MAX]u8 = undefined;
    return core.config.Check.detect(arena, .{
        .tack = try exists(io, arena, repository, ".tack/pins.toml"),
        .flake = try exists(io, arena, repository, "flake.nix"),
        .file = if (environ.get("NH_FILE")) |file| within(repository, file) else null,
        .attribute = environ.get("NH_ATTRP"),
        .host = try std.posix.gethostname(&host),
    });
}

/// The path of a file as seen from the repository. Null if it is elsewhere, and
/// then says nothing about how to build this config.
fn within(repository: Directory, file: []const u8) ?[]const u8 {
    const rest = std.mem.cutPrefix(u8, file, repository.path) orelse return null;
    return std.mem.cutPrefix(u8, rest, "/");
}

/// A file that cannot be read is of no use, so it counts as missing.
fn exists(io: std.Io, arena: std.mem.Allocator, dir: Directory, name: []const u8) !bool {
    std.Io.Dir.cwd().access(io, try std.fs.path.join(arena, &.{ dir.path, name }), .{}) catch return false;
    return true;
}

fn configPath(arena: std.mem.Allocator, environ: *const Environ) !?[]const u8 {
    if (environ.get("XDG_CONFIG_HOME")) |dir| if (dir.len > 0) return try std.fs.path.join(arena, &.{ dir, "nixos-history/config.json" });
    const home = environ.get("HOME") orelse return null;
    return try std.fs.path.join(arena, &.{ home, ".config/nixos-history/config.json" });
}

fn readConfig(io: std.Io, arena: std.mem.Allocator, maybe_path: ?[]const u8) !core.config.Config {
    const path = maybe_path orelse return .{};
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => std.process.fatal("{s}: {t}", .{ path, err }),
    };
    var diagnostics: std.json.Diagnostics = .{};
    return core.config.Config.parse(arena, text, &diagnostics) catch |err|
        std.process.fatal("{s}, line {d}: {t}", .{ path, diagnostics.getLine(), err });
}

fn isInstalled(io: std.Io, arena: std.mem.Allocator, environ: *const Environ, name: []const u8) !bool {
    var dirs = std.mem.tokenizeScalar(u8, environ.get("PATH") orelse "", ':');
    while (dirs.next()) |dir| {
        const path = try std.fs.path.join(arena, &.{ dir, name });
        std.Io.Dir.cwd().access(io, path, .{ .execute = true }) catch continue;
        return true;
    }
    return false;
}

/// Looks where nh looks, and then in the place NixOS itself uses.
fn findRepository(environ: *const Environ) ?Directory {
    if (environ.get("NH_OS_FLAKE")) |flake| return Directory.fromFlake(flake);
    if (environ.get("NH_FILE")) |file| return Directory.parse(std.fs.path.dirname(file) orelse return null) catch null;
    if (environ.get("NH_FLAKE")) |flake| return Directory.fromFlake(flake);
    return .{ .path = "/etc/nixos" };
}

test "finds the repository in the environment" {
    var environ: Environ = .init(std.testing.allocator);
    defer environ.deinit();
    try std.testing.expectEqualStrings("/etc/nixos", findRepository(&environ).?.path);
    try environ.put("NH_FLAKE", "github:me/nixos");
    try std.testing.expectEqual(null, findRepository(&environ));
    try environ.put("NH_FILE", "/home/me/nixos/default.nix");
    try std.testing.expectEqualStrings("/home/me/nixos", findRepository(&environ).?.path);
    try environ.put("NH_OS_FLAKE", "/home/me/flake#pc");
    try std.testing.expectEqualStrings("/home/me/flake", findRepository(&environ).?.path);
}

test "a file says how to build only if it is in the repository" {
    const repository: Directory = .{ .path = "/home/me/nixos" };
    try std.testing.expectEqualStrings("default.nix", within(repository, "/home/me/nixos/default.nix").?);
    try std.testing.expectEqualStrings("hosts/pc.nix", within(repository, "/home/me/nixos/hosts/pc.nix").?);
    try std.testing.expectEqual(null, within(repository, "/home/me/nixos-old/default.nix"));
}
