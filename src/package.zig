//! Takes package names and versions out of store paths.

const std = @import("std");
const StorePath = @import("store_path.zig").StorePath;

/// A package and its version. Borrows the text it came from.
pub const Package = struct {
    name: []const u8,
    version: []const u8,

    /// Splits a store path name the way Nix does: the version starts after
    /// the first dash that is not followed by a letter. Null when there is no
    /// version, as for the many small config files in a system.
    pub fn fromName(full: []const u8) ?Package {
        const text = withoutOutput(full);
        for (text, 0..) |c, i| {
            if (c != '-' or i == 0 or i + 1 == text.len) continue;
            if (std.ascii.isAlphabetic(text[i + 1])) continue;
            return .{ .name = text[0..i], .version = text[i + 1 ..] };
        }
        return null;
    }

    /// One package can be split over several paths, such as `glibc-2.42` and
    /// `glibc-2.42-bin`. To a reader they are the same thing.
    fn withoutOutput(text: []const u8) []const u8 {
        const outputs = [_][]const u8{ "-bin", "-dev", "-lib", "-libgcc", "-man", "-doc", "-info", "-data", "-debug", "-static", "-terminfo" };
        for (outputs) |output| if (std.mem.cutSuffix(u8, text, output)) |rest| return rest;
        return text;
    }

    /// Sorts by name and then by version.
    pub fn lessThan(_: void, a: Package, b: Package) bool {
        return switch (std.mem.order(u8, a.name, b.name)) {
            .lt => true,
            .gt => false,
            .eq => std.mem.lessThan(u8, a.version, b.version),
        };
    }

    /// The same name and the same version.
    pub fn eql(a: Package, b: Package) bool {
        return std.mem.eql(u8, a.name, b.name) and std.mem.eql(u8, a.version, b.version);
    }
};

/// Packages sorted by name and version, without duplicates. Only `parse`
/// makes one, so `diff` can rely on the order.
pub const PackageSet = struct {
    sorted: []const Package,

    /// Reads the output of `nix-store --query --requisites`: one store path
    /// per line. The names borrow from `text`.
    pub fn parse(arena: std.mem.Allocator, text: []const u8) (StorePath.ParseError || error{OutOfMemory})!PackageSet {
        var list: std.ArrayList(Package) = .empty;
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const path = try StorePath.parse(line);
            if (Package.fromName(path.name())) |package| try list.append(arena, package);
        }
        std.mem.sort(Package, list.items, {}, Package.lessThan);

        var len: usize = 0;
        for (list.items) |package| {
            if (len > 0 and list.items[len - 1].eql(package)) continue;
            list.items[len] = package;
            len += 1;
        }
        return .{ .sorted = list.items[0..len] };
    }
};

const testing = std.testing;

test "splits names like Nix does" {
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "firefox-146.0", "firefox", "146.0" },
        .{ "hicolor-icon-theme-0.18", "hicolor-icon-theme", "0.18" },
        .{ "glibc-2.42-51-bin", "glibc", "2.42-51" },
        .{ "perl5.42.0-URI-5.21", "perl5.42.0-URI", "5.21" },
        .{ "nixos-system-vm-26.11.20261224.cdaea04", "nixos-system-vm", "26.11.20261224.cdaea04" },
    };
    for (cases) |case| {
        const package = Package.fromName(case[0]).?;
        try testing.expectEqualStrings(case[1], package.name);
        try testing.expectEqualStrings(case[2], package.version);
    }
    for ([_][]const u8{ "etc", "unit-sshd.service", "trailing-", "-1.0" }) |name|
        try testing.expectEqual(null, Package.fromName(name));
}

test "a set is sorted and has no duplicates" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const set = try PackageSet.parse(arena.allocator(),
        \\/nix/store/00000000000000000000000000000001-zlib-1.3
        \\/nix/store/00000000000000000000000000000002-glibc-2.42-bin
        \\/nix/store/00000000000000000000000000000003-glibc-2.42
        \\/nix/store/00000000000000000000000000000004-etc
        \\
    );
    try testing.expectEqual(2, set.sorted.len);
    try testing.expectEqualStrings("glibc", set.sorted[0].name);
    try testing.expectEqualStrings("zlib", set.sorted[1].name);
    try testing.expectError(error.InvalidStorePath, PackageSet.parse(arena.allocator(), "warning: hello\n"));
}
