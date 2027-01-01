//! The pure core of nixos-history: no clock, no files, no
//! processes. Bytes come in, typed values go out. Everything that touches the system belongs in the
//! programs that use this module.

pub const available = @import("available.zig");
pub const bisect = @import("bisect.zig");
pub const config = @import("config.zig");
pub const event = @import("event.zig");
pub const log = @import("log.zig");
pub const history = @import("history.zig");
pub const journal = @import("journal.zig");
pub const verdict = @import("verdict.zig");
pub const package = @import("package.zig");
pub const diff = @import("diff.zig");
pub const template = @import("template.zig");
pub const StorePath = @import("store_path.zig").StorePath;

test {
    _ = available;
    _ = bisect;
    _ = config;
    _ = event;
    _ = log;
    _ = history;
    _ = journal;
    _ = verdict;
    _ = package;
    _ = diff;
    _ = StorePath;
}
