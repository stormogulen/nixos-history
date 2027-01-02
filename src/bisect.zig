//! Finds the commit that broke something, by testing the one halfway between
//! a commit that works and one that does not, again and again.

const std = @import("std");
const event = @import("event.zig");
const history = @import("history.zig");
const Commit = event.Commit;

/// How it went with one commit.
pub const Verdict = enum {
    worked,
    broke,
    /// It cannot be tested, for example because it does not build.
    skip,
};

/// What to do next.
pub const Next = union(enum) {
    /// Test this candidate.
    candidate: usize,
    /// The first one that is broken.
    found: usize,
    /// The first broken one is among these. The rest of them were skipped.
    one_of: struct { first: usize, last: usize },
};

/// `Contradiction`: an older commit broke and a newer one works.
pub const Error = error{Contradiction};

/// `verdicts` has one entry per candidate, oldest first, and null for those
/// not tested yet. The last candidate is known to be broken, and whatever
/// came before the first is known to work.
pub fn next(verdicts: []const ?Verdict) Error!Next {
    const range = try Range.of(verdicts);
    if (range.low == range.high) return .{ .found = range.high };

    // The untested candidate closest to the middle.
    const middle = range.low + (range.high - range.low) / 2;
    var best: ?usize = null;
    for (range.low..range.high) |i| {
        if (verdicts[i] != null) continue;
        if (best == null or distance(i, middle) < distance(best.?, middle)) best = i;
    }
    return if (best) |i| .{ .candidate = i } else .{ .one_of = .{ .first = range.low, .last = range.high } };
}

/// At most this many tests remain, if none is skipped.
pub fn testsLeft(verdicts: []const ?Verdict) Error!usize {
    const range = try Range.of(verdicts);
    return std.math.log2_int_ceil(usize, range.high - range.low + 1);
}

/// The first broken candidate is somewhere in `low..=high`.
const Range = struct {
    low: usize,
    high: usize,

    fn of(verdicts: []const ?Verdict) Error!Range {
        std.debug.assert(verdicts.len > 0);
        var range: Range = .{ .low = 0, .high = verdicts.len - 1 };
        for (verdicts, 0..) |verdict, i| switch (verdict orelse continue) {
            .worked => range.low = i + 1,
            .broke => range.high = @min(range.high, i),
            .skip => {},
        };
        // An older one broke and a newer one works, so the problem comes and
        // goes, and a search like this cannot find it.
        if (range.low > range.high) return error.Contradiction;
        return range;
    }
};

fn distance(a: usize, b: usize) usize {
    return if (a > b) a - b else b - a;
}

/// A search in progress. It is saved between tests, as they can take days and
/// a restart or two.
pub const Session = struct {
    v: u32 = version,
    repository: []const u8,
    /// Oldest first. The last is the one that was marked as broken.
    commits: []const Commit,
    verdicts: []const ?Verdict,
    /// The boot in which NixOS was last told to switch to a commit.
    boot: ?[]const u8 = null,

    /// The format of the saved search.
    pub const version = 1;

    /// Writes it as one line of JSON.
    pub fn encode(self: Session, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try std.json.Stringify.value(self, .{}, writer);
        try writer.writeByte('\n');
    }

    /// Reads what `encode` wrote. `InvalidSession` if it is damaged or from
    /// another version. The result lives in `arena`.
    pub fn decode(arena: std.mem.Allocator, text: []const u8) error{ OutOfMemory, InvalidSession }!Session {
        const session = std.json.parseFromSliceLeaky(Session, arena, text, .{ .allocate = .alloc_always }) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidSession;
        if (session.v != version or session.commits.len == 0 or session.commits.len != session.verdicts.len) return error.InvalidSession;
        return session;
    }

    /// The same search with one more answer.
    pub fn with(self: Session, arena: std.mem.Allocator, index: usize, verdict: Verdict) error{OutOfMemory}!Session {
        std.debug.assert(self.verdicts[index] == null); // nothing is tested twice
        const verdicts = try arena.dupe(?Verdict, self.verdicts);
        verdicts[index] = verdict;
        var result = self;
        result.verdicts = verdicts;
        return result;
    }
};

/// The two commits to search between.
pub const Ends = struct { worked: Commit, broke: Commit };

/// Why the history does not say where to search.
pub const EndsError = error{
    NothingBroke,
    NothingWorkedBefore,
    /// The config was not in Git, or had changes that were not committed, so
    /// there is no commit to go back to.
    NoCommit,
    SameCommit,
};

/// Takes the latest attempt marked as broken, and the latest before it that
/// is marked as working.
pub fn endsFrom(attempts: []const history.Attempt) EndsError!Ends {
    const broke = lastWith(attempts, .broke) orelse return error.NothingBroke;
    const worked = lastWith(attempts[0..broke], .worked) orelse return error.NothingWorkedBefore;
    const ends: Ends = .{ .worked = try cleanCommit(attempts[worked]), .broke = try cleanCommit(attempts[broke]) };
    if (std.mem.eql(u8, ends.worked.text, ends.broke.text)) return error.SameCommit;
    return ends;
}

