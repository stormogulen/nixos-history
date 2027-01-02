//! What the last check for updates found. Only the latest result is kept: it
//! is news, not history.

const std = @import("std");
const diff = @import("diff.zig");
const event = @import("event.zig");
const history = @import("history.zig");
const StorePath = @import("store_path.zig").StorePath;

/// The format of the saved result.
pub const version = 1;

/// The result of one check, as it is saved.
pub const Available = struct {
    v: u32 = version,
    /// Says when the check began.
    id: event.Id,
    /// The running system it was compared with.
    base: StorePath,
    result: Result,

    /// Writes it as one line of JSON.
    pub fn encode(self: Available, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try std.json.Stringify.value(self, .{}, writer);
        try writer.writeByte('\n');
    }

    /// Null if another version wrote it. The next check replaces it anyway.
    pub fn decode(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?Available {
        const value = std.json.parseFromSliceLeaky(Available, arena, text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        return if (value.v == version) value else null;
    }

    /// False once the comparison is about a system that is no longer in use.
    /// The running system shows that, also after a switch that failed halfway.
    /// Pass null if it is not known. The history adds what only starts with the
    /// next boot. What ended before the check began says nothing: the running
    /// system may have come from a tool that records no history.
    pub fn isCurrent(self: Available, running: ?StorePath, attempts: []const history.Attempt) bool {
        if (running) |system| if (!system.eql(self.base)) return false;
        const latest = history.previousInUse(attempts, attempts.len) orelse return true;
        const ended = latest.finished orelse latest.id;
        if (ended.unixMillis() < self.id.unixMillis()) return true;
        return history.system(latest).?.eql(self.base);
    }
};

/// What the check found.
pub const Result = union(enum) {
    up_to_date,
    update: struct { system: StorePath, changes: usize },
    failed: struct { step: Step, status: u8 },
};

/// The two steps of a check. Either can fail.
pub const Step = enum { update, build };

/// Whether to tell the user. Saying the same thing every week teaches people
/// to ignore it.
pub fn isNews(previous: ?Available, now: Available) bool {
    const old = (previous orelse return now.result != .up_to_date).result;
    return switch (now.result) {
        .up_to_date => false,
        .update => |update| old != .update or !old.update.system.eql(update.system),
        .failed => |failed| old != .failed or old.failed.step != failed.step,
    };
}

/// What to tell the user.
pub const Message = struct { title: []const u8, body: []const u8 };

/// Puts the result in words. `highlight` lists the packages to name. The text
/// lives in `arena`.
pub fn message(arena: std.mem.Allocator, result: Result, changes: []const diff.Change, highlight: []const []const u8) error{OutOfMemory}!Message {
    return switch (result) {
        .up_to_date => .{ .title = "Everything is up to date", .body = "" },
        .update => |update| .{
            .title = if (update.changes == 0)
                "Update ready: only rebuilds, no new versions"
            else
                try std.fmt.allocPrint(arena, "Update ready: {d} package{s} would change", .{ update.changes, if (update.changes == 1) "" else "s" }),
            .body = try highlights(arena, changes, highlight),
        },
        .failed => |failed| switch (failed.step) {
            .update => .{ .title = "The check for updates failed", .body = "The newest versions could not be looked up. Is the network up?" },
            .build => .{ .title = "The newest versions do not build", .body = "Your system is unchanged. Wait a few days before you update." },
        },
    };
}

/// `firefox 146.0 → 147.0, mesa 26.2 → 26.3`, in the order of `names`.
fn highlights(arena: std.mem.Allocator, changes: []const diff.Change, names: []const []const u8) error{OutOfMemory}![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    const out = &text.writer;
    for (names) |name| for (changes) |change| {
        if (change.kind() != .changed or !std.mem.eql(u8, change.name, name)) continue;
        if (text.written().len > 0) out.writeAll(", ") catch return error.OutOfMemory;
        // With several versions side by side, the last is the newest.
        out.print("{s} {s} → {s}", .{
            name,
            change.before[change.before.len - 1].version,
            change.after[change.after.len - 1].version,
        }) catch return error.OutOfMemory;
    };
    return text.written();
}

const testing = std.testing;
const Package = @import("package.zig").Package;
const a_system: StorePath = .{ .text = "/nix/store/00000000000000000000000000000001-nixos-system-vm-26.11" };
const b_system: StorePath = .{ .text = "/nix/store/00000000000000000000000000000002-nixos-system-vm-26.11" };

fn testValue(result: Result) Available {
    return .{ .id = event.Id.parse("01KD8Z00000000000000000001") catch unreachable, .base = a_system, .result = result };
}

test "survives a round trip, and ignores other versions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Result{
        .up_to_date,
        .{ .update = .{ .system = b_system, .changes = 3 } },
        .{ .failed = .{ .step = .build, .status = 1 } },
    }) |result| {
        var text: std.Io.Writer.Allocating = .init(a);
        try testValue(result).encode(&text.writer);
        try testing.expectEqualDeep(testValue(result), (try Available.decode(a, text.written())).?);
    }
    try testing.expectEqual(null, try Available.decode(a, "{\"v\":2}"));
    try testing.expectEqual(null, try Available.decode(a, ""));
}

