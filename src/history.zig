//! Folds the events into one record per attempt.

const std = @import("std");
const event = @import("event.zig");
const log = @import("log.zig");
const StorePath = @import("store_path.zig").StorePath;

/// One rebuild and what became of it.
pub const Attempt = struct {
    id: event.Id,
    action: event.Action,
    revision: ?event.Revision,
    /// Null when no result was recorded: it is still running, or it was cut
    /// off by a crash or a power loss. The log alone cannot tell which.
    outcome: ?event.Outcome = null,
    /// The event with the outcome, which says when it ended.
    finished: ?event.Id = null,
    /// The latest verdict wins.
    mark: ?Mark = null,
};

/// The state of an attempt, as it is shown.
pub const Status = enum {
    /// Marked by hand as working.
    worked,
    /// It switched, but someone found a problem afterwards.
    broke,
    /// It succeeded, and nobody has given a verdict yet.
    unjudged,
    build_failed,
    activation_failed,
    boot_entry_failed,
    not_applied,
    cancelled,
    no_result,
};

/// Works out the status from the outcome and the mark.
pub fn status(attempt: Attempt) Status {
    return switch (attempt.outcome orelse return .no_result) {
        .succeeded => if (attempt.mark) |mark| switch (mark.verdict) {
            .good => .worked,
            .bad => .broke,
        } else .unjudged,
        .build_failed => .build_failed,
        .activation_failed => .activation_failed,
        .boot_entry_failed => .boot_entry_failed,
        .not_applied => .not_applied,
        .cancelled => .cancelled,
    };
}

/// The system an attempt ended with, if it got as far as building one.
pub fn system(attempt: Attempt) ?StorePath {
    return switch (attempt.outcome orelse return null) {
        .succeeded => |s| s.system,
        .activation_failed => |f| f.system,
        .boot_entry_failed => |f| f.system,
        .not_applied => |n| n.system,
        .build_failed, .cancelled => null,
    };
}

/// The latest attempt before `list[index]` that put a system in place: what
/// to compare with. A plain build never became the running system.
pub fn previousInUse(list: []const Attempt, index: usize) ?Attempt {
    var i = index;
    while (i > 0) {
        i -= 1;
        const outcome = list[i].outcome orelse continue;
        if (outcome == .succeeded and list[i].action != .build) return list[i];
    }
    return null;
}

/// A verdict with its note.
pub const Mark = struct {
    verdict: event.Verdict,
    note: []const u8,
};

/// The first three mean that the events cannot have happened in this order.
pub const Error = error{ DuplicateAttempt, UnknownAttempt, FinishedTwice, OutOfMemory };

/// Attempts in the order they were started. File order decides, not the time
/// in the ids, so a clock that was set back cannot reorder history. After an
/// error, `diagnostics` has the line of the event, as each has its own.
pub fn attempts(arena: std.mem.Allocator, events: []const event.Event, diagnostics: *log.Diagnostics) Error![]const Attempt {
    var result: std.ArrayList(Attempt) = .empty;
    var index: std.AutoHashMapUnmanaged(u128, usize) = .empty;
    for (events, 1..) |e, line| {
        diagnostics.line = line;
        switch (e.body) {
            .started => |started| {
                const slot = try index.getOrPut(arena, e.id.ulid.raw());
                if (slot.found_existing) return error.DuplicateAttempt;
                slot.value_ptr.* = result.items.len;
                try result.append(arena, .{
                    .id = e.id,
                    .action = started.action,
                    .revision = started.revision,
                });
            },
            .finished => |finished| {
                const i = index.get(finished.attempt.ulid.raw()) orelse return error.UnknownAttempt;
                const attempt = &result.items[i];
                if (attempt.outcome != null) return error.FinishedTwice;
                attempt.outcome = finished.outcome;
                attempt.finished = e.id;
            },
            .marked => |marked| {
                const i = index.get(marked.attempt.ulid.raw()) orelse return error.UnknownAttempt;
                result.items[i].mark = .{ .verdict = marked.verdict, .note = marked.note };
            },
        }
    }
    return result.items;
}

const testing = std.testing;

fn testId(comptime last: u8) event.Id {
    return event.Id.parse("01KD8Z0000000000000000000" ++ .{last}) catch unreachable;
}

const start: event.Event = .{ .id = testId('1'), .body = .{ .started = .{ .action = .@"switch" } } };
const cancel: event.Event = .{ .id = testId('2'), .body = .{ .finished = .{ .attempt = testId('1'), .outcome = .cancelled } } };

fn verdictEvent(comptime last: u8, verdict: event.Verdict) event.Event {
    return .{ .id = testId(last), .body = .{ .marked = .{ .attempt = testId('1'), .verdict = verdict } } };
}

test "combines the events of an attempt, and the last verdict wins" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diagnostics: log.Diagnostics = .{};
    const result = try attempts(arena.allocator(), &.{ start, cancel, verdictEvent('3', .good), verdictEvent('4', .bad) }, &diagnostics);
    try testing.expectEqual(1, result.len);
    try testing.expectEqual(.cancelled, std.meta.activeTag(result[0].outcome.?));
    try testing.expect(result[0].finished.?.eql(cancel.id));
    try testing.expectEqual(.bad, result[0].mark.?.verdict);
}

test "an attempt without a result has no outcome" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diagnostics: log.Diagnostics = .{};
    const result = try attempts(arena.allocator(), &.{start}, &diagnostics);
    try testing.expectEqual(null, result[0].outcome);
}

test "rejects events that cannot have happened, and says where" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostics: log.Diagnostics = .{};
    try testing.expectError(error.UnknownAttempt, attempts(a, &.{cancel}, &diagnostics));
    try testing.expectError(error.FinishedTwice, attempts(a, &.{ start, cancel, cancel }, &diagnostics));
    try testing.expectError(error.DuplicateAttempt, attempts(a, &.{ start, start, cancel, cancel }, &diagnostics));
    try testing.expectEqual(2, diagnostics.line);
}

test "compares with the last system that was in use" {
    const path: StorePath = .{ .text = "/nix/store/00000000000000000000000000000001-nixos-system-vm-26.11" };
    const ok: event.Outcome = .{ .succeeded = .{ .system = path } };
    const list = [_]Attempt{
        .{ .id = testId('1'), .action = .@"switch", .revision = null, .outcome = ok },
        .{ .id = testId('2'), .action = .build, .revision = null, .outcome = ok },
        .{ .id = testId('3'), .action = .@"switch", .revision = null, .outcome = .{ .build_failed = .{ .status = 1 } } },
        .{ .id = testId('4'), .action = .@"switch", .revision = null },
        .{ .id = testId('5'), .action = .@"switch", .revision = null, .outcome = ok },
    };
    try testing.expect(previousInUse(&list, 4).?.id.eql(testId('1')));
    try testing.expectEqual(null, previousInUse(&list, 0));
}

test "a verdict only counts for an attempt that succeeded" {
    const bad: Mark = .{ .verdict = .bad, .note = "" };
    const failed: Attempt = .{ .id = testId('1'), .action = .@"switch", .revision = null, .outcome = .{ .build_failed = .{ .status = 1 } }, .mark = bad };
    try testing.expectEqual(.build_failed, status(failed));
}
