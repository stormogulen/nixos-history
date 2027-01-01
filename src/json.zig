//! JSON hooks for types that are written as one string.

const std = @import("std");

/// Reads a JSON string and hands it to `T.parse`, so a decoded value has
/// passed the same checks as any other.
pub fn parseString(
    comptime T: type,
    arena: std.mem.Allocator,
    source: anytype,
    options: std.json.ParseOptions,
) std.json.ParseError(@TypeOf(source.*))!T {
    const text = try std.json.innerParse([]const u8, arena, source, options);
    return T.parse(text) catch error.UnexpectedToken;
}
