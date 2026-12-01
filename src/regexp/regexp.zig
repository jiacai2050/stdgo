const std = @import("std");
const prog_mod = @import("prog.zig");
const compile_mod = @import("compile.zig");
const exec_mod = @import("exec.zig");
const bytes = @import("../bytes.zig");
const utf8 = @import("../unicode/utf8.zig");
const Allocator = std.mem.Allocator;

pub const Error = compile_mod.Error;

pub const Regexp = struct {
    allocator: Allocator,
    prog: prog_mod.Prog,
    use_longest: bool = false,

    pub fn compile(allocator: Allocator, expr: []const u8) (Error || Allocator.Error)!Regexp {
        const prog = try compile_mod.Compiler.compile(allocator, expr);
        return .{
            .allocator = allocator,
            .prog = prog,
        };
    }

    pub fn compilePosix(allocator: Allocator, expr: []const u8) (Error || Allocator.Error)!Regexp {
        var re = try compile(allocator, expr);
        re.use_longest = true;
        return re;
    }

    pub fn mustCompile(allocator: Allocator, expr: []const u8) Regexp {
        return compile(allocator, expr) catch |err| {
            std.debug.panic(
                "regexp.mustCompile: invalid pattern '{s}', error: {any}",
                .{ expr, err },
            );
        };
    }

    pub fn deinit(self: *Regexp) void {
        self.prog.deinit();
    }

    /// Returns the source text used to compile the regular expression.
    pub fn string(self: *const Regexp) []const u8 {
        return self.prog.pattern;
    }

    /// Makes future searches prefer the leftmost-longest match (POSIX semantics).
    pub fn longest(self: *Regexp) void {
        self.use_longest = true;
    }

    /// Returns the number of parenthesized subexpressions in this Regexp.
    pub fn numSubexp(self: *const Regexp) usize {
        return if (self.prog.num_caps >= 2) (self.prog.num_caps / 2) - 1 else 0;
    }

    /// Returns the names of the parenthesized subexpressions in this Regexp.
    /// Index 0 is `null` (the whole expression); unnamed groups are `null`.
    pub fn subexpNames(self: *const Regexp) []const ?[]const u8 {
        return self.prog.subexp_names;
    }

    /// Reports whether the byte slice `b` contains any match of the regular expression.
    pub fn match(self: *const Regexp, b: []const u8) bool {
        return self.findIndex(b) != null;
    }

    /// Reports whether the string `s` contains any match of the regular expression.
    pub fn matchString(self: *const Regexp, s: []const u8) bool {
        return self.match(s);
    }

    /// Returns a slice holding the text of the leftmost match in `b`, or `null`.
    pub fn find(self: *const Regexp, b: []const u8) ?[]const u8 {
        const idx = self.findIndex(b) orelse return null;
        return b[idx[0]..idx[1]];
    }

    /// Returns a slice holding the text of the leftmost match in `s`, or `null`.
    pub fn findString(self: *const Regexp, s: []const u8) ?[]const u8 {
        return self.find(s);
    }

    /// Returns a two-element array `[start, end]` of the leftmost match in `b`, or `null`.
    /// Note: allocation failure (OOM) during VM execution is treated as no match (`null`) to
    /// preserve Go-compatible non-throwing signatures.
    pub fn findIndex(self: *const Regexp, b: []const u8) ?[2]usize {
        const vm = exec_mod.VM.init(self.allocator, &self.prog);
        if (vm.findAt(b, 0, self.use_longest, null) catch null) |res| {
            return .{ res.start, res.end };
        }
        return null;
    }

    /// Returns a two-element array `[start, end]` of the leftmost match in `s`, or `null`.
    pub fn findStringIndex(self: *const Regexp, s: []const u8) ?[2]usize {
        return self.findIndex(s);
    }

    /// Returns slices of `b` holding the leftmost match and its submatches, or `null`.
    /// Caller owns the outer slice and must free it with `allocator.free`.
    pub fn findSubmatch(
        self: *const Regexp,
        allocator: Allocator,
        b: []const u8,
    ) Allocator.Error!?[]?[]const u8 {
        const idxs = (try self.findSubmatchIndex(allocator, b)) orelse return null;
        defer allocator.free(idxs);

        const n_groups = self.prog.num_caps / 2;
        const out = try allocator.alloc(?[]const u8, n_groups);
        for (0..n_groups) |g| {
            if (idxs[g * 2]) |s_idx| {
                if (idxs[g * 2 + 1]) |e_idx| {
                    out[g] = b[s_idx..e_idx];
                    continue;
                }
            }
            out[g] = null;
        }
        return out;
    }

    /// Returns slices of `s` holding the leftmost match and its submatches, or `null`.
    /// Caller owns the outer slice and must free it with `allocator.free`.
    pub fn findStringSubmatch(
        self: *const Regexp,
        allocator: Allocator,
        s: []const u8,
    ) Allocator.Error!?[]?[]const u8 {
        return self.findSubmatch(allocator, s);
    }

    /// Returns index pairs `[start0, end0, start1, end1, ...]` for the leftmost match and submatches.
    /// Unmatched subexpressions have `null` indices. Caller must free the returned slice.
    pub fn findSubmatchIndex(
        self: *const Regexp,
        allocator: Allocator,
        b: []const u8,
    ) Allocator.Error!?[]?usize {
        const caps = try allocator.alloc(?usize, self.prog.num_caps);
        errdefer allocator.free(caps);

        const vm = exec_mod.VM.init(self.allocator, &self.prog);
        if ((try vm.findAt(b, 0, self.use_longest, caps)) == null) {
            allocator.free(caps);
            return null;
        }
        return caps;
    }

    /// Returns index pairs for the leftmost match and submatches in `s`.
    pub fn findStringSubmatchIndex(
        self: *const Regexp,
        allocator: Allocator,
        s: []const u8,
    ) Allocator.Error!?[]?usize {
        return self.findSubmatchIndex(allocator, s);
    }

    /// Returns all successive matches of the expression in `s` (at most `n` if non-null).
    /// Caller owns the outer slice and must free it with `allocator.free`.
    pub fn findAllString(
        self: *const Regexp,
        allocator: Allocator,
        s: []const u8,
        n: ?usize,
    ) Allocator.Error![][]const u8 {
        const idxs = try self.findAllStringIndex(allocator, s, n);
        defer allocator.free(idxs);

        const out = try allocator.alloc([]const u8, idxs.len);
        for (idxs, 0..) |pair, i| {
            out[i] = s[pair[0]..pair[1]];
        }
        return out;
    }

    /// Returns all successive match index pairs `[start, end]` in `s` (at most `n` if non-null).
    /// Caller owns the returned slice and must free it with `allocator.free`.
    pub fn findAllStringIndex(
        self: *const Regexp,
        allocator: Allocator,
        s: []const u8,
        n: ?usize,
    ) Allocator.Error![][2]usize {
        var list = std.ArrayList([2]usize).empty;
        errdefer list.deinit(allocator);

        if (n) |limit| {
            if (limit == 0) return list.toOwnedSlice(allocator);
        }

        const vm = exec_mod.VM.init(self.allocator, &self.prog);
        var cursor: usize = 0;
        var prev_match_end: ?usize = null;

        while (cursor <= s.len) {
            if (n) |limit| {
                if (list.items.len >= limit) break;
            }
            const res = (try vm.findAt(s, cursor, self.use_longest, null)) orelse break;
            // Go rule: ignore an empty match at the exact end of a previous non-empty match.
            if (res.start == res.end and prev_match_end != null and res.start == prev_match_end.?) {
                if (cursor >= s.len) break;
                cursor += utf8.decodeRune(s[cursor..]).size;
                continue;
            }

            try list.append(allocator, .{ res.start, res.end });
            prev_match_end = res.end;
            if (res.end == res.start) {
                if (res.end >= s.len) break;
                cursor = res.end + utf8.decodeRune(s[res.end..]).size;
            } else {
                cursor = res.end;
            }
        }

        return list.toOwnedSlice(allocator);
    }

    /// Returns all successive submatch slices in `s` (at most `n` if non-null).
    /// Caller must free each inner slice and the outer slice with `freeAllSubmatches`.
    pub fn findAllStringSubmatch(
        self: *const Regexp,
        allocator: Allocator,
        s: []const u8,
        n: ?usize,
    ) Allocator.Error![][]?[]const u8 {
        var list = std.ArrayList([]?[]const u8).empty;
        errdefer {
            for (list.items) |sub| allocator.free(sub);
            list.deinit(allocator);
        }

        if (n) |limit| {
            if (limit == 0) return list.toOwnedSlice(allocator);
        }

        const vm = exec_mod.VM.init(self.allocator, &self.prog);
        const caps = try allocator.alloc(?usize, self.prog.num_caps);
        defer allocator.free(caps);

        const n_groups = self.prog.num_caps / 2;
        var cursor: usize = 0;
        var prev_match_end: ?usize = null;

        while (cursor <= s.len) {
            if (n) |limit| {
                if (list.items.len >= limit) break;
            }
            const res = (try vm.findAt(s, cursor, self.use_longest, caps)) orelse break;
            if (res.start == res.end and prev_match_end != null and res.start == prev_match_end.?) {
                if (cursor >= s.len) break;
                cursor += utf8.decodeRune(s[cursor..]).size;
                continue;
            }

            const sub = try allocator.alloc(?[]const u8, n_groups);
            for (0..n_groups) |g| {
                if (caps[g * 2]) |s_idx| {
                    if (caps[g * 2 + 1]) |e_idx| {
                        sub[g] = s[s_idx..e_idx];
                        continue;
                    }
                }
                sub[g] = null;
            }
            try list.append(allocator, sub);
            prev_match_end = res.end;
            if (res.end == res.start) {
                if (res.end >= s.len) break;
                cursor = res.end + utf8.decodeRune(s[res.end..]).size;
            } else {
                cursor = res.end;
            }
        }

        return list.toOwnedSlice(allocator);
    }

    pub fn freeAllSubmatches(allocator: Allocator, matches: [][]?[]const u8) void {
        for (matches) |sub| allocator.free(sub);
        allocator.free(matches);
    }

    /// Replaces all matches in `src` with `repl`, expanding `$1`, `${name}`, `$0`, and `$$`.
    pub fn replaceAllString(
        self: *const Regexp,
        allocator: Allocator,
        src: []const u8,
        repl: []const u8,
    ) Allocator.Error![]u8 {
        return self.replaceAllInternal(allocator, src, repl, true);
    }

    /// Replaces all matches in `src` with literal `repl` (no `$` expansion).
    pub fn replaceAllLiteralString(
        self: *const Regexp,
        allocator: Allocator,
        src: []const u8,
        repl: []const u8,
    ) Allocator.Error![]u8 {
        return self.replaceAllInternal(allocator, src, repl, false);
    }

    fn replaceAllInternal(
        self: *const Regexp,
        allocator: Allocator,
        src: []const u8,
        repl: []const u8,
        expand_template: bool,
    ) Allocator.Error![]u8 {
        var buf = bytes.Buffer.init(allocator);
        defer buf.deinit();

        const caps: []?usize = if (expand_template)
            try allocator.alloc(?usize, self.prog.num_caps)
        else
            &.{};
        defer if (expand_template) allocator.free(caps);

        const vm = exec_mod.VM.init(self.allocator, &self.prog);
        var cursor: usize = 0;
        var prev_match_end: ?usize = null;

        while (cursor <= src.len) {
            const cap_slice: ?[]?usize = if (expand_template) caps else null;
            if (try vm.findAt(src, cursor, self.use_longest, cap_slice)) |res| {
                if (res.start == res.end and prev_match_end != null and res.start == prev_match_end.?) {
                    if (cursor >= src.len) break;
                    const step = utf8.decodeRune(src[cursor..]).size;
                    _ = try buf.write(src[cursor .. cursor + step]);
                    cursor += step;
                    continue;
                }

                _ = try buf.write(src[cursor..res.start]);
                if (expand_template) {
                    try self.expand(&buf, repl, src, caps);
                } else {
                    _ = try buf.write(repl);
                }
                prev_match_end = res.end;

                if (res.end == res.start) {
                    if (res.end < src.len) {
                        const step = utf8.decodeRune(src[res.end..]).size;
                        _ = try buf.write(src[res.end .. res.end + step]);
                        cursor = res.end + step;
                    } else {
                        break;
                    }
                } else {
                    cursor = res.end;
                }
            } else {
                _ = try buf.write(src[cursor..]);
                break;
            }
        }

        return buf.toOwnedSlice();
    }

    fn expand(
        self: *const Regexp,
        buf: *bytes.Buffer,
        template: []const u8,
        src: []const u8,
        caps: []const ?usize,
    ) Allocator.Error!void {
        var i: usize = 0;
        while (i < template.len) {
            const dollar = std.mem.indexOfScalarPos(u8, template, i, '$') orelse {
                _ = try buf.write(template[i..]);
                break;
            };
            if (dollar > i) {
                _ = try buf.write(template[i..dollar]);
            }
            if (dollar + 1 >= template.len) {
                try buf.writeByte('$');
                break;
            }
            const next = template[dollar + 1];
            if (next == '$') {
                try buf.writeByte('$');
                i = dollar + 2;
                continue;
            }

            if (next == '{') {
                if (std.mem.indexOfScalarPos(u8, template, dollar + 2, '}')) |close_idx| {
                    const name = template[dollar + 2 .. close_idx];
                    if (self.lookupCapture(name, src, caps)) |val| {
                        _ = try buf.write(val);
                    }
                    i = close_idx + 1;
                    continue;
                }
                try buf.writeByte('$');
                i = dollar + 1;
                continue;
            }

            var end = dollar + 1;
            if (next >= '0' and next <= '9') {
                while (end < template.len and template[end] >= '0' and template[end] <= '9') {
                    end += 1;
                }
            } else if (isIdentChar(next)) {
                while (end < template.len and isIdentChar(template[end])) {
                    end += 1;
                }
            } else {
                try buf.writeByte('$');
                i = dollar + 1;
                continue;
            }

            const ref = template[dollar + 1 .. end];
            if (self.lookupCapture(ref, src, caps)) |val| {
                _ = try buf.write(val);
            }
            i = end;
        }
    }

    fn lookupCapture(
        self: *const Regexp,
        name: []const u8,
        src: []const u8,
        caps: []const ?usize,
    ) ?[]const u8 {
        if (name.len == 0) return null;
        if (name[0] >= '0' and name[0] <= '9') {
            const idx = std.fmt.parseInt(usize, name, 10) catch return null;
            if (idx * 2 + 1 >= caps.len) return null;
            const s_idx = caps[idx * 2] orelse return null;
            const e_idx = caps[idx * 2 + 1] orelse return null;
            return src[s_idx..e_idx];
        }
        for (self.prog.subexp_names, 0..) |maybe_name, idx| {
            if (maybe_name) |n| {
                if (std.mem.eql(u8, n, name)) {
                    if (idx * 2 + 1 >= caps.len) return null;
                    const s_idx = caps[idx * 2] orelse return null;
                    const e_idx = caps[idx * 2 + 1] orelse return null;
                    return src[s_idx..e_idx];
                }
            }
        }
        return null;
    }

    /// Replaces all matches in `src` using `repl_fn(match_slice)`.
    pub fn replaceAllStringFunc(
        self: *const Regexp,
        allocator: Allocator,
        src: []const u8,
        repl_fn: *const fn ([]const u8) []const u8,
    ) Allocator.Error![]u8 {
        var buf = bytes.Buffer.init(allocator);
        defer buf.deinit();

        const vm = exec_mod.VM.init(self.allocator, &self.prog);
        var cursor: usize = 0;
        var prev_match_end: ?usize = null;

        while (cursor <= src.len) {
            if (try vm.findAt(src, cursor, self.use_longest, null)) |res| {
                if (res.start == res.end and prev_match_end != null and res.start == prev_match_end.?) {
                    if (cursor >= src.len) break;
                    const step = utf8.decodeRune(src[cursor..]).size;
                    _ = try buf.write(src[cursor .. cursor + step]);
                    cursor += step;
                    continue;
                }

                _ = try buf.write(src[cursor..res.start]);
                _ = try buf.write(repl_fn(src[res.start..res.end]));
                prev_match_end = res.end;

                if (res.end == res.start) {
                    if (res.end < src.len) {
                        const step = utf8.decodeRune(src[res.end..]).size;
                        _ = try buf.write(src[res.end .. res.end + step]);
                        cursor = res.end + step;
                    } else {
                        break;
                    }
                } else {
                    cursor = res.end;
                }
            } else {
                _ = try buf.write(src[cursor..]);
                break;
            }
        }

        return buf.toOwnedSlice();
    }

    /// Slices `s` into substrings separated by the expression (at most `n` substrings if non-null).
    /// Caller owns the returned slice and must free it with `allocator.free`.
    pub fn split(
        self: *const Regexp,
        allocator: Allocator,
        s: []const u8,
        n: ?usize,
    ) Allocator.Error![][]const u8 {
        var list = std.ArrayList([]const u8).empty;
        errdefer list.deinit(allocator);

        if (n) |limit| {
            if (limit == 0) return list.toOwnedSlice(allocator);
        }
        if (self.prog.pattern.len > 0 and s.len == 0) {
            try list.append(allocator, "");
            return list.toOwnedSlice(allocator);
        }

        const matches = try self.findAllStringIndex(allocator, s, n);
        defer allocator.free(matches);

        var beg: usize = 0;
        var end: usize = 0;
        for (matches) |m| {
            if (n) |limit| {
                if (list.items.len + 1 >= limit) break;
            }
            end = m[0];
            if (m[1] != 0) {
                try list.append(allocator, s[beg..end]);
            }
            beg = m[1];
        }
        if (end != s.len) {
            try list.append(allocator, s[beg..]);
        }
        return list.toOwnedSlice(allocator);
    }
};

