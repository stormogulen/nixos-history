//! Decides how an attempt ended. `nh` and `nixos-rebuild` exit with the same
//! code whether the build or the activation failed, so the exit code alone is
//! not enough. The recorder collects evidence and this decides.

const std = @import("std");
const event = @import("event.zig");
const journal = @import("journal.zig");
const StorePath = @import("store_path.zig").StorePath;

/// What the recorder saw.
pub const Evidence = struct {
    action: event.Action,
    exit: Exit,
    built: Built,
    /// The running system before and after.
    current_before: ?StorePath,
    current_after: ?StorePath,
    /// What boots by default now, and its generation.
    boot_default: ?StorePath,
    generation: ?u32,
    /// What NixOS logged since the start, oldest first.
    journal: []const journal.Switch,
};

/// What the build left behind.
pub const Built = union(enum) {
    /// The tool cannot tell.
    unknown,
    nothing,
    system: StorePath,

    fn path(self: Built) ?StorePath {
        return switch (self) {
            .unknown, .nothing => null,
            .system => |s| s,
        };
    }
};

/// How a program ended.
pub const Exit = union(enum) {
    code: u8,
    /// Stopped with Ctrl-C.
    interrupted,
};

/// What a program that stops for Ctrl-C exits with, by custom.
pub const interrupted_code = 130;

/// Why there is no outcome.
pub const Error = error{
    /// It claims success, but there is no system to show for it.
    NoSystem,
};

/// Weighs the evidence.
pub fn outcome(evidence: Evidence) Error!event.Outcome {
    const status: u8 = switch (evidence.exit) {
        .code => |code| code,
        .interrupted => interrupted_code,
    };
    if (status == 0) return .{ .succeeded = .{
        .system = switch (evidence.action) {
            .rollback => evidence.current_after,
            .build => evidence.built.path(),
            .@"test", .@"switch" => evidence.built.path() orelse evidence.current_after,
            .boot => evidence.built.path() orelse evidence.boot_default,
        } orelse return error.NoSystem,
        .generation = switch (evidence.action) {
            .@"switch", .boot, .rollback => evidence.generation,
            .build, .@"test" => null,
        },
    } };

    switch (progress(evidence, status)) {
        .not_begun => {},
        .failed => |failed| return .{ .activation_failed = .{ .system = failed.system, .status = failed.status } },
        .switched => |system| return .{ .boot_entry_failed = .{ .system = system, .status = status } },
    }
    if (status == interrupted_code) return .cancelled;
    if (evidence.built == .nothing or evidence.action == .build) return .{ .build_failed = .{ .status = status } };
    return .{ .not_applied = .{ .system = evidence.built.path(), .status = status } };
}

const Progress = union(enum) {
    not_begun,
    failed: struct { system: StorePath, status: u8 },
    /// The switch itself went well, so what failed came after it.
    switched: StorePath,
};

/// How far NixOS came with the switch. The journal is the best witness, as it
/// has the real status. Without access to it, a changed system shows at least
/// that the switch had begun. Without a finished build there was nothing to
/// switch to, so whatever was logged is about something else.
fn progress(evidence: Evidence, status: u8) Progress {
    if (evidence.built == .nothing or evidence.action == .build) return .not_begun;
    if (evidence.journal.len > 0) return switch (evidence.journal[evidence.journal.len - 1]) {
        .failed => |failed| .{ .failed = .{ .system = failed.system, .status = failed.status } },
        .started => |system| .{ .failed = .{ .system = system, .status = status } },
        .finished => |system| .{ .switched = system },
    };
    const after = evidence.current_after orelse return .not_begun;
    if (evidence.current_before) |before| if (before.eql(after)) return .not_begun;
    return .{ .failed = .{ .system = after, .status = status } };
}

const testing = std.testing;
const old: StorePath = .{ .text = "/nix/store/00000000000000000000000000000001-nixos-system-vm-26.11" };
const new: StorePath = .{ .text = "/nix/store/00000000000000000000000000000002-nixos-system-vm-26.11" };

const base: Evidence = .{
    .action = .@"switch",
    .exit = .{ .code = 0 },
    .built = .{ .system = new },
    .current_before = old,
    .current_after = old,
    .boot_default = new,
    .generation = 7,
    .journal = &.{},
};

