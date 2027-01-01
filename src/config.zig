//! How to rebuild on this machine. Everything has a default, so most setups
//! need no config file.
//!
//!     {
//!       "commands": {
//!         "rebuild": ["just", "{action}"],
//!         "rollback": ["nh", "os", "rollback"]
//!       },
//!       "repository": "/home/me/nixos",
//!       "check": {
//!         "update": ["nix", "flake", "update"],
//!         "build": ["nix", "build", "{dir}#pc", "--out-link", "{link}"]
//!       },
//!       "highlight": ["firefox", "linux", "mesa"]
//!     }

const std = @import("std");
const event = @import("event.zig");
const json = @import("json.zig");
const template = @import("template.zig");

/// The config file.
pub const Config = struct {
    commands: ?Commands = null,
    /// The Git repository of the NixOS config, for noting the commit.
    repository: ?Directory = null,
    check: ?Check = null,
    /// The packages worth naming in a message, if they change. These are only a
    /// default with common ones: those that are not installed never change, so
    /// they are never named.
    highlight: []const []const u8 = &.{
        "linux", "mesa",        "systemd",          "firefox", "chromium", "hyprland",
        "niri",  "gnome-shell", "plasma-workspace", "ghostty", "neovim",   "emacs",
        "steam", "pipewire",    "networkmanager",   "nix",
    },

    /// Unknown keys are errors, so that a typo does not pass in silence.
    pub fn parse(arena: std.mem.Allocator, text: []const u8, diagnostics: *std.json.Diagnostics) !Config {
        var scanner: std.json.Scanner = .initCompleteInput(arena, text);
        scanner.enableDiagnostics(diagnostics);
        return std.json.parseFromTokenSourceLeaky(Config, arena, &scanner, .{ .allocate = .alloc_always });
    }
};

/// Both or neither: half of one tool and half of another is rarely meant.
pub const Commands = struct {
    /// For build, test, switch and boot.
    rebuild: Rebuild,
    rollback: Rollback,

    /// For nh, the default if it is installed.
    pub const nh: Commands = .{
        .rebuild = .{ .words = &.{ "nh", "os", "{action}", "--out-link", "{link}" } },
        .rollback = .{ .words = &.{ "nh", "os", "rollback" } },
    };

    /// For the tool that comes with NixOS.
    pub const nixos_rebuild: Commands = .{
        .rebuild = .{ .words = &.{ "nixos-rebuild", "{action}", "--sudo" } },
        .rollback = .{ .words = &.{ "nixos-rebuild", "switch", "--rollback", "--sudo" } },
    };

    /// The command for an action, before the arguments of the user.
    pub fn render(self: Commands, arena: std.mem.Allocator, action: event.Action, link: []const u8) error{OutOfMemory}![]const []const u8 {
        const words = switch (action) {
            .rollback => return self.rollback.words,
            .build, .@"test", .@"switch", .boot => self.rebuild.words,
        };
        return template.render(arena, words, &.{
            .{ .name = "{action}", .text = @tagName(action) },
            .{ .name = "{link}", .text = link },
        });
    }
};