fn isIdentChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or
        (c >= 'A' and c <= 'Z') or
        (c >= '0' and c <= '9') or
        c == '_';
}

/// Escapes all regular expression metacharacters in `s`.
/// Caller owns the returned slice and must free it with `allocator.free`.
pub fn quoteMeta(allocator: Allocator, s: []const u8) Allocator.Error![]u8 {
    var buf = bytes.Buffer.init(allocator);
    defer buf.deinit();

    for (s) |c| {
        switch (c) {
            '\\', '.', '+', '*', '?', '(', ')', '|', '[', ']', '{', '}', '^', '$' => {
                try buf.writeByte('\\');
                try buf.writeByte(c);
            },
            else => try buf.writeByte(c),
        }
    }
    return buf.toOwnedSlice();
}

/// One-shot helper that compiles `pattern` and checks whether `b` matches.
pub fn matchBytes(allocator: Allocator, pattern: []const u8, b: []const u8) (Error || Allocator.Error)!bool {
    var re = try Regexp.compile(allocator, pattern);
    defer re.deinit();
    return re.match(b);
}

/// One-shot helper that compiles `pattern` and checks whether `s` matches.
pub fn matchString(allocator: Allocator, pattern: []const u8, s: []const u8) (Error || Allocator.Error)!bool {
    return matchBytes(allocator, pattern, s);
}