test "says each thing once" {
    const update = testValue(.{ .update = .{ .system = b_system, .changes = 3 } });
    const newer = testValue(.{ .update = .{ .system = a_system, .changes = 4 } });
    const failed = testValue(.{ .failed = .{ .step = .build, .status = 1 } });
    const none = testValue(.up_to_date);
    try testing.expect(isNews(null, update));
    try testing.expect(!isNews(update, update));
    try testing.expect(isNews(update, newer));
    try testing.expect(isNews(update, failed));
    try testing.expect(!isNews(failed, failed));
    try testing.expect(isNews(failed, update));
    try testing.expect(!isNews(update, none));
    try testing.expect(!isNews(null, none));
}

test "names the highlights in the order asked for" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const changes = [_]diff.Change{
        .{ .name = "acl", .before = &.{.{ .name = "acl", .version = "1" }}, .after = &.{.{ .name = "acl", .version = "2" }} },
        .{ .name = "linux", .before = &.{ .{ .name = "linux", .version = "6.18" }, .{ .name = "linux", .version = "7.0.1" } }, .after = &.{.{ .name = "linux", .version = "7.0.3" }} },
        .{ .name = "mesa", .before = &.{.{ .name = "mesa", .version = "26.2" }}, .after = &.{.{ .name = "mesa", .version = "26.3" }} },
        .{ .name = "nix", .before = &.{}, .after = &.{.{ .name = "nix", .version = "2.35" }} },
    };
    const text = try message(arena.allocator(), .{ .update = .{ .system = b_system, .changes = 4 } }, &changes, &.{ "mesa", "nix", "linux" });
    try testing.expectEqualStrings("Update ready: 4 packages would change", text.title);
    try testing.expectEqualStrings("mesa 26.2 → 26.3, linux 7.0.1 → 7.0.3", text.body);
}

test "is out of date once another system is in use" {
    const early = event.Id.parse("01KD8Z0000000000000000000A") catch unreachable;
    const late = event.Id.parse("01KD900000000000000000000A") catch unreachable;
    const middle = event.Id.parse("01KD8ZZ000000000000000000A") catch unreachable;
    var update = testValue(.{ .update = .{ .system = b_system, .changes = 3 } });
    update.id = middle;
    const base = update.base;
    const ok: event.Outcome = .{ .succeeded = .{ .system = b_system } };
    const failed: event.Outcome = .{ .activation_failed = .{ .system = b_system, .status = 4 } };
    const cases = [_]struct { current: bool, running: ?StorePath, began: event.Id, ended: event.Id, action: event.Action, outcome: event.Outcome }{
        // Before the check. The running system came from another tool.
        .{ .current = true, .running = base, .began = early, .ended = early, .action = .@"switch", .outcome = ok },
        // After it. `boot` leaves the running system as it is.
        .{ .current = false, .running = b_system, .began = late, .ended = late, .action = .@"switch", .outcome = ok },
        .{ .current = false, .running = base, .began = late, .ended = late, .action = .boot, .outcome = ok },
        .{ .current = false, .running = null, .began = late, .ended = late, .action = .@"switch", .outcome = ok },
        // It began before the check and ended after that began.
        .{ .current = false, .running = base, .began = early, .ended = late, .action = .boot, .outcome = ok },
        // A failed switch may have changed the system, or not.
        .{ .current = false, .running = b_system, .began = late, .ended = late, .action = .@"switch", .outcome = failed },
        .{ .current = true, .running = base, .began = late, .ended = late, .action = .@"switch", .outcome = failed },
    };
    for (cases) |case| {
        const attempts = [_]history.Attempt{.{ .id = case.began, .action = case.action, .revision = null, .outcome = case.outcome, .finished = case.ended }};
        try testing.expectEqual(case.current, update.isCurrent(case.running, &attempts));
    }
    try testing.expect(update.isCurrent(base, &.{}));
    try testing.expect(!update.isCurrent(b_system, &.{}));
}