/// A command with `{action}` in it, and `{link}` if the tool can be told
/// where to put a link to the finished build.
pub const Rebuild = struct {
    words: []const []const u8,

    /// `InvalidCommand` if `{action}` is missing or a placeholder is unknown.
    /// Borrows the words.
    pub fn parse(words: []const []const u8) error{InvalidCommand}!Rebuild {
        // Without the action, `nixos-history boot` would quietly do something
        // else.
        try template.check(words, &.{
            .{ .name = "{action}", .required = true },
            .{ .name = "{link}", .required = false },
        });
        return .{ .words = words };
    }

    /// Whether the link will show if a build got as far as a finished system.
    pub fn hasLink(self: Rebuild) bool {
        return template.uses(self.words, "{link}");
    }

    /// Lets `std.json` read it, and checks it.
    pub fn jsonParse(arena: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Rebuild {
        const words = try std.json.innerParse([]const []const u8, arena, source, options);
        return parse(words) catch error.UnexpectedToken;
    }
};

/// A command without placeholders.
pub const Rollback = struct {
    words: []const []const u8,

    /// Lets `std.json` read it, and checks it.
    pub fn jsonParse(arena: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Rollback {
        const words = try std.json.innerParse([]const []const u8, arena, source, options);
        if (words.len == 0) return error.UnexpectedToken;
        return .{ .words = words };
    }
};

/// How to find out what an update would bring. Both commands run in a copy of
/// the repository, `{dir}`.
pub const Check = struct {
    /// Moves the pins to the newest versions.
    update: []const []const u8,
    /// Builds the system and leaves a link to it at `{link}`.
    build: []const []const u8,

    /// What is known about the repository and this machine.
    pub const Found = struct {
        tack: bool,
        flake: bool,
        /// What nh is told to build: a file in the repository, and the
        /// attribute in it.
        file: ?[]const u8,
        attribute: ?[]const u8,
        host: []const u8,
    };

    /// Works out the commands from what is in the repository. Null if that
    /// does not say enough, as with channels, which only root can update.
    pub fn detect(arena: std.mem.Allocator, found: Found) error{OutOfMemory}!?Check {
        const update: []const []const u8 = if (found.tack)
            &.{ "tack", "update" }
        else if (found.flake)
            &.{ "nix", "flake", "update" }
        else
            return null;
        const system = "config.system.build.toplevel";
        const build: []const []const u8 = if (found.file != null and found.attribute != null) &.{
            "nix-build",
            try std.fmt.allocPrint(arena, "{{dir}}/{s}", .{found.file.?}),
            "--attr",
            try std.fmt.allocPrint(arena, "{s}." ++ system, .{found.attribute.?}),
            "--out-link",
            "{link}",
        } else if (found.flake) &.{
            "nix",
            "build",
            try std.fmt.allocPrint(arena, "{{dir}}#nixosConfigurations.\"{s}\"." ++ system, .{found.host}),
            "--out-link",
            "{link}",
        } else return null;
        return .{ .update = update, .build = try arena.dupe([]const u8, build) };
    }

    /// Lets `std.json` read it, and checks it.
    pub fn jsonParse(arena: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Check {
        const raw = try std.json.innerParse(struct {
            update: []const []const u8,
            build: []const []const u8,
        }, arena, source, options);
        template.check(raw.update, &.{.{ .name = "{dir}", .required = false }}) catch return error.UnexpectedToken;
        template.check(raw.build, &.{
            // Building anything but the copy would miss the update.
            .{ .name = "{dir}", .required = true },
            .{ .name = "{link}", .required = true },
        }) catch return error.UnexpectedToken;
        return .{ .update = raw.update, .build = raw.build };
    }
};

/// The absolute path of a directory.
pub const Directory = struct {
    path: []const u8,

    /// Borrows the path, without the slashes at its end.
    pub fn parse(path: []const u8) error{NotAbsolute}!Directory {
        if (!std.fs.path.isAbsolute(path)) return error.NotAbsolute;
        const trimmed = std.mem.trimEnd(u8, path, "/");
        return .{ .path = if (trimmed.len > 0) trimmed else "/" };
    }

    /// The directory in a flake reference such as `/etc/nixos#laptop`. Null if
    /// it is not on this machine.
    pub fn fromFlake(reference: []const u8) ?Directory {
        const end = std.mem.findAny(u8, reference, "?#") orelse reference.len;
        var path = reference[0..end];
        for ([_][]const u8{ "path:", "git+file://" }) |scheme| {
            if (std.mem.cutPrefix(u8, path, scheme)) |rest| path = rest;
        }
        return parse(path) catch null;
    }

    /// Lets `std.json` read it, with the same checks as `parse`.
    pub fn jsonParse(arena: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Directory {
        return json.parseString(Directory, arena, source, options);
    }
};

const testing = std.testing;

fn parseTest(arena: std.mem.Allocator, text: []const u8) !Config {
    var diagnostics: std.json.Diagnostics = .{};
    return Config.parse(arena, text, &diagnostics);
}

test "the built-in commands follow the rules for custom ones" {
    for ([_]Commands{ .nh, .nixos_rebuild }) |commands| _ = try Rebuild.parse(commands.rebuild.words);
    try testing.expect(Commands.nh.rebuild.hasLink());
    try testing.expect(!Commands.nixos_rebuild.rebuild.hasLink());
}

test "fills in a custom command" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = try parseTest(a,
        \\{ "commands": { "rebuild": ["just", "{action}", "--link={link}"], "rollback": ["undo"] } }
    );
    const boot = try config.commands.?.render(a, .boot, "/tmp/x");
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "just", "boot", "--link=/tmp/x" }), boot);
    const rollback = try config.commands.?.render(a, .rollback, "/tmp/x");
    try testing.expectEqualDeep(@as([]const []const u8, &.{"undo"}), rollback);
}

