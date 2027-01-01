//! Compares the packages of two systems.

const std = @import("std");
const package = @import("package.zig");
const Package = package.Package;
const PackageSet = package.PackageSet;

/// What happened to one package name. A system can hold several versions of a
/// package at once, so each side is a list. An empty `before` means it was
/// added, an empty `after` that it was removed.
pub const Change = struct {
    name: []const u8,
    before: []const Package,
    after: []const Package,

    /// The three kinds of change.
    pub const Kind = enum { added, removed, changed };

    /// Which kind this is.
    pub fn kind(self: Change) Kind {
        if (self.before.len == 0) return .added;
        if (self.after.len == 0) return .removed;
        return .changed;
    }
};

/// Changes sorted by name. A package that was rebuilt with the same version
/// is not listed. The result borrows from both sets.
pub fn diff(arena: std.mem.Allocator, before: PackageSet, after: PackageSet) error{OutOfMemory}![]const Change {
    if (std.debug.runtime_safety) {
        for ([_]PackageSet{ before, after }) |set| std.debug.assert(std.sort.isSorted(Package, set.sorted, {}, Package.lessThan));
    }
    var changes: std.ArrayList(Change) = .empty;
    var a = before.sorted;
    var b = after.sorted;
    while (a.len > 0 or b.len > 0) {
        const name = if (a.len == 0)
            b[0].name
        else if (b.len == 0 or std.mem.lessThan(u8, a[0].name, b[0].name))
            a[0].name
        else
            b[0].name;
        const old = takeName(&a, name);
        const new = takeName(&b, name);
        if (!sameVersions(old, new)) try changes.append(arena, .{ .name = name, .before = old, .after = new });
    }
    return changes.items;
}

/// Splits the leading packages called `name` off a sorted slice.
fn takeName(rest: *[]const Package, name: []const u8) []const Package {
    var len: usize = 0;
    while (len < rest.len and std.mem.eql(u8, rest.*[len].name, name)) len += 1;
    defer rest.* = rest.*[len..];
    return rest.*[0..len];
}

fn sameVersions(a: []const Package, b: []const Package) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!x.eql(y)) return false;
    return true;
}

const testing = std.testing;

fn closure(comptime names: []const []const u8) []const u8 {
    const text = comptime blk: {
        var text: []const u8 = "";
        for (names) |name| text = text ++ "/nix/store/00000000000000000000000000000001-" ++ name ++ "\n";
        break :blk text;
    };
    return text;
}

test "lists what was added, removed and changed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const before = try PackageSet.parse(arena.allocator(), closure(&.{ "bash-5.3", "llvm-20", "mesa-26.2", "vlc-3.0" }));
    const after = try PackageSet.parse(arena.allocator(), closure(&.{ "bash-5.3", "llvm-20", "llvm-21", "mesa-26.3", "zig-0.17.1" }));
    const changes = try diff(arena.allocator(), before, after);

    const expected = [_]struct { []const u8, Change.Kind }{
        .{ "llvm", .changed }, .{ "mesa", .changed }, .{ "vlc", .removed }, .{ "zig", .added },
    };
    try testing.expectEqual(expected.len, changes.len);
    for (expected, changes) |want, got| {
        try testing.expectEqualStrings(want[0], got.name);
        try testing.expectEqual(want[1], got.kind());
    }
}

test "a set does not differ from itself" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const set = try PackageSet.parse(arena.allocator(), closure(&.{ "bash-5.3", "zig-0.17.1" }));
    try testing.expectEqual(0, (try diff(arena.allocator(), set, set)).len);
}

fn holds(set: []const Package, wanted: Package) bool {
    for (set) |item| if (item.eql(wanted)) return true;
    return false;
}

test "says of every package in random systems what is true" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    // Names that start alike, and few of them, so that they often meet.
    const names = [_][]const u8{ "a", "a-b", "ab", "a+", "llvm", "llvm-tools", "z" };

    for (0..5_000) |_| {
        defer _ = arena.reset(.retain_capacity);
        var sets: [2]PackageSet = undefined;
        for (&sets) |*set| {
            var text: std.Io.Writer.Allocating = .init(a);
            for (0..random.uintLessThan(usize, 12)) |_|
                try text.writer.print("/nix/store/00000000000000000000000000000001-{s}-{d}\n", .{ names[random.uintLessThan(usize, names.len)], random.uintLessThan(u8, 4) });
            set.* = try PackageSet.parse(a, text.written());
        }
        const before, const after = sets;
        const changes = try diff(a, before, after);

        for (changes, 0..) |change, i| {
            try testing.expect(!sameVersions(change.before, change.after));
            if (i > 0) try testing.expect(std.mem.lessThan(u8, changes[i - 1].name, change.name));
        }
        // Nothing is made up, left out or put under the wrong name.
        for (names) |name| {
            const change = for (changes) |c| {
                if (std.mem.eql(u8, c.name, name)) break c;
            } else null;
            var differs = false;
            for (0..4) |v| {
                const item: Package = .{ .name = name, .version = &.{'0' + @as(u8, @intCast(v))} };
                const was = holds(before.sorted, item);
                const is = holds(after.sorted, item);
                if (was != is) differs = true;
                if (change) |c| {
                    try testing.expectEqual(was, holds(c.before, item));
                    try testing.expectEqual(is, holds(c.after, item));
                }
            }
            try testing.expectEqual(differs, change != null);
        }
    }
}
