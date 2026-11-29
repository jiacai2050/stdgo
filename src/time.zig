const duration = @import("time/duration.zig");
const time = @import("time/time.zig");
pub const rate = @import("time/rate.zig");

pub const Duration = duration.Duration;
pub const parseDuration = duration.parseDuration;

pub const Time = time.Time;
pub const Month = time.Month;
pub const Weekday = time.Weekday;
pub const Location = time.Location;
pub const date = time.date;
pub const parse = time.parse;
pub const ParseError = time.ParseError;
pub const sleep = time.sleep;

// Standard Go layouts
pub const ANSIC = time.ANSIC;
pub const UnixDate = time.UnixDate;
pub const RubyDate = time.RubyDate;
pub const RFC822 = time.RFC822;
pub const RFC822Z = time.RFC822Z;
pub const RFC850 = time.RFC850;
pub const RFC1123 = time.RFC1123;
pub const RFC1123Z = time.RFC1123Z;
pub const RFC3339 = time.RFC3339;
pub const RFC3339Nano = time.RFC3339Nano;
pub const Kitchen = time.Kitchen;
pub const Stamp = time.Stamp;
pub const StampMilli = time.StampMilli;
pub const StampMicro = time.StampMicro;
pub const StampNano = time.StampNano;
pub const DateTime = time.DateTime;
pub const DateOnly = time.DateOnly;
pub const TimeOnly = time.TimeOnly;

test {
    @import("std").testing.refAllDecls(@This());
    _ = duration;
    _ = time;
}
