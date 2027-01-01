const std = @import("std");
const core = @import("core");
const zid = @import("zid");

/// Makes event ids from the real clock and the system's randomness.
pub const Ids = struct {
    clock: zid.SystemClock,
    random: zid.IoRandom,

    const Generator = zid.RandomGenerator(core.event.Ulid, zid.SystemClock, zid.IoRandom);

    pub fn init(io: std.Io) Ids {
        return .{ .clock = .init(io), .random = .init(io) };
    }

    pub fn next(self: *Ids) !core.event.Id {
        var generator: Generator = .init(.{ .clock = &self.clock, .random = &self.random });
        return .{ .ulid = try generator.next() };
    }
};
