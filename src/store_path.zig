const std = @import("std");
const json = @import("json.zig");

/// A checked path directly below /nix/store. Borrows the text it came from.
pub const StorePath = struct {
    text: []const u8,

    pub const prefix = "/nix/store/";
    pub const hash_len = 32;
    const max_name_len = 211;

    pub const ParseError = error{InvalidStorePath};

    pub fn parse(text: []const u8) ParseError!StorePath {
        if (!std.mem.startsWith(u8, text, prefix)) return error.InvalidStorePath;
        const base = text[prefix.len..];
        if (base.len < hash_len + 2 or base[hash_len] != '-') return error.InvalidStorePath;
        for (base[0..hash_len]) |c| if (!isHashChar(c)) return error.InvalidStorePath;
        const path_name = base[hash_len + 1 ..];
        if (path_name.len > max_name_len) return error.InvalidStorePath;
        for (path_name) |c| if (!isNameChar(c)) return error.InvalidStorePath;
        return .{ .text = text };
    }

    /// Accepts a path inside a store path too, and drops the rest:
    /// `/nix/store/<hash>-system/init` gives `/nix/store/<hash>-system`.
    pub fn parseContaining(text: []const u8) ParseError!StorePath {
        if (!std.mem.startsWith(u8, text, prefix)) return error.InvalidStorePath;
        const end = std.mem.findScalarPos(u8, text, prefix.len, '/') orelse text.len;
        return parse(text[0..end]);
    }

    /// Kept as text: Nix's own base32 packs the bits in reverse order, and
    /// people search for hashes exactly as Nix prints them.
    pub fn hash(self: StorePath) []const u8 {
        return self.text[prefix.len..][0..hash_len];
    }

    pub fn name(self: StorePath) []const u8 {
        return self.text[prefix.len + hash_len + 1 ..];
    }

    pub fn eql(self: StorePath, other: StorePath) bool {
        return std.mem.eql(u8, self.text, other.text);
    }

    pub fn format(self: StorePath, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll(self.text);
    }

    pub fn jsonStringify(self: StorePath, writer: anytype) !void {
        try writer.write(self.text);
    }

    pub fn jsonParse(arena: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !StorePath {
        return json.parseString(StorePath, arena, source, options);
    }

    fn isHashChar(c: u8) bool {
        return switch (c) {
            '0'...'9' => true,
            'e', 'o', 't', 'u' => false, // not in Nix's alphabet
            'a'...'d', 'f'...'n', 'p'...'s', 'v'...'z' => true,
            else => false,
        };
    }

    fn isNameChar(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or switch (c) {
            '+', '-', '.', '_', '?', '=' => true,
            else => false,
        };
    }
};

const testing = std.testing;
const example = "/nix/store/00000000000000000000000000000001-firefox-146.0";

test "splits a store path into hash and name" {
    const path = try StorePath.parse(example);
    try testing.expectEqualStrings("00000000000000000000000000000001", path.hash());
    try testing.expectEqualStrings("firefox-146.0", path.name());
}

test "rejects what is not a store path" {
    const bad = [_][]const u8{
        "",
        "/nix/store/",
        "/etc/passwd",
        "/nix/store/00000000000000000000000000000001-", // no name
        "/nix/store/0000000000000000000000000000001-short", // 31 characters
        "/nix/store/e0000000000000000000000000000001-x", // e is not in the alphabet
        example ++ "/bin/firefox",
        example ++ " ",
    };
    for (bad) |text| try testing.expectError(error.InvalidStorePath, StorePath.parse(text));
}

test "finds the store path a file belongs to" {
    const path = try StorePath.parseContaining(example ++ "/bin/firefox");
    try testing.expectEqualStrings(example, path.text);
}
