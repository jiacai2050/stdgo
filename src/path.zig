const path_match = @import("path/match.zig");
pub const match = path_match.match;
pub const Error = path_match.Error;

pub const filepath = @import("path/filepath.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = path_match;
}
