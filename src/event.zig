//! What the recorder writes down. Events are facts and never change; the
//! current state of an attempt is computed from them in history.zig.

const std = @import("std");
const zid = @import("zid");
const json = @import("json.zig");
const StorePath = @import("store_path.zig").StorePath;

pub const Ulid = zid.RandomOrderedId(.ulid(struct {}));

/// Names one event, and says when it happened. The id of a `started` event
/// also names the attempt. Random rather than node + sequence, because every
/// run of the recorder is a new process with nothing to resume from.
pub const Id = struct {
    ulid: Ulid,

    pub fn parse(text: []const u8) zid.ParseError!Id {
        return .{ .ulid = try Ulid.parse(text) };
    }

    pub fn eql(self: Id, other: Id) bool {
        return self.ulid.eql(other.ulid);
    }

    pub fn unixMillis(self: Id) u64 {
        return self.ulid.unixMillis();
    }

    pub fn jsonStringify(self: Id, writer: anytype) !void {
        try writer.write(&self.ulid.toString());
    }

    pub fn jsonParse(arena: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Id {
        return json.parseString(Id, arena, source, options);
    }
};

pub const Event = struct {
    id: Id,
    body: Body,
};

pub const Body = union(enum) {
    started: Started,
    finished: Finished,
    marked: Marked,
};

pub const Started = struct {
    action: Action,
    /// The commit the config was built from, if it is a Git repository.
    revision: ?Revision = null,
};

pub const Action = enum { build, @"test", @"switch", boot, rollback };

pub const Revision = struct {
    commit: Commit,
    /// True when there were uncommitted changes, so the commit alone does
    /// not reproduce the build.
    dirty: bool,
};

pub const Finished = struct {
    attempt: Id,
    outcome: Outcome,
};

pub const Outcome = union(enum) {
    succeeded: Succeeded,
    /// Evaluation or build failed. The running system did not change.
    build_failed: struct { status: u8 },
    /// It built, but NixOS could not switch to it cleanly.
    activation_failed: struct { system: StorePath, status: u8 },
    /// It is running now, but the boot menu could not be updated, for example
    /// because /boot is full. The next restart brings back the old system.
    boot_entry_failed: struct { system: StorePath, status: u8 },
    /// It stopped before NixOS began to switch: the question was answered
    /// with no, or the password was wrong. For `boot`, it can also mean
    /// that the boot menu could not be updated. The system is unknown for a rollback, and with a
    /// tool that cannot show what it built: then the build may have failed.
    not_applied: struct { system: ?StorePath = null, status: u8 },
    /// Stopped with Ctrl-C.
    cancelled,
};

pub const Succeeded = struct {
    system: StorePath,
    /// Only `switch`, `boot` and `rollback` end at a numbered generation.
    generation: ?u32 = null,
};

/// The human verdict: a switch can succeed and still break the sound.
pub const Marked = struct {
    attempt: Id,
    verdict: Verdict,
    note: []const u8 = "",
};

pub const Verdict = enum { good, bad };

/// A full Git commit hash, SHA-1 or SHA-256.
pub const Commit = struct {
    text: []const u8,

    pub fn parse(text: []const u8) error{InvalidCommit}!Commit {
        if (text.len != 40 and text.len != 64) return error.InvalidCommit;
        for (text) |c| switch (c) {
            '0'...'9', 'a'...'f' => {},
            else => return error.InvalidCommit,
        };
        return .{ .text = text };
    }

    pub fn short(self: Commit) []const u8 {
        return self.text[0..7];
    }

    pub fn jsonStringify(self: Commit, writer: anytype) !void {
        try writer.write(self.text);
    }

    pub fn jsonParse(arena: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Commit {
        return json.parseString(Commit, arena, source, options);
    }
};

test "a commit must be a full lowercase hash" {
    const full = "0123456789abcdef0123456789abcdef01234567";
    try std.testing.expectEqualStrings("0123456", (try Commit.parse(full)).short());
    try std.testing.expectError(error.InvalidCommit, Commit.parse("0123456"));
    try std.testing.expectError(error.InvalidCommit, Commit.parse("Z" ++ full[1..]));
}
