//! Example demonstrating stdgo.html escaping and entity unescaping.
//! Run with: zig build run-html

const std = @import("std");
const stdgo = @import("stdgo");

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();

    std.debug.print("=== stdgo: html Example ===\n\n", .{});

    const html_input = "<div class=\"banner\">stdgo & Zig 'Rocks'</div>";
    const escaped = try stdgo.html.escapeString(allocator, html_input);
    defer allocator.free(escaped);

    const entity_input = "Price: &euro;45 &copy; 2026 &#x4E2D;&#x6587; &amp; &quot;Done&quot;";
    const unescaped = try stdgo.html.unescapeString(allocator, entity_input);
    defer allocator.free(unescaped);

    std.debug.print("escapeString:   {s}\n", .{escaped});
    std.debug.print("unescapeString: {s}\n", .{unescaped});
}