fn with(comptime changes: anytype) Evidence {
    var evidence = base;
    inline for (@typeInfo(@TypeOf(changes)).@"struct".field_names) |name| @field(evidence, name) = @field(changes, name);
    return evidence;
}

test "success, with a generation only where there is one" {
    const cases = [_]struct { event.Action, ?u32 }{
        .{ .@"switch", 7 }, .{ .boot, 7 }, .{ .@"test", null }, .{ .build, null },
    };
    for (cases) |case| {
        var evidence = base;
        evidence.action = case[0];
        const result = (try outcome(evidence)).succeeded;
        try testing.expect(result.system.eql(new));
        try testing.expectEqual(case[1], result.generation);
    }
    const rollback = (try outcome(with(.{ .action = .rollback, .built = Built.unknown }))).succeeded;
    try testing.expect(rollback.system.eql(old));
    try testing.expectError(error.NoSystem, outcome(with(.{ .action = .build, .built = Built.nothing })));
}

test "nothing built means the build failed" {
    try testing.expectEqual(1, (try outcome(with(.{ .exit = Exit{ .code = 1 }, .built = Built.nothing }))).build_failed.status);
}

test "a switch that was logged is not about a build that made nothing" {
    const entries = [_]journal.Switch{ .{ .started = old }, .{ .finished = old } };
    const failed = with(.{ .exit = Exit{ .code = 1 }, .built = Built.nothing, .journal = &entries, .current_after = new });
    try testing.expectEqual(1, (try outcome(failed)).build_failed.status);
    try testing.expectEqual(1, (try outcome(with(.{ .exit = Exit{ .code = 1 }, .action = .build, .journal = &entries }))).build_failed.status);
}

test "a failed switch gets its status from the journal" {
    const entries = [_]journal.Switch{ .{ .started = new }, .{ .failed = .{ .system = new, .status = 4 } } };
    const result = (try outcome(with(.{ .exit = Exit{ .code = 1 }, .journal = &entries }))).activation_failed;
    try testing.expectEqual(4, result.status);
    try testing.expect(result.system.eql(new));
}

test "without the journal, a changed system shows that the switch had begun" {
    const result = try outcome(with(.{ .exit = Exit{ .code = 1 }, .current_after = new }));
    try testing.expectEqual(1, result.activation_failed.status);
}

test "built but never switched to is not a failed activation" {
    const result = (try outcome(with(.{ .exit = Exit{ .code = 1 } }))).not_applied;
    try testing.expect(result.system.?.eql(new));
    const rollback = (try outcome(with(.{ .action = .rollback, .exit = Exit{ .code = 1 }, .built = Built.unknown }))).not_applied;
    try testing.expectEqual(null, rollback.system);
}

test "a failure after a clean switch means the boot menu is out of date" {
    const entries = [_]journal.Switch{ .{ .started = new }, .{ .finished = new } };
    const result = try outcome(with(.{ .exit = Exit{ .code = 1 }, .journal = &entries, .current_after = new }));
    try testing.expect(result.boot_entry_failed.system.eql(new));
}

test "Ctrl-C cancels, unless NixOS had begun to switch" {
    try testing.expectEqual(.cancelled, std.meta.activeTag(try outcome(with(.{ .exit = Exit.interrupted, .built = Built.nothing }))));
    try testing.expectEqual(.cancelled, std.meta.activeTag(try outcome(with(.{ .exit = Exit{ .code = 130 } }))));
    const entries = [_]journal.Switch{.{ .started = new }};
    try testing.expectEqual(130, (try outcome(with(.{ .exit = Exit.interrupted, .journal = &entries }))).activation_failed.status);
}

test "a tool that cannot show what it built" {
    const unknown: Built = .unknown;
    try testing.expect((try outcome(with(.{ .built = unknown, .current_after = new }))).succeeded.system.eql(new));
    try testing.expect((try outcome(with(.{ .built = unknown, .action = .boot }))).succeeded.system.eql(new));
    // It may have been the build or a wrong password, and this does not guess.
    try testing.expectEqual(null, (try outcome(with(.{ .built = unknown, .exit = Exit{ .code = 1 } }))).not_applied.system);
    // A plain build has only one way to fail.
    try testing.expectEqual(.build_failed, std.meta.activeTag(try outcome(with(.{ .built = unknown, .action = .build, .exit = Exit{ .code = 1 } }))));
}
