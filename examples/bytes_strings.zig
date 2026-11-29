//! Example demonstrating stdgo bytes and strings packages:
//! 1. bytes.Buffer: dynamic byte buffer with sliding window & io.Reader/Writer
//! 2. strings.Builder: zero-allocation string accumulation
//! 3. strings & bytes utility functions: Trim, Split, HasPrefix, Contains

const std = @import("std");
const stdgo = @import("stdgo");
const bytes = stdgo.bytes;
const strings = stdgo.strings;

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();

    std.debug.print("=== stdgo: bytes & strings Manipulation Example ===\n\n", .{});

    // -------------------------------------------------------------
    // 1. bytes.Buffer: Read/Write/Reset
    // -------------------------------------------------------------
    std.debug.print("1. bytes.Buffer dynamic manipulation:\n", .{});
    var buf = bytes.Buffer.init(gpa);
    defer buf.deinit();

    _ = try buf.write("Packet #100; ");
    _ = try buf.write("Status=READY; ");
    _ = try buf.write("Latency=12ms\n");

    std.debug.print("   Buffer content: {s}", .{buf.string()});
    std.debug.print("   Buffer length: {d} bytes, cap: {d}\n\n", .{ buf.len(), buf.cap() });

    // -------------------------------------------------------------
    // 2. strings.Builder: writer() & toOwnedSlice()
    // -------------------------------------------------------------
    std.debug.print("2. strings.Builder:\n", .{});
    var sb = strings.Builder.init(gpa);
    defer sb.deinit();

    _ = try sb.writeString("SELECT * FROM users WHERE ");
    try sb.writer().print("active = {any} AND role = '{s}'", .{ true, "admin" });

    std.debug.print("   Constructed Query: \"{s}\"\n", .{sb.string()});
    std.debug.print("   Length: {d}\n", .{sb.len()});

    const owned_query = try sb.toOwnedSlice();
    defer gpa.free(owned_query);
    std.debug.print("   Owned slice len: {d}, Builder len after transfer: {d}\n\n", .{ owned_query.len, sb.len() });

    // -------------------------------------------------------------
    // 3. String & Byte helpers (UTF-8 aware, zero-allocation APIs)
    // -------------------------------------------------------------
    std.debug.print("3. String & Byte utilities:\n", .{});
    const url_path = "   /api/v2/users/info.json   ";
    const trimmed = strings.trimSpace(url_path);
    std.debug.print("   TrimSpace: \"{s}\" -> \"{s}\"\n", .{ url_path, trimmed });

    const without_prefix = strings.trimPrefix(trimmed, "/api/v2");
    std.debug.print("   TrimPrefix('/api/v2'): \"{s}\"\n", .{without_prefix});

    const without_suffix = strings.trimSuffix(without_prefix, ".json");
    std.debug.print("   TrimSuffix('.json'): \"{s}\"\n", .{without_suffix});

    // Zero-allocation cut / cutPrefix / cutSuffix
    if (strings.cut("Content-Type: application/json", ": ")) |kv| {
        std.debug.print("   cut: before=\"{s}\", after=\"{s}\"\n", .{ kv.before, kv.after });
    }
    if (strings.cutPrefix("Bearer secret-token", "Bearer ")) |tok| {
        std.debug.print("   cutPrefix: \"{s}\"\n", .{tok});
    }
    if (strings.cutSuffix("report.tar.gz", ".gz")) |stem| {
        std.debug.print("   cutSuffix: \"{s}\"\n", .{stem});
    }

    // UTF-8 rune length, equalFold, index / lastIndex / count, containsAny / indexAny
    std.debug.print("   length(\"你好🚀!\"): {d} runes ({d} bytes)\n", .{ strings.length("你好🚀!"), "你好🚀!".len });
    std.debug.print("   equalFold(\"CAFÉ\", \"café\"): {any}\n", .{strings.equalFold("CAFÉ", "café")});
    std.debug.print("   index/lastIndex/count(\"banana\", \"an\"): {?d}/{?d}/{d}\n", .{
        strings.index("banana", "an"),
        strings.lastIndex("banana", "an"),
        strings.count("banana", "an"),
    });
    std.debug.print("   containsAny(\"你好世界\", \"界x\"): {any}, indexAny/lastIndexAny: {?d}/{?d}\n", .{
        strings.containsAny("你好世界", "界x"),
        strings.indexAny("你好世界", "好世"),
        strings.lastIndexAny("你好世界", "好世"),
    });
    std.debug.print("   trimLeft/trimRight(\"中中hello文\", \"中文\"): \"{s}\" / \"{s}\"\n", .{
        strings.trimLeft("中中hello文", "中文"),
        strings.trimRight("中中hello文", "中文"),
    });

    // Zero-allocation line iterator
    var line_it = strings.lines("line1\r\nline2\nline3\n");
    std.debug.print("   lines: [ ", .{});
    var line_idx: usize = 0;
    while (line_it.next()) |line| : (line_idx += 1) {
        if (line_idx > 0) std.debug.print(", ", .{});
        std.debug.print("\"{s}\"", .{line});
    }
    std.debug.print(" ]\n", .{});

    // Zero-allocation UTF-8 rune iterator (Go's `for i, r := range s`)
    var rune_it = strings.runes("A你🚀");
    std.debug.print("   runes(\"A你🚀\"): [ ", .{});
    var r_idx: usize = 0;
    while (rune_it.next()) |item| : (r_idx += 1) {
        if (r_idx > 0) std.debug.print(", ", .{});
        std.debug.print("@{d}:'{s}'(U+{X})", .{ item.index, item.slice, item.rune });
    }
    std.debug.print(" ]\n", .{});

    // Split & splitN
    const csv_fields = "name,email,role,created_at";
    const parts = try strings.split(gpa, csv_fields, ",");
    defer strings.freeSplit(gpa, parts);

    std.debug.print("   Split(\"{s}\", \",\"): [ ", .{csv_fields});
    for (parts, 0..) |part, i| {
        if (i > 0) std.debug.print(", ", .{});
        std.debug.print("\"{s}\"", .{part});
    }
    std.debug.print(" ]\n", .{});

    const head_tail = try strings.splitN(gpa, "a:b:c:d", ":", 2);
    defer strings.freeSplit(gpa, head_tail);
    std.debug.print("   splitN(\"a:b:c:d\", \":\", 2): [ \"{s}\", \"{s}\" ]\n", .{ head_tail[0], head_tail[1] });

    // replace (limited) & clone
    const replaced = try strings.replace(gpa, "oink oink oink", "k", "ky", 2);
    defer gpa.free(replaced);
    const cloned = try strings.clone(gpa, replaced);
    defer gpa.free(cloned);
    std.debug.print("   replace(n=2) & clone: \"{s}\"\n", .{cloned});

    // Predicate helpers: indexFunc / trimFunc / fieldsFunc / map
    const isDigit = struct {
        fn check(r: u21) bool {
            return r >= '0' and r <= '9';
        }
    }.check;
    std.debug.print("   indexFunc/lastIndexFunc(\"abc123def\", isDigit): {?d}/{?d}\n", .{
        strings.indexFunc("abc123def", isDigit),
        strings.lastIndexFunc("abc123def", isDigit),
    });
    std.debug.print("   trimFunc(\"123abc456\", isDigit): \"{s}\"\n", .{strings.trimFunc("123abc456", isDigit)});
    const tokens = try strings.fieldsFunc(gpa, "foo1bar23baz", isDigit);
    defer strings.freeSplit(gpa, tokens);
    std.debug.print("   fieldsFunc(\"foo1bar23baz\", isDigit): [ \"{s}\", \"{s}\", \"{s}\" ]\n", .{
        tokens[0],
        tokens[1],
        tokens[2],
    });
    const dropDigits = struct {
        fn f(r: u21) ?u21 {
            return if (r >= '0' and r <= '9') null else r;
        }
    }.f;
    const mapped = try strings.map(gpa, dropDigits, "v1a2b3");
    defer gpa.free(mapped);
    std.debug.print("   map(dropDigits, \"v1a2b3\"): \"{s}\"\n", .{mapped});

    // Single-pass multi-pair Replacer (replace & streaming writeString)
    const html_replacer = strings.Replacer.init(&.{
        .{ .old = "&", .new = "&amp;" },
        .{ .old = "<", .new = "&lt;" },
        .{ .old = ">", .new = "&gt;" },
    });
    const escaped = try html_replacer.replace(gpa, "<b>a & b</b>");
    defer gpa.free(escaped);
    std.debug.print("   Replacer.replace: \"{s}\"\n", .{escaped});

    // Contains & HasPrefix
    std.debug.print("   strings.contains(\"stdgo\", \"go\"): {any}\n", .{strings.contains("stdgo", "go")});
    std.debug.print("   bytes.hasPrefix(\"0xDEADBEEF\", \"0x\"): {any}\n", .{bytes.hasPrefix("0xDEADBEEF", "0x")});

    std.debug.print("\n=== bytes & strings demo completed successfully! ===\n", .{});
}
