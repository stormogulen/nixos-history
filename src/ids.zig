//! Makes ids for the events, outside the core as it needs the clock.

const std = @import("std");
const core = @import("core");
const zid = @import("zid");

/// Makes event ids from the real clock and the system's randomness.
pub const Ids = struct {
    clock: zid.SystemClock,
    random: zid.IoRandom,

    const Generator = zid.RandomGenerator(core.event.Ulid, zid.SystemClock, zid.IoRandom);

    /// Takes the clock and the randomness from `io`.
    pub fn init(io: std.Io) Ids {
        return .{ .clock = .init(io), .random = .init(io) };
    }

    /// Makes a new id from the current time.
    pub fn next(self: *Ids) !core.event.Id {
        var generator: Generator = .init(.{ .clock = &self.clock, .random = &self.random });
        return .{ .ulid = try generator.next() };
    }
};