test "regexp basic literal, wildcard, character class and alternation" {
    const testing = std.testing;

    var re1 = try Regexp.compile(testing.allocator, "a(b|c)+d");
    defer re1.deinit();

    try testing.expect(re1.matchString("abd"));
    try testing.expect(re1.matchString("acd"));
    try testing.expect(re1.matchString("abbbcd"));
    try testing.expect(!re1.matchString("ad"));
    try testing.expect(!re1.matchString("xyz"));

    try testing.expectEqualStrings("abbcd", re1.findString("xx abbcd yy").?);

    var re2 = try Regexp.compile(testing.allocator, "[0-9]+");
    defer re2.deinit();
    try testing.expect(re2.matchString("12345"));
    try testing.expectEqualStrings("456", re2.findString("order: 456 item").?);

    const replaced = try re2.replaceAllString(testing.allocator, "item 1 costs 99 dollars", "###");
    defer testing.allocator.free(replaced);
    try testing.expectEqualStrings("item ### costs ### dollars", replaced);
}

test "regexp anchors, optional quantifier, mustCompile" {
    const testing = std.testing;

    var re_anchored = try Regexp.compile(testing.allocator, "^[a-z]+$");
    defer re_anchored.deinit();
    try testing.expect(re_anchored.matchString("hello"));
    try testing.expect(!re_anchored.matchString("hello world"));
    try testing.expect(!re_anchored.matchString("123hello"));

    var re_http = try Regexp.compile(testing.allocator, "https?://");
    defer re_http.deinit();
    try testing.expect(re_http.matchString("http://"));
    try testing.expect(re_http.matchString("https://"));
    try testing.expect(!re_http.matchString("httpp://"));

    var re_mc = Regexp.mustCompile(testing.allocator, "\\w+@\\w+");
    defer re_mc.deinit();
    try testing.expect(re_mc.matchString("user@domain"));

    var re_start = try Regexp.compile(testing.allocator, "^a");
    defer re_start.deinit();
    const rep_anchor = try re_start.replaceAllString(testing.allocator, "aaa", "X");
    defer testing.allocator.free(rep_anchor);
    try testing.expectEqualStrings("Xaa", rep_anchor);

    var re_star = try Regexp.compile(testing.allocator, "a*b");
    defer re_star.deinit();
    try testing.expectEqualStrings("aaab", re_star.findString("xxaaabyy").?);
    try testing.expectEqualStrings("b", re_star.findString("b").?);
}

