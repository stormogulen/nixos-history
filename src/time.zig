//! Shows times to people.

const std = @import("std");

/// Formats as `27 Dec 2026 10:40`, in UTC.
pub const Long = struct {
    unix_millis: u64,

    /// Prints the time with `{f}`.
    pub fn format(self: Long, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const parts: Parts = .of(self.unix_millis);
        try writer.print("{d:>2} {s} {d} {d:0>2}:{d:0>2}", .{ parts.day, parts.month, parts.year, parts.hour, parts.minute });
    }
};

/// Formats as `27 Dec 10:40`, in UTC, for where there is little room. Local time needs the time zone rules,
/// which are not read yet.
pub const Short = struct {
    unix_millis: u64,

    /// Prints the time with `{f}`.
    pub fn format(self: Short, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const parts: Parts = .of(self.unix_millis);
        try writer.print("{d:>2} {s} {d:0>2}:{d:0>2}", .{ parts.day, parts.month, parts.hour, parts.minute });
    }
};

const Parts = struct {
    year: u16,
    month: []const u8,
    day: u8,
    hour: u8,
    minute: u8,

    fn of(unix_millis: u64) Parts {
        const seconds: std.time.epoch.EpochSeconds = .{ .secs = unix_millis / 1000 };
        const year_day = seconds.getEpochDay().calculateYearDay();
        const month_day = year_day.calculateMonthDay();
        const time = seconds.getDaySeconds();
        const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
        return .{
            .year = year_day.year,
            .month = months[month_day.month.numeric() - 1],
            .day = @as(u8, month_day.day_index) + 1,
            .hour = time.getHoursIntoDay(),
            .minute = time.getMinutesIntoHour(),
        };
    }
};

test "formats a time" {
    try std.testing.expectFmt(" 1 Jan 00:00", "{f}", .{Short{ .unix_millis = 0 }});
    try std.testing.expectFmt("27 Dec 10:40", "{f}", .{Short{ .unix_millis = 1_798_368_000_000 }});
    try std.testing.expectFmt("27 Dec 2026 10:40", "{f}", .{Long{ .unix_millis = 1_798_368_000_000 }});
    // The latest time that fits in an id.
    try std.testing.expectFmt(" 2 Aug 10889 05:31", "{f}", .{Long{ .unix_millis = std.math.maxInt(u48) }});
}
