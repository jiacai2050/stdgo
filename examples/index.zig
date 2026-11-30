//! Example demonstrating stdgo.index.suffixarray fast substring search.
//! Run with: zig build run-index

const std = @import("std");
const stdgo = @import("stdgo");

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();

    std.debug.print("=== stdgo: index.suffixarray Example ===\n\n", .{});

    const corpus = "the quick brown fox jumps over the lazy dog in the park";
    var sa_index = try stdgo.index.suffixarray.new(gpa, corpus);
    defer sa_index.deinit();

    const matches = try sa_index.findAllIndex(gpa, "the");
    defer gpa.free(matches);

    std.debug.print("Found {d} occurrences of 'the' at offsets: {any}\n", .{ matches.len, matches });
}