test "regexp character class escapes, range validation, and control escapes" {
    const testing = std.testing;

    var re_url = try Regexp.compile(testing.allocator, "https?://[^\\s]+");
    defer re_url.deinit();
    try testing.expectEqualStrings(
        "https://github.com/jiacai2050/stdgo",
        re_url.findString("Repo: https://github.com/jiacai2050/stdgo ok").?,
    );

    var re_digits = try Regexp.compile(testing.allocator, "[\\d]+");
    defer re_digits.deinit();
    try testing.expectEqualStrings("42", re_digits.findString("abc42xyz").?);

    var re_bracket = try Regexp.compile(testing.allocator, "[\\]]+");
    defer re_bracket.deinit();
    try testing.expectEqualStrings("]]", re_bracket.findString("a]]b").?);

    var re_leading_rbracket = try Regexp.compile(testing.allocator, "[]a]+");
    defer re_leading_rbracket.deinit();
    try testing.expectEqualStrings("]a]", re_leading_rbracket.findString("x]a]y").?);

    var re_ctrl = try Regexp.compile(testing.allocator, "a\\nb\\tc\\rd");
    defer re_ctrl.deinit();
    try testing.expect(re_ctrl.matchString("a\nb\tc\rd"));
    try testing.expect(!re_ctrl.matchString("anbtcrd"));

    try testing.expectError(Error.BadPattern, Regexp.compile(testing.allocator, "[z-a]"));
}