test "rejects a config that cannot be meant" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const bad = [_][]const u8{
        \\{ "commands": { "rebuild": ["just", "switch"], "rollback": ["undo"] } }
        ,
        \\{ "commands": { "rebuild": ["just", "{acton}", "{action}"], "rollback": ["undo"] } }
        ,
        \\{ "commands": { "rebuild": ["just", "{action}"] } }
        ,
        \\{ "commands": { "rebuild": ["just", "{action}"], "rollback": [] } }
        ,
        \\{ "repository": "nixos" }
        ,
        \\{ "repo": "/etc/nixos" }
        ,
        \\{ "check": { "update": ["true"], "build": ["nix", "build", "--out-link", "{link}"] } }
    };
    for (bad) |text| try testing.expect(std.meta.isError(parseTest(arena.allocator(), text)));
    try testing.expectEqual(null, (try parseTest(arena.allocator(), "{}")).commands);
}

test "finds the directory in a flake reference" {
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "/etc/nixos", "/etc/nixos" },
        .{ "/etc/nixos/", "/etc/nixos" },
        .{ "/", "/" },
        .{ "/home/me/nixos#laptop", "/home/me/nixos" },
        .{ "path:/home/me/nixos", "/home/me/nixos" },
        .{ "git+file:///home/me/nixos?ref=main#laptop", "/home/me/nixos" },
        .{ "github:me/nixos", null },
        .{ ".", null },
    };
    for (cases) |case| {
        const found = Directory.fromFlake(case[0]);
        if (case[1]) |want| try testing.expectEqualStrings(want, found.?.path) else try testing.expectEqual(null, found);
    }
}

test "works out how to check for updates" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const tack = (try Check.detect(a, .{ .tack = true, .flake = false, .file = "default.nix", .attribute = "nixosConfigurations.pc", .host = "pc" })).?;
    try testing.expectEqualStrings("tack", tack.update[0]);
    try testing.expectEqualStrings("{dir}/default.nix", tack.build[1]);
    try testing.expectEqualStrings("nixosConfigurations.pc.config.system.build.toplevel", tack.build[3]);

    const flake = (try Check.detect(a, .{ .tack = false, .flake = true, .file = null, .attribute = null, .host = "pc" })).?;
    try testing.expectEqualStrings("{dir}#nixosConfigurations.\"pc\".config.system.build.toplevel", flake.build[2]);

    try testing.expectEqual(null, try Check.detect(a, .{ .tack = false, .flake = false, .file = null, .attribute = null, .host = "pc" }));
    try testing.expectEqual(null, try Check.detect(a, .{ .tack = true, .flake = false, .file = null, .attribute = null, .host = "pc" }));
}
