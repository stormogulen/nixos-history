//! Commands with placeholders such as `{link}`.

const std = @import("std");

pub const Placeholder = struct {
    name: []const u8,
    required: bool,
};

/// Checks a command from a config file. A misspelled placeholder is an error,
/// as it would otherwise reach the program as it stands.
pub fn check(words: []const []const u8, allowed: []const Placeholder) error{InvalidCommand}!void {
    if (words.len == 0) return error.InvalidCommand;
    for (words) |word| {
        var rest = word;
        while (std.mem.findScalar(u8, rest, '{')) |start| {
            rest = rest[start..];
            for (allowed) |placeholder| {
                if (std.mem.startsWith(u8, rest, placeholder.name)) break;
            } else return error.InvalidCommand;
            rest = rest[1..];
        }
    }
    for (allowed) |placeholder|
        if (placeholder.required and !uses(words, placeholder.name)) return error.InvalidCommand;
}

pub fn uses(words: []const []const u8, name: []const u8) bool {
    for (words) |word| if (std.mem.find(u8, word, name) != null) return true;
    return false;
}

pub const Value = struct { name: []const u8, text: []const u8 };

pub fn render(arena: std.mem.Allocator, words: []const []const u8, values: []const Value) error{OutOfMemory}![]const []const u8 {
    const result = try arena.dupe([]const u8, words);
    for (result) |*word| {
        for (values) |value| word.* = try std.mem.replaceOwned(u8, arena, word.*, value.name, value.text);
    }
    return result;
}