test "regexp rejects bare and chained quantifiers" {
    const testing = std.testing;

    try testing.expectError(Error.BadPattern, Regexp.compile(testing.allocator, "*abc"));
    try testing.expectError(Error.BadPattern, Regexp.compile(testing.allocator, "+abc"));
    try testing.expectError(Error.BadPattern, Regexp.compile(testing.allocator, "?abc"));
    try testing.expectError(Error.BadPattern, Regexp.compile(testing.allocator, "a**"));
    try testing.expectError(Error.BadPattern, Regexp.compile(testing.allocator, "a{2}{3}"));
}

test "regexp PikeVM leftmost-first, longest, deep nesting, and linear-time scan" {
    const testing = std.testing;

    var re_alt = try Regexp.compile(testing.allocator, "a|ab");
    defer re_alt.deinit();
    try testing.expectEqualStrings("a", re_alt.findString("ab").?);

    var re_posix = try Regexp.compilePosix(testing.allocator, "a|ab");
    defer re_posix.deinit();
    try testing.expectEqualStrings("ab", re_posix.findString("ab").?);

    var deep_pat = std.ArrayList(u8).empty;
    defer deep_pat.deinit(testing.allocator);
    try deep_pat.appendNTimes(testing.allocator, '(', 80);
    try deep_pat.appendSlice(testing.allocator, "ok");
    try deep_pat.appendNTimes(testing.allocator, ')', 80);

    var re_deep = try Regexp.compile(testing.allocator, deep_pat.items);
    defer re_deep.deinit();
    try testing.expectEqualStrings("ok", re_deep.findString("xxokyy").?);

    const long_a = try testing.allocator.alloc(u8, 50_000);
    defer testing.allocator.free(long_a);
    @memset(long_a, 'a');

    var re_ab = try Regexp.compile(testing.allocator, "a+b");
    defer re_ab.deinit();
    try testing.expect(re_ab.findString(long_a) == null);
}

