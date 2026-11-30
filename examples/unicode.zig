//! Example demonstrating stdgo.unicode (classification, folding, utf16).
//! Run with: zig build run-unicode

const std = @import("std");
const stdgo = @import("stdgo");
const unicode = stdgo.unicode;

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();

    std.debug.print("=== stdgo: unicode & unicode.utf16 Example ===\n\n", .{});

    // 1. unicode classification & case folding
    std.debug.print("1. unicode classification & simpleFold:\n", .{});
    const test_runes = [_]u21{ 'A', '9', ' ', 0x4E2D, 0x3002, 0x212A };
    for (test_runes) |r| {
        std.debug.print("   U+{X:0>4} -> letter={}, digit={}, space={}, punct={}\n", .{
            r,
            unicode.isLetter(r),
            unicode.isDigit(r),
            unicode.isSpace(r),
            unicode.isPunct(r),
        });
    }
    std.debug.print("   simpleFold('K') -> U+{X:0>4}\n\n", .{unicode.simpleFold('K')});

    // 2. unicode.utf16 surrogate pair transcoding
    std.debug.print("2. unicode.utf16:\n", .{});
    const runes = [_]stdgo.Rune{ 0x1D11E, 0x6587, 'A' };
    const u16_encoded = try unicode.utf16.encode(allocator, &runes);
    defer allocator.free(u16_encoded);

    const u16_decoded = try unicode.utf16.decode(allocator, u16_encoded);
    defer allocator.free(u16_decoded);
    std.debug.print("   UTF-16 code units: {d}, round-trip match: {}\n", .{
        u16_encoded.len,
        std.mem.eql(stdgo.Rune, &runes, u16_decoded),
    });

    std.debug.print("\n=== unicode demo completed successfully! ===\n", .{});
}
