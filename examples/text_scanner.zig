//! Example demonstrating stdgo.text.scanner UTF-8 tokenizer.
//! Run with: zig build run-text-scanner

const std = @import("std");
const stdgo = @import("stdgo");

pub fn main(_: std.process.Init) !void {
    std.debug.print("=== stdgo: text.scanner Example ===\n\n", .{});

    const code_snippet = "const pi = 3.14; var name = \"stdgo\"; // config";
    var scanner = stdgo.text.scanner.Scanner.init(code_snippet);
    while (true) {
        const tok = scanner.scan();
        if (tok == .eof) break;
        if (tok == .ident or tok == .int or tok == .float or tok == .string) {
            std.debug.print("- {s: <8} {s}\n", .{ @tagName(tok), scanner.tokenText() });
        }
    }
}