test "regexp counted repetitions {m}, {m,}, {m,n}" {
    const testing = std.testing;

    var re_phone = try Regexp.compile(testing.allocator, "\\d{3}-\\d{4}");
    defer re_phone.deinit();
    try testing.expectEqualStrings("555-0199", re_phone.findString("Alice 555-0199").?);

    var re_min = try Regexp.compile(testing.allocator, "^[a-z]{2,}$");
    defer re_min.deinit();
    try testing.expect(!re_min.matchString("a"));
    try testing.expect(re_min.matchString("ab"));
    try testing.expect(re_min.matchString("abcd"));

    var re_range = try Regexp.compile(testing.allocator, "^a{1,3}$");
    defer re_range.deinit();
    try testing.expect(!re_range.matchString(""));
    try testing.expect(re_range.matchString("a"));
    try testing.expect(re_range.matchString("aaa"));
    try testing.expect(!re_range.matchString("aaaa"));

    var re_zero = try Regexp.compile(testing.allocator, "^a{0}b$");
    defer re_zero.deinit();
    try testing.expect(re_zero.matchString("b"));
    try testing.expect(!re_zero.matchString("ab"));

    try testing.expectError(Error.BadPattern, Regexp.compile(testing.allocator, "a{3,1}"));
    try testing.expectError(Error.BadPattern, Regexp.compile(testing.allocator, "a{1001}"));
}

test "regexp UTF-8 rune matching, unicode properties, and POSIX classes" {
    const testing = std.testing;

    var re_dot = try Regexp.compile(testing.allocator, "^.$");
    defer re_dot.deinit();
    try testing.expect(re_dot.matchString("你"));
    try testing.expect(!re_dot.matchString("你好"));

    var re_opt = try Regexp.compile(testing.allocator, "^你?$");
    defer re_opt.deinit();
    try testing.expect(re_opt.matchString(""));
    try testing.expect(re_opt.matchString("你"));

    var re_han = try Regexp.compile(testing.allocator, "\\p{Han}+");
    defer re_han.deinit();
    try testing.expectEqualStrings("世界", re_han.findString("hello 世界 123").?);

    var re_posix_cls = try Regexp.compile(testing.allocator, "[[:alpha:]]+[[:digit:]]+");
    defer re_posix_cls.deinit();
    try testing.expectEqualStrings("abc42", re_posix_cls.findString("!!abc42??").?);

    var re_hex = try Regexp.compile(testing.allocator, "\\x41\\x{4e2d}");
    defer re_hex.deinit();
    try testing.expect(re_hex.matchString("A中"));
}

