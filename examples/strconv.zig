//! Example demonstrating stdgo.strconv conversions and quoting.
//! Run with: zig build run-strconv

const std = @import("std");
const stdgo = @import("stdgo");

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();

    std.debug.print("=== stdgo: strconv Example ===\n\n", .{});

    const parsed_int = try stdgo.strconv.parseInt("0x1f4", 0, 64);
    const parsed_bool = try stdgo.strconv.parseBool("TRUE");
    const float_str = try stdgo.strconv.formatFloat(allocator, 3.14159265, 'f', 4, 64);
    defer allocator.free(float_str);

    const raw = "Name:\t\"Go & Zig\"\nStatus:\tReady";
    const quoted = try stdgo.strconv.quote(allocator, raw);
    defer allocator.free(quoted);
    const unquoted = try stdgo.strconv.unquote(allocator, quoted);
    defer allocator.free(unquoted);

    std.debug.print("parseInt(\"0x1f4\") = {d}\n", .{parsed_int});
    std.debug.print("parseBool(\"TRUE\") = {}\n", .{parsed_bool});
    std.debug.print("formatFloat(pi, 4) = {s}\n", .{float_str});
    std.debug.print("quote = {s}\n", .{quoted});
    std.debug.print("unquote matches original = {}\n", .{std.mem.eql(u8, raw, unquoted)});
}
