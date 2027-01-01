//! The history file: one JSON object per line, only ever appended to.
//!
//!     {"v":1,"id":"01KD...","body":{"started":{"action":"switch"}}}

const std = @import("std");
const event = @import("event.zig");
const Event = event.Event;

/// The format of a line.
pub const version = 1;

const Line = struct {
    v: u32,
    id: event.Id,
    body: event.Body,
};

/// Writes one event with its newline. Send it to the file in a single write,
/// so that a crash can only damage the last line.
pub fn encode(writer: *std.Io.Writer, e: Event) std.Io.Writer.Error!void {
    try std.json.Stringify.value(
        Line{ .v = version, .id = e.id, .body = e.body },
        .{ .emit_null_optional_fields = false },
        writer,
    );
    try writer.writeByte('\n');
}

/// A decoded file.
pub const Log = struct {
    events: []const Event,
    /// Bytes up to and including the last complete line. Anything after that
    /// is a write that was cut short: truncate the file to this length
    /// before appending, or the next event ends up on the broken line.
    complete_len: usize,
};

/// `UnsupportedVersion`: a newer nixos-history wrote it. `InvalidLine`: it is
/// damaged.
pub const DecodeError = error{ InvalidLine, UnsupportedVersion, OutOfMemory };

/// Where decoding stopped, for the error message.
pub const Diagnostics = struct { line: usize = 0 };

/// Decodes a whole file. An unfinished last line is expected after a crash
/// and is left out. A bad line anywhere else is an error: skipping it would
/// quietly rewrite history. The events live in `arena`.
pub fn decode(arena: std.mem.Allocator, bytes: []const u8, diagnostics: *Diagnostics) DecodeError!Log {
    const complete_len = if (std.mem.findScalarLast(u8, bytes, '\n')) |i| i + 1 else 0;
    var events: std.ArrayList(Event) = .empty;
    var rest = bytes[0..complete_len];
    var line_number: usize = 0;
    while (std.mem.findScalar(u8, rest, '\n')) |end| {
        line_number += 1;
        diagnostics.line = line_number;
        try events.append(arena, try decodeLine(arena, rest[0..end]));
        rest = rest[end + 1 ..];
    }
    return .{ .events = events.items, .complete_len = complete_len };
}

fn decodeLine(arena: std.mem.Allocator, text: []const u8) DecodeError!Event {
    // The version comes first, so that a newer format is reported as newer
    // and not as damaged.
    const header = std.json.parseFromSliceLeaky(
        struct { v: u32 },
        arena,
        text,
        .{ .ignore_unknown_fields = true },
    ) catch |err| return lineError(err);
    if (header.v != version) return error.UnsupportedVersion;

    const line = std.json.parseFromSliceLeaky(
        Line,
        arena,
        text,
        .{ .allocate = .alloc_always },
    ) catch |err| return lineError(err);
    return .{ .id = line.id, .body = line.body };
}

fn lineError(err: std.json.ParseError(std.json.Scanner)) DecodeError {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidLine;
}

const testing = std.testing;
const StorePath = @import("store_path.zig").StorePath;

fn testId(comptime last: u8) event.Id {
    return event.Id.parse("01KD8Z0000000000000000000" ++ .{last}) catch unreachable;
}

const samples = [_]Event{
    .{ .id = testId('1'), .body = .{ .started = .{ .action = .@"switch", .revision = .{
        .commit = .{ .text = "0123456789abcdef0123456789abcdef01234567" },
        .dirty = true,
    } } } },
    .{ .id = testId('2'), .body = .{ .finished = .{ .attempt = testId('1'), .outcome = .{ .succeeded = .{
        .system = .{ .text = "/nix/store/00000000000000000000000000000001-nixos-system-vm-26.11" },
        .generation = 7,
    } } } } },
    .{ .id = testId('3'), .body = .{ .marked = .{ .attempt = testId('1'), .verdict = .bad, .note = "no \"sound\"\nå" } } },
    .{ .id = testId('4'), .body = .{ .started = .{ .action = .build } } },
    .{ .id = testId('5'), .body = .{ .finished = .{ .attempt = testId('4'), .outcome = .cancelled } } },
};

fn encodeAll(buffer: []u8, events: []const Event) ![]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    for (events) |e| try encode(&writer, e);
    return writer.buffered();
}

test "every event survives a round trip" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buffer: [4096]u8 = undefined;
    const bytes = try encodeAll(&buffer, &samples);

    var diagnostics: Diagnostics = .{};
    const decoded = try decode(arena.allocator(), bytes, &diagnostics);
    try testing.expectEqualDeep(@as([]const Event, &samples), decoded.events);
    try testing.expectEqual(bytes.len, decoded.complete_len);
}

test "a file cut off at any byte keeps every complete event" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buffer: [4096]u8 = undefined;
    const bytes = try encodeAll(&buffer, &samples);

    for (0..bytes.len + 1) |len| {
        var diagnostics: Diagnostics = .{};
        const decoded = try decode(arena.allocator(), bytes[0..len], &diagnostics);
        try testing.expectEqual(std.mem.countScalar(u8, bytes[0..len], '\n'), decoded.events.len);
        try testing.expect(decoded.complete_len <= len);
    }
}

fn expectDecodeError(expected: DecodeError, line: usize, bytes: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diagnostics: Diagnostics = .{};
    try testing.expectError(expected, decode(arena.allocator(), bytes, &diagnostics));
    try testing.expectEqual(line, diagnostics.line);
}

test "reports the line that is wrong" {
    const good = "{\"v\":1,\"id\":\"01KD8Z00000000000000000001\",\"body\":{\"started\":{\"action\":\"boot\"}}}\n";
    try expectDecodeError(error.InvalidLine, 2, good ++ "oops\n" ++ good);
    try expectDecodeError(error.InvalidLine, 1, "\n" ++ good);
    // a valid shape with an invalid value inside
    try expectDecodeError(error.InvalidLine, 1, "{\"v\":1,\"id\":\"nope\",\"body\":{\"started\":{\"action\":\"boot\"}}}\n");
    // from a newer nixos-history, with fields this one does not know
    try expectDecodeError(error.UnsupportedVersion, 2, good ++ "{\"v\":2,\"shiny\":true}\n");
}

test "damage is refused or read the same way twice, never a crash" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buffer: [4096]u8 = undefined;
    const good = try encodeAll(&buffer, &samples);
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();

    var accepted: usize = 0;
    for (0..20_000) |_| {
        defer _ = arena.reset(.retain_capacity);
        const bytes = try a.dupe(u8, good);
        for (0..random.intRangeAtMost(usize, 1, 3)) |_| {
            // Half the time a byte from the file itself, which gets further.
            bytes[random.uintLessThan(usize, bytes.len)] =
                if (random.boolean()) random.int(u8) else good[random.uintLessThan(usize, good.len)];
        }
        var diagnostics: Diagnostics = .{};
        const first = decode(a, bytes, &diagnostics) catch continue;
        accepted += 1;
        var again: std.Io.Writer.Allocating = .init(a);
        for (first.events) |e| try encode(&again.writer, e);
        const second = try decode(a, again.written(), &diagnostics);
        try testing.expectEqualDeep(first.events, second.events);
    }
    try testing.expect(accepted > 100); // or it tested nothing
}