test "regexp lazy quantifiers, flags, word boundaries, and negated shorthands" {
    const testing = std.testing;

    var re_lazy = try Regexp.compile(testing.allocator, "a+?b");
    defer re_lazy.deinit();
    try testing.expectEqualStrings("ab", re_lazy.findString("ab ab").?);

    var re_tag = try Regexp.compile(testing.allocator, "<.*?>");
    defer re_tag.deinit();
    try testing.expectEqualStrings("<a>", re_tag.findString("<a>b</a>").?);

    var re_ci = try Regexp.compile(testing.allocator, "(?i)hello");
    defer re_ci.deinit();
    try testing.expect(re_ci.matchString("HeLLo"));

    var re_ml = try Regexp.compile(testing.allocator, "(?m)^bar$");
    defer re_ml.deinit();
    try testing.expect(re_ml.matchString("foo\nbar\nbaz"));

    var re_dotall = try Regexp.compile(testing.allocator, "(?s)a.b");
    defer re_dotall.deinit();
    try testing.expect(re_dotall.matchString("a\nb"));

    var re_ungreedy = try Regexp.compile(testing.allocator, "(?U)a+");
    defer re_ungreedy.deinit();
    try testing.expectEqualStrings("a", re_ungreedy.findString("aab").?);

    var re_wb = try Regexp.compile(testing.allocator, "\\bcat\\b");
    defer re_wb.deinit();
    try testing.expect(re_wb.matchString("the cat sat"));
    try testing.expect(!re_wb.matchString("caterpillar"));

    var re_neg = try Regexp.compile(testing.allocator, "\\D+");
    defer re_neg.deinit();
    try testing.expectEqualStrings("abc", re_neg.findString("123abc456").?);
}

test "regexp captures, named groups, expand, findAll, split, quoteMeta" {
    const testing = std.testing;

    var re = try Regexp.compile(testing.allocator, "(?P<user>\\w+)@(?:example|stdgo)\\.(\\w+)");
    defer re.deinit();

    try testing.expectEqual(@as(usize, 2), re.numSubexp());
    try testing.expectEqualStrings("user", re.subexpNames()[1].?);
    try testing.expect(re.subexpNames()[2] == null);
    try testing.expectEqualStrings("(?P<user>\\w+)@(?:example|stdgo)\\.(\\w+)", re.string());

    const sub = (try re.findStringSubmatch(testing.allocator, "mail: alice@stdgo.dev")).?;
    defer testing.allocator.free(sub);
    try testing.expectEqualStrings("alice@stdgo.dev", sub[0].?);
    try testing.expectEqualStrings("alice", sub[1].?);
    try testing.expectEqualStrings("dev", sub[2].?);

    const expanded = try re.replaceAllString(testing.allocator, "alice@stdgo.dev", "${user}.$2 $$");
    defer testing.allocator.free(expanded);
    try testing.expectEqualStrings("alice.dev $", expanded);

    const lit = try re.replaceAllLiteralString(testing.allocator, "alice@stdgo.dev", "$1");
    defer testing.allocator.free(lit);
    try testing.expectEqualStrings("$1", lit);

    var re_sep = try Regexp.compile(testing.allocator, ",\\s*");
    defer re_sep.deinit();
    const parts = try re_sep.split(testing.allocator, "a, b,  c", null);
    defer testing.allocator.free(parts);
    try testing.expectEqual(@as(usize, 3), parts.len);
    try testing.expectEqualStrings("a", parts[0]);
    try testing.expectEqualStrings("b", parts[1]);
    try testing.expectEqualStrings("c", parts[2]);

    const all = try re_sep.findAllString(testing.allocator, "a, b,  c", null);
    defer testing.allocator.free(all);
    try testing.expectEqual(@as(usize, 2), all.len);

    const fn_rep = try re_sep.replaceAllStringFunc(testing.allocator, "a, b,c", struct {
        fn f(_: []const u8) []const u8 {
            return "|";
        }
    }.f);
    defer testing.allocator.free(fn_rep);
    try testing.expectEqualStrings("a|b|c", fn_rep);

    const q = try quoteMeta(testing.allocator, "a+b(c)?[d]");
    defer testing.allocator.free(q);
    try testing.expectEqualStrings("a\\+b\\(c\\)\\?\\[d\\]", q);

    try testing.expect(try matchString(testing.allocator, "^go\\d+$", "go127"));
}

