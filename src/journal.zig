//! Reads the two lines NixOS itself leaves in the journal, for history from
//! before nixos-history was installed and for finding out what was booted.

const std = @import("std");
const StorePath = @import("store_path.zig").StorePath;

pub const Switch = union(enum) {
    started: StorePath,
    finished: StorePath,
    failed: struct { system: StorePath, status: u8 },
};

/// Parses a message from switch-to-configuration (journal identifier
/// `nixos`). Null for any other message.
pub fn parseSwitch(message: []const u8) ?Switch {
    const starting = "switching to system configuration ";
    const finished = "finished " ++ starting;
    if (std.mem.cutPrefix(u8, message, finished)) |path|
        return .{ .finished = StorePath.parse(path) catch return null };
    const rest = std.mem.cutPrefix(u8, message, starting) orelse return null;
    const path, const failure = std.mem.cutScalar(u8, rest, ' ') orelse
        return .{ .started = StorePath.parse(rest) catch return null };
    const tail = std.mem.cutPrefix(u8, failure, "failed (status ") orelse return null;
    const status = std.mem.cutSuffix(u8, tail, ")") orelse return null;
    return .{ .failed = .{
        .system = StorePath.parse(path) catch return null,
        .status = std.fmt.parseInt(u8, status, 10) catch return null,
    } };
}

/// Finds the system in the kernel command line, which NixOS boots with
/// `init=/nix/store/<system>/init`. The journal keeps this line per boot.
pub fn parseBooted(command_line: []const u8) ?StorePath {
    var words = std.mem.tokenizeAny(u8, command_line, " \n");
    while (words.next()) |word| {
        const init = std.mem.cutPrefix(u8, word, "init=") orelse continue;
        return StorePath.parseContaining(init) catch null;
    }
    return null;
}

const testing = std.testing;
const system = "/nix/store/00000000000000000000000000000001-nixos-system-vm-26.11";

test "reads the three switch messages" {
    try testing.expectEqualStrings(system, parseSwitch("switching to system configuration " ++ system).?.started.text);
    try testing.expectEqualStrings(system, parseSwitch("finished switching to system configuration " ++ system).?.finished.text);
    const failed = parseSwitch("switching to system configuration " ++ system ++ " failed (status 4)").?.failed;
    try testing.expectEqualStrings(system, failed.system.text);
    try testing.expectEqual(4, failed.status);
}

test "ignores other messages" {
    try testing.expectEqual(null, parseSwitch("Started Firefox."));
    try testing.expectEqual(null, parseSwitch("switching to system configuration /tmp/result"));
    try testing.expectEqual(null, parseSwitch("switching to system configuration " ++ system ++ " failed (status x)"));
}

test "finds the booted system" {
    const line = "Command line: initrd=\\EFI\\nixos\\x.efi init=" ++ system ++ "/init loglevel=4";
    try testing.expectEqualStrings(system, parseBooted(line).?.text);
    try testing.expectEqual(null, parseBooted("BOOT_IMAGE=/vmlinuz quiet"));
}
