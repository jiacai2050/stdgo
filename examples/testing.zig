//! Example demonstrating stdgo.testing (iotest & quick).
//! Run with: zig build run-testing

const std = @import("std");
const stdgo = @import("stdgo");
const iotest = stdgo.testing.iotest;
const quick = stdgo.testing.quick;

pub fn main(_: std.process.Init) !void {
    std.debug.print("=== stdgo: testing (iotest & quick) Example ===\n\n", .{});

    // 1. testing.iotest: OneByteReader & TruncateWriter
    var fixed_r = std.Io.Reader.fixed("ABCDEFGHIJ");
    var one_byte_r = iotest.OneByteReader.init(&fixed_r);
    var obr = one_byte_r.reader();

    var single_byte_buf: [1]u8 = undefined;
    var writer_1b = std.Io.Writer.fixed(&single_byte_buf);
    _ = try obr.stream(&writer_1b, .unlimited);
    std.debug.print("1. OneByteReader chunk: '{c}'\n", .{single_byte_buf[0]});

    var trunc_buf: [32]u8 = undefined;
    var dst_w = std.Io.Writer.fixed(&trunc_buf);
    var trunc_writer = iotest.TruncateWriter.init(&dst_w, 7);
    try trunc_writer.writer().writeAll("Hello, World!");
    std.debug.print("   TruncateWriter(7):  '{s}'\n\n", .{dst_w.buffered()});

    // 2. testing.quick: Property-based testing
    const xor_inv = struct {
        fn check(a: u64, b: u64) bool {
            return ((a ^ b) ^ b) == a;
        }
    }.check;
    try quick.check(xor_inv, .{ .max_count = 200 });
    std.debug.print("2. quick.check(((a ^ b) ^ b) == a): PASSED (200 samples)\n", .{});
}
