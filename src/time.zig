const std = @import("std");

/// Formats as `27 Dec 10:40`, in UTC. Local time needs the time zone rules,
/// which are not read yet.
pub const Short = struct {
    unix_millis: u64,

    pub fn format(self: Short, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const seconds: std.time.epoch.EpochSeconds = .{ .secs = self.unix_millis / 1000 };
        const month_day = seconds.getEpochDay().calculateYearDay().calculateMonthDay();
        const time = seconds.getDaySeconds();
        const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
        try writer.print("{d:>2} {s} {d:0>2}:{d:0>2}", .{
            month_day.day_index + 1,
            months[month_day.month.numeric() - 1],
            time.getHoursIntoDay(),
            time.getMinutesIntoHour(),
        });
    }
};

test "formats a time" {
    try std.testing.expectFmt(" 1 Jan 00:00", "{f}", .{Short{ .unix_millis = 0 }});
    try std.testing.expectFmt("27 Dec 10:40", "{f}", .{Short{ .unix_millis = 1_798_368_000_000 }});
}