fn lastWith(attempts: []const history.Attempt, status: history.Status) ?usize {
    var i = attempts.len;
    while (i > 0) {
        i -= 1;
        if (history.status(attempts[i]) == status) return i;
    }
    return null;
}

fn cleanCommit(attempt: history.Attempt) error{NoCommit}!Commit {
    const revision = attempt.revision orelse return error.NoCommit;
    return if (revision.dirty) error.NoCommit else revision.commit;
}

const testing = std.testing;

/// Answers truthfully until the search ends, and counts the tests.
fn search(verdicts: []?Verdict, culprit: usize, skipped: []const bool) !struct { Next, usize } {
    @memset(verdicts, null);
    var tests: usize = 0;
    while (true) switch (try next(verdicts)) {
        .candidate => |i| {
            try testing.expectEqual(null, verdicts[i]); // never asks twice
            if (skipped[i]) {
                verdicts[i] = .skip;
                continue;
            }
            tests += 1;
            verdicts[i] = if (i >= culprit) .broke else .worked;
        },
        .found, .one_of => return .{ try next(verdicts), tests },
    };
}

test "finds every culprit, in as few tests as promised" {
    var buffer: [70]?Verdict = undefined;
    const none: [70]bool = @splat(false);
    for (1..buffer.len + 1) |len| {
        const verdicts = buffer[0..len];
        @memset(verdicts, null);
        const promised = try testsLeft(verdicts);
        for (0..len) |culprit| {
            const result, const tests = try search(verdicts, culprit, &none);
            try testing.expectEqual(culprit, result.found);
            try testing.expect(tests <= promised);
        }
    }
}

test "is right with every combination of commits that cannot be tested" {
    var verdicts: [9]?Verdict = undefined;
    for (0..1 << (verdicts.len - 1)) |mask| {
        var skipped: [verdicts.len]bool = @splat(false);
        for (skipped[0 .. verdicts.len - 1], 0..) |*skip, i| skip.* = mask & (@as(usize, 1) << @intCast(i)) != 0;
        for (0..verdicts.len) |culprit| {
            const result, _ = try search(&verdicts, culprit, &skipped);
            switch (result) {
                .found => |i| try testing.expectEqual(culprit, i),
                .one_of => |range| {
                    try testing.expect(range.first <= culprit and culprit <= range.last);
                    // Only skipped ones are in doubt.
                    for (skipped[range.first..range.last]) |skip| try testing.expect(skip);
                },
                .candidate => unreachable,
            }
        }
    }
}

test "notices a problem that comes and goes" {
    try testing.expectError(error.Contradiction, next(&.{ .broke, .worked, null }));
}

const commit_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const commit_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";

fn testAttempt(comptime last: u8, comptime commit: []const u8, verdict: ?event.Verdict) history.Attempt {
    return .{
        .id = event.Id.parse("01KD8Z0000000000000000000" ++ .{last}) catch unreachable,
        .action = .@"switch",
        .revision = .{ .commit = .{ .text = commit }, .dirty = false },
        .outcome = .{ .succeeded = .{ .system = .{ .text = "/nix/store/00000000000000000000000000000001-x-1" } } },
        .mark = if (verdict) |v| .{ .verdict = v, .note = "" } else null,
    };
}

test "takes the ends from the history" {
    const good = testAttempt('1', commit_a, .good);
    const unmarked = testAttempt('2', commit_a, null);
    const bad = testAttempt('3', commit_b, .bad);
    const later = testAttempt('4', commit_a, .good); // a rollback, say
    const ends = try endsFrom(&.{ good, unmarked, bad, later });
    try testing.expectEqualStrings(commit_a, ends.worked.text);
    try testing.expectEqualStrings(commit_b, ends.broke.text);

    try testing.expectError(error.NothingBroke, endsFrom(&.{ good, unmarked }));
    try testing.expectError(error.NothingWorkedBefore, endsFrom(&.{ unmarked, bad, later }));
    try testing.expectError(error.SameCommit, endsFrom(&.{ good, testAttempt('3', commit_a, .bad) }));
    var dirty = bad;
    dirty.revision.?.dirty = true;
    try testing.expectError(error.NoCommit, endsFrom(&.{ good, dirty }));
}

test "a session survives a round trip" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const start: Session = .{ .repository = "/r", .commits = &.{ .{ .text = commit_a }, .{ .text = commit_b } }, .verdicts = &.{ null, null } };
    const session = try start.with(a, 0, .skip);
    var text: std.Io.Writer.Allocating = .init(a);
    try session.encode(&text.writer);
    try testing.expectEqualDeep(session, try Session.decode(a, text.written()));
    try testing.expectError(error.InvalidSession, Session.decode(a, "{\"v\":1,\"repository\":\"/r\",\"commits\":[],\"verdicts\":[]}"));
}
