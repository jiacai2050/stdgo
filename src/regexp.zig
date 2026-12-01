const regexp = @import("regexp/regexp.zig");

pub const Regexp = regexp.Regexp;
pub const compile = regexp.Regexp.compile;
pub const compilePosix = regexp.Regexp.compilePosix;
pub const mustCompile = regexp.Regexp.mustCompile;
pub const quoteMeta = regexp.quoteMeta;
pub const match = regexp.matchBytes;
pub const matchString = regexp.matchString;
pub const Error = regexp.Error;

test {
    @import("std").testing.refAllDecls(@This());
}