test "regexp compile error paths and named-capture failure safety" {
    const testing = std.testing;

    // Named capture followed by parse error must not double-free or leak
    try testing.expectError(Error.UnmatchedParen, Regexp.compile(testing.allocator, "(?P<n>a"));
    try testing.expectError(Error.BadPattern, Regexp.compile(testing.allocator, "(?P<n>a{3,1})"));
    try testing.expectError(Error.BadPattern, Regexp.compile(testing.allocator, "(?P<>a)"));
    try testing.expectError(Error.BadPattern, Regexp.compile(testing.allocator, "(?P<n>a)(?P<m>[z-a])"));

    // Leading repetition without atom & chained quantifiers
    try testing.expectError(Error.BadPattern, Regexp.compile(testing.allocator, "{2}"));
    try testing.expectError(Error.BadPattern, Regexp.compile(testing.allocator, "a|{2}"));

    // Trailing backslash, unmatched brackets/parens, invalid flags & escapes
    try testing.expectError(Error.TrailingBackslash, Regexp.compile(testing.allocator, "\\"));
    try testing.expectError(Error.TrailingBackslash, Regexp.compile(testing.allocator, "[a\\"));
    try testing.expectError(Error.UnmatchedBracket, Regexp.compile(testing.allocator, "[abc"));
    try testing.expectError(Error.UnmatchedBracket, Regexp.compile(testing.allocator, "[^"));
    try testing.expectError(Error.BadPattern, Regexp.compile(testing.allocator, "(?z)a"));
    try testing.expectError(Error.BadPattern, Regexp.compile(testing.allocator, "(?--i)a"));
    try testing.expectError(Error.UnmatchedParen, Regexp.compile(testing.allocator, "(?i:abc"));
    try testing.expectError(Error.BadPattern, Regexp.compile(testing.allocator, "\\p{Unknown}"));
    try testing.expectError(Error.BadPattern, Regexp.compile(testing.allocator, "\\xZZ"));
    try testing.expectError(Error.BadPattern, Regexp.compile(testing.allocator, "\\x{110000}"));
}

test "regexp repeated captures keep last iteration and split matches Go empty-match rules" {
    const testing = std.testing;

    // (\d){2} on "12" -> group 1 is "2"
    var re_rep_cap = try Regexp.compile(testing.allocator, "(\\d){2}");
    defer re_rep_cap.deinit();
    const sub1 = (try re_rep_cap.findStringSubmatch(testing.allocator, "12")).?;
    defer testing.allocator.free(sub1);
    try testing.expectEqualStrings("12", sub1[0].?);
    try testing.expectEqualStrings("2", sub1[1].?);

    // (a){1,2} on "aa" -> group 1 indices [1, 2]
    var re_range_cap = try Regexp.compile(testing.allocator, "(a){1,2}");
    defer re_range_cap.deinit();
    const idx1 = (try re_range_cap.findStringSubmatchIndex(testing.allocator, "aa")).?;
    defer testing.allocator.free(idx1);
    try testing.expectEqual(@as(?usize, 1), idx1[2]);
    try testing.expectEqual(@as(?usize, 2), idx1[3]);

    // (a){2}(b) on "aab" -> group 1 = "a", group 2 = "b"
    var re_multi_cap = try Regexp.compile(testing.allocator, "(a){2}(b)");
    defer re_multi_cap.deinit();
    const sub2 = (try re_multi_cap.findStringSubmatch(testing.allocator, "aab")).?;
    defer testing.allocator.free(sub2);
    try testing.expectEqualStrings("a", sub2[1].?);
    try testing.expectEqualStrings("b", sub2[2].?);

    // x*.Split("abc", null) -> ["a", "b", "c"]
    var re_x = try Regexp.compile(testing.allocator, "x*");
    defer re_x.deinit();
    const sx = try re_x.split(testing.allocator, "abc", null);
    defer testing.allocator.free(sx);
    try testing.expectEqual(@as(usize, 3), sx.len);
    try testing.expectEqualStrings("a", sx[0]);
    try testing.expectEqualStrings("b", sx[1]);
    try testing.expectEqualStrings("c", sx[2]);

    // x*.Split("", null) -> [""]
    const sx_empty = try re_x.split(testing.allocator, "", null);
    defer testing.allocator.free(sx_empty);
    try testing.expectEqual(@as(usize, 1), sx_empty.len);
    try testing.expectEqualStrings("", sx_empty[0]);

    // a*.Split("abaabaccadaaae", 5) -> ["", "b", "b", "c", "cadaaae"]
    var re_a = try Regexp.compile(testing.allocator, "a*");
    defer re_a.deinit();
    const sa5 = try re_a.split(testing.allocator, "abaabaccadaaae", 5);
    defer testing.allocator.free(sa5);
    try testing.expectEqual(@as(usize, 5), sa5.len);
    try testing.expectEqualStrings("", sa5[0]);
    try testing.expectEqualStrings("b", sa5[1]);
    try testing.expectEqualStrings("b", sa5[2]);
    try testing.expectEqualStrings("c", sa5[3]);
    try testing.expectEqualStrings("cadaaae", sa5[4]);
}
