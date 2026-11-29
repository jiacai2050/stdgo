const zip_struct = @import("zip/struct.zig");
const reader = @import("zip/reader.zig");
const writer = @import("zip/writer.zig");

pub const Method = zip_struct.Method;
pub const FileHeader = zip_struct.FileHeader;
pub const Reader = reader.Reader;
pub const File = reader.File;
pub const Writer = writer.Writer;
pub const Error = reader.Error;

test {
    @import("std").testing.refAllDecls(@This());
    _ = zip_struct;
    _ = reader;
    _ = writer;
}
