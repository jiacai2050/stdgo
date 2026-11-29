//! Package strings implements Go-style UTF-8-aware functions to manipulate `[]const u8` strings.
//!
//! ## Invalid UTF-8 Handling
//! Following Go's `strings` convention, `[]const u8` may hold arbitrary bytes and functions in
//! this package never panic or fail on invalid UTF-8:
//! - **Strict validation**: call `stdgo.unicode.utf8.validString(s)` upfront if invalid UTF-8 must be rejected.
//! - **Per-rune inspection**: when iterating with `runes(s)`, an invalid byte yields
//!   `item.rune == utf8.RuneError` (`U+FFFD`) with `item.slice.len == 1` (a valid literal `U+FFFD`
//!   has `item.slice.len == 3`).
//! - **Preservation vs. replacement**: `toLower` / `toUpper` preserve invalid bytes verbatim;
//!   `trim*` / `fields*` / `indexAny` / `indexFunc` / `map` decode invalid bytes as `utf8.RuneError`
//!   and advance by 1 byte.

const std = @import("std");
const bytes = @import("bytes.zig");
const unicode_letter = @import("unicode/letter.zig");
const utf8 = @import("unicode/utf8.zig");
const Allocator = std.mem.Allocator;

const builder_mod = @import("strings/builder.zig");
const reader_mod = @import("strings/reader.zig");

/// Growable string builder backed by an allocator.
pub const Builder = builder_mod.Builder;
/// Read-only `std.Io.Reader` over a byte slice.
pub const Reader = reader_mod.Reader;
/// A Unicode code point (`u21`), equivalent to Go's built-in `rune` type.
pub const Rune = utf8.Rune;

fn containsRune(cutset: []const u8, target: Rune) bool {
    if (target < utf8.RuneSelf) {
        return std.mem.indexOfScalar(u8, cutset, @intCast(target)) != null;
    }
    var i: usize = 0;
    while (i < cutset.len) {
        const d = utf8.decodeRune(cutset[i..]);
        if (d.rune == target) return true;
        i += d.size;
    }
    return false;
}

/// Result returned by `cut` when the separator is found.
pub const CutResult = struct {
    before: []const u8,
    after: []const u8,
};

/// Zero-allocation line iterator returned by `lines`.
/// Strips trailing `\n` or `\r\n` from each line.
pub const LineIterator = struct {
    rest: []const u8,

    /// Returns the next line (without its trailing `\n` or `\r\n`), or `null` when exhausted.
    pub fn next(self: *LineIterator) ?[]const u8 {
        if (self.rest.len == 0) return null;
        if (std.mem.indexOfScalar(u8, self.rest, '\n')) |nl| {
            var line = self.rest[0..nl];
            if (line.len > 0 and line[line.len - 1] == '\r') {
                line = line[0 .. line.len - 1];
            }
            self.rest = self.rest[nl + 1 ..];
            return line;
        }
        const line = self.rest;
        self.rest = self.rest[self.rest.len..];
        return line;
    }
};

/// Returns a zero-allocation iterator over lines in `s`, stripping `\n` and `\r\n`.
pub fn lines(s: []const u8) LineIterator {
    return .{ .rest = s };
}

/// A single UTF-8 rune yielded by `RuneIterator`.
pub const RuneItem = struct {
    /// Byte offset of this rune in the original string.
    index: usize,
    /// Decoded Unicode code point (`utf8.RuneError` for invalid UTF-8 bytes).
    rune: Rune,
    /// Raw UTF-8 byte slice for this rune in the original string.
    slice: []const u8,
};

/// Zero-allocation UTF-8 rune iterator returned by `runes` (equivalent to Go's `for i, r := range s`).
pub const RuneIterator = struct {
    src: []const u8,
    pos: usize = 0,

    /// Returns the next `RuneItem`, or `null` when exhausted.
    pub fn next(self: *RuneIterator) ?RuneItem {
        if (self.pos >= self.src.len) return null;
        const idx = self.pos;
        const d = utf8.decodeRune(self.src[idx..]);
        self.pos += d.size;
        return .{
            .index = idx,
            .rune = d.rune,
            .slice = self.src[idx .. idx + d.size],
        };
    }
};

/// Returns a zero-allocation iterator over UTF-8 runes in `s` (matching Go's `for i, r := range s`).
/// Invalid UTF-8 bytes yield `item.rune == utf8.RuneError` (`U+FFFD`) with `item.slice.len == 1`
/// (whereas a valid encoded `U+FFFD` has `item.slice.len == 3`). Check
/// `item.rune == utf8.RuneError and item.slice.len == 1` to detect decoding errors.
pub fn runes(s: []const u8) RuneIterator {
    return .{ .src = s };
}

/// Returns an independent heap-allocated copy of `s` (matching Go's `strings.Clone`).
pub fn clone(allocator: Allocator, s: []const u8) Allocator.Error![]u8 {
    return allocator.dupe(u8, s);
}

/// Returns the number of UTF-8 runes (Unicode code points) in `s` in O(N) time.
/// Each invalid UTF-8 byte is counted as 1 rune (`utf8.RuneError`). Call
/// `stdgo.unicode.utf8.validString(s)` first if strict UTF-8 validation is required.
/// Use `s.len` for the O(1) byte length.
pub fn length(s: []const u8) usize {
    return utf8.runeCountInString(s);
}

/// Reports whether `substr` is within `s`.
pub fn contains(s: []const u8, substr: []const u8) bool {
    return std.mem.indexOf(u8, s, substr) != null;
}

/// Reports whether any Unicode code points in `chars` are within `s`.
pub fn containsAny(s: []const u8, chars: []const u8) bool {
    return indexAny(s, chars) != null;
}

/// Returns the byte index of the first instance of `substr` in `s`, or `null` if not present.
pub fn index(s: []const u8, substr: []const u8) ?usize {
    return std.mem.indexOf(u8, s, substr);
}

/// Returns the byte index of the last instance of `substr` in `s`, or `null` if not present.
pub fn lastIndex(s: []const u8, substr: []const u8) ?usize {
    return std.mem.lastIndexOf(u8, s, substr);
}

/// Returns the byte index of the first instance of any Unicode code point from `chars` in `s`,
/// or `null` if no code point from `chars` is present in `s`.
pub fn indexAny(s: []const u8, chars: []const u8) ?usize {
    if (s.len == 0 or chars.len == 0) return null;
    var i: usize = 0;
    while (i < s.len) {
        const d = utf8.decodeRune(s[i..]);
        if (containsRune(chars, d.rune)) return i;
        i += d.size;
    }
    return null;
}

/// Returns the byte index of the last instance of any Unicode code point from `chars` in `s`,
/// or `null` if no code point from `chars` is present in `s`.
pub fn lastIndexAny(s: []const u8, chars: []const u8) ?usize {
    if (s.len == 0 or chars.len == 0) return null;
    var end: usize = s.len;
    while (end > 0) {
        const d = utf8.decodeLastRune(s[0..end]);
        end -= d.size;
        if (containsRune(chars, d.rune)) return end;
    }
    return null;
}

/// Returns the byte index into `s` of the first Unicode code point satisfying `f(r)`,
/// or `null` if none do.
pub fn indexFunc(s: []const u8, f: *const fn (Rune) bool) ?usize {
    var i: usize = 0;
    while (i < s.len) {
        const d = utf8.decodeRune(s[i..]);
        if (f(d.rune)) return i;
        i += d.size;
    }
    return null;
}

/// Returns the byte index into `s` of the last Unicode code point satisfying `f(r)`,
/// or `null` if none do.
pub fn lastIndexFunc(s: []const u8, f: *const fn (Rune) bool) ?usize {
    var end: usize = s.len;
    while (end > 0) {
        const d = utf8.decodeLastRune(s[0..end]);
        end -= d.size;
        if (f(d.rune)) return end;
    }
    return null;
}

/// Counts the number of non-overlapping instances of `substr` in `s`.
/// If `substr` is empty, returns `1 + runeCount(s)` (matching Go's `strings.Count`).
pub fn count(s: []const u8, substr: []const u8) usize {
    if (substr.len == 0) {
        return 1 + length(s);
    }
    var n: usize = 0;
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, s, cursor, substr)) |idx| {
        n += 1;
        cursor = idx + substr.len;
    }
    return n;
}

/// Slices `s` around the first instance of `sep`, returning the text before and after `sep`,
/// or `null` if `sep` does not appear in `s` (zero allocations).
pub fn cut(s: []const u8, sep: []const u8) ?CutResult {
    const idx = std.mem.indexOf(u8, s, sep) orelse return null;
    return .{
        .before = s[0..idx],
        .after = s[idx + sep.len ..],
    };
}

/// Returns `s` without the provided leading `prefix`, or `null` if `s` does not start with `prefix`.
pub fn cutPrefix(s: []const u8, prefix: []const u8) ?[]const u8 {
    if (!hasPrefix(s, prefix)) return null;
    return s[prefix.len..];
}

/// Returns `s` without the provided trailing `suffix`, or `null` if `s` does not end with `suffix`.
pub fn cutSuffix(s: []const u8, suffix: []const u8) ?[]const u8 {
    if (!hasSuffix(s, suffix)) return null;
    return s[0 .. s.len - suffix.len];
}

/// Reports whether `s` and `t`, interpreted as UTF-8 strings, are equal under simple
/// Unicode case-folding (zero allocations).
/// Invalid UTF-8 bytes are decoded as `utf8.RuneError` (`U+FFFD`); call
/// `stdgo.unicode.utf8.validString` beforehand if invalid sequences must be rejected.
pub fn equalFold(s: []const u8, t: []const u8) bool {
    var si: usize = 0;
    var ti: usize = 0;
    while (si < s.len and ti < t.len) {
        const sb = s[si];
        const tb = t[ti];
        if (sb < utf8.RuneSelf and tb < utf8.RuneSelf) {
            if (std.ascii.toLower(sb) != std.ascii.toLower(tb)) return false;
            si += 1;
            ti += 1;
            continue;
        }
        const sd = utf8.decodeRune(s[si..]);
        const td = utf8.decodeRune(t[ti..]);
        si += sd.size;
        ti += td.size;
        if (sd.rune == td.rune) continue;
        if (unicode_letter.toLower(sd.rune) == unicode_letter.toLower(td.rune)) continue;
        if (unicode_letter.toUpper(sd.rune) == unicode_letter.toUpper(td.rune)) continue;
        return false;
    }
    return si == s.len and ti == t.len;
}

/// Reports whether the string `s` begins with `prefix`.
pub fn hasPrefix(s: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, s, prefix);
}

/// Reports whether the string `s` ends with `suffix`.
pub fn hasSuffix(s: []const u8, suffix: []const u8) bool {
    return std.mem.endsWith(u8, s, suffix);
}

/// Returns a slice of `s` with all leading and trailing white space removed,
/// as defined by Unicode (`unicode.isSpace`).
pub fn trimSpace(s: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len) {
        const c = s[start];
        if (c < utf8.RuneSelf) {
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c) {
                start += 1;
                continue;
            }
            break;
        }
        const d = utf8.decodeRune(s[start..]);
        if (!unicode_letter.isSpace(d.rune)) break;
        start += d.size;
    }

    var end: usize = s.len;
    while (end > start) {
        const c = s[end - 1];
        if (c < utf8.RuneSelf) {
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c) {
                end -= 1;
                continue;
            }
            break;
        }
        const d = utf8.decodeLastRune(s[start..end]);
        if (!unicode_letter.isSpace(d.rune)) break;
        end -= d.size;
    }

    return s[start..end];
}

/// Returns a slice of `s` with all leading Unicode code points contained in `cutset` removed.
pub fn trimLeft(s: []const u8, cutset: []const u8) []const u8 {
    if (s.len == 0 or cutset.len == 0) return s;
    var start: usize = 0;
    while (start < s.len) {
        const d = utf8.decodeRune(s[start..]);
        if (!containsRune(cutset, d.rune)) break;
        start += d.size;
    }
    return s[start..];
}

/// Returns a slice of `s` with all trailing Unicode code points contained in `cutset` removed.
pub fn trimRight(s: []const u8, cutset: []const u8) []const u8 {
    if (s.len == 0 or cutset.len == 0) return s;
    var end: usize = s.len;
    while (end > 0) {
        const d = utf8.decodeLastRune(s[0..end]);
        if (!containsRune(cutset, d.rune)) break;
        end -= d.size;
    }
    return s[0..end];
}

/// Returns a slice of `s` with all leading and trailing Unicode code points
/// contained in `cutset` removed.
pub fn trim(s: []const u8, cutset: []const u8) []const u8 {
    return trimRight(trimLeft(s, cutset), cutset);
}

/// Returns a slice of `s` with all leading Unicode code points `r` satisfying `f(r)` removed.
pub fn trimLeftFunc(s: []const u8, f: *const fn (Rune) bool) []const u8 {
    var start: usize = 0;
    while (start < s.len) {
        const d = utf8.decodeRune(s[start..]);
        if (!f(d.rune)) break;
        start += d.size;
    }
    return s[start..];
}

/// Returns a slice of `s` with all trailing Unicode code points `r` satisfying `f(r)` removed.
pub fn trimRightFunc(s: []const u8, f: *const fn (Rune) bool) []const u8 {
    var end: usize = s.len;
    while (end > 0) {
        const d = utf8.decodeLastRune(s[0..end]);
        if (!f(d.rune)) break;
        end -= d.size;
    }
    return s[0..end];
}

/// Returns a slice of `s` with all leading and trailing Unicode code points `r`
/// satisfying `f(r)` removed.
pub fn trimFunc(s: []const u8, f: *const fn (Rune) bool) []const u8 {
    return trimRightFunc(trimLeftFunc(s, f), f);
}

/// Returns `s` without the provided leading `prefix` string.
pub fn trimPrefix(s: []const u8, prefix: []const u8) []const u8 {
    if (hasPrefix(s, prefix)) {
        return s[prefix.len..];
    }
    return s;
}

/// Returns `s` without the provided trailing `suffix` string.
pub fn trimSuffix(s: []const u8, suffix: []const u8) []const u8 {
    if (hasSuffix(s, suffix)) {
        return s[0 .. s.len - suffix.len];
    }
    return s;
}

/// Slices `s` into all substrings separated by `sep`. If `sep` is empty,
/// splits after each UTF-8 sequence. Caller owns the returned slice and must free it with `freeSplit`.
pub fn split(allocator: Allocator, s: []const u8, sep: []const u8) Allocator.Error![][]const u8 {
    var list = std.ArrayList([]const u8).empty;
    errdefer list.deinit(allocator);

    if (sep.len == 0) {
        var i: usize = 0;
        while (i < s.len) {
            const seq_len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
            const end = @min(i + seq_len, s.len);
            try list.append(allocator, s[i..end]);
            i = end;
        }
        return list.toOwnedSlice(allocator);
    }

    var it = std.mem.splitSequence(u8, s, sep);
    while (it.next()) |part| {
        try list.append(allocator, part);
    }
    return list.toOwnedSlice(allocator);
}

/// Slices `s` into substrings separated by `sep`, returning at most `n` substrings.
/// If `n == 0`, returns an empty slice. The last substring holds any unsplit remainder.
/// Caller owns the returned slice and must free it with `freeSplit`.
pub fn splitN(
    allocator: Allocator,
    s: []const u8,
    sep: []const u8,
    n: usize,
) Allocator.Error![][]const u8 {
    var list = std.ArrayList([]const u8).empty;
    errdefer list.deinit(allocator);

    if (n == 0) return list.toOwnedSlice(allocator);
    if (n == 1) {
        try list.append(allocator, s);
        return list.toOwnedSlice(allocator);
    }

    if (sep.len == 0) {
        var i: usize = 0;
        while (i < s.len and list.items.len + 1 < n) {
            const d = utf8.decodeRune(s[i..]);
            try list.append(allocator, s[i .. i + d.size]);
            i += d.size;
        }
        if (i < s.len) {
            try list.append(allocator, s[i..]);
        }
        return list.toOwnedSlice(allocator);
    }

    var cursor: usize = 0;
    while (list.items.len + 1 < n) {
        if (std.mem.indexOfPos(u8, s, cursor, sep)) |idx| {
            try list.append(allocator, s[cursor..idx]);
            cursor = idx + sep.len;
        } else {
            break;
        }
    }
    try list.append(allocator, s[cursor..]);
    return list.toOwnedSlice(allocator);
}

/// Frees the slice array returned by `split`, `splitN`, or `fields`.
pub fn freeSplit(allocator: Allocator, parts: [][]const u8) void {
    allocator.free(parts);
}

/// Concatenates the elements of `elems` to create a single string, with `sep` placed between elements.
pub fn join(allocator: Allocator, elems: []const []const u8, sep: []const u8) Allocator.Error![]u8 {
    if (elems.len == 0) return try allocator.alloc(u8, 0);
    if (elems.len == 1) return try allocator.dupe(u8, elems[0]);

    var total_len: usize = 0;
    for (elems) |e| {
        total_len += e.len;
    }
    total_len += sep.len * (elems.len - 1);

    var res = try allocator.alloc(u8, total_len);
    var cursor: usize = 0;
    for (elems, 0..) |e, idx| {
        if (idx > 0) {
            @memcpy(res[cursor .. cursor + sep.len], sep);
            cursor += sep.len;
        }
        @memcpy(res[cursor .. cursor + e.len], e);
        cursor += e.len;
    }
    return res;
}

/// Splits `s` at each run of Unicode code points `r` satisfying `f(r)` and returns a slice
/// of slices of `s`. Caller owns the returned slice and must free it with `freeSplit`.
pub fn fieldsFunc(
    allocator: Allocator,
    s: []const u8,
    f: *const fn (Rune) bool,
) Allocator.Error![][]const u8 {
    var list = std.ArrayList([]const u8).empty;
    errdefer list.deinit(allocator);

    var i: usize = 0;
    var field_start: ?usize = null;
    while (i < s.len) {
        const d = utf8.decodeRune(s[i..]);
        if (f(d.rune)) {
            if (field_start) |start| {
                try list.append(allocator, s[start..i]);
                field_start = null;
            }
        } else {
            if (field_start == null) {
                field_start = i;
            }
        }
        i += d.size;
    }
    if (field_start) |start| {
        try list.append(allocator, s[start..s.len]);
    }
    return list.toOwnedSlice(allocator);
}

/// Splits `s` around each instance of one or more consecutive Unicode white space
/// characters (`unicode.isSpace`). Caller owns the returned slice and must free it with `freeSplit`.
pub fn fields(allocator: Allocator, s: []const u8) Allocator.Error![][]const u8 {
    return fieldsFunc(allocator, s, unicode_letter.isSpace);
}

/// Returns a newly allocated copy of `s` with all its Unicode code points modified according
/// to `mapping`. If `mapping` returns `null`, the code point is dropped from the result.
/// Invalid UTF-8 bytes are passed to `mapping` as `utf8.RuneError` (`U+FFFD`); call
/// `stdgo.unicode.utf8.validString(s)` beforehand if invalid UTF-8 must be rejected.
pub fn map(
    allocator: Allocator,
    mapping: *const fn (Rune) ?Rune,
    s: []const u8,
) Allocator.Error![]u8 {
    var b = Builder.init(allocator);
    defer b.deinit();
    var enc_buf: [utf8.UTFMax]u8 = undefined;

    var i: usize = 0;
    while (i < s.len) {
        const d = utf8.decodeRune(s[i..]);
        if (mapping(d.rune)) |mapped| {
            const n = utf8.encodeRune(&enc_buf, mapped);
            _ = try b.writeString(enc_buf[0..n]);
        }
        i += d.size;
    }
    return b.toOwnedSlice();
}

/// An `(old, new)` replacement pair used by `Replacer`.
pub const Pair = struct {
    old: []const u8,
    new: []const u8,
};

/// Replacer replaces a list of strings with replacements in a single left-to-right pass.
/// Non-owning: `pairs` must remain valid for the lifetime of the `Replacer`.
/// Pairs with empty `old` are ignored. When multiple pairs match at the same position,
/// the first matching pair in `pairs` wins.
pub const Replacer = struct {
    pairs: []const Pair,

    /// Initializes a `Replacer` borrowing `pairs`.
    pub fn init(pairs: []const Pair) Replacer {
        return .{ .pairs = pairs };
    }

    /// Writes `s` to `w` with all replacements performed, returning total bytes written.
    pub fn writeString(self: Replacer, w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!usize {
        var written: usize = 0;
        var cursor: usize = 0;
        var literal_start: usize = 0;
        while (cursor < s.len) {
            var matched: ?Pair = null;
            for (self.pairs) |pair| {
                if (pair.old.len == 0) continue;
                if (std.mem.startsWith(u8, s[cursor..], pair.old)) {
                    matched = pair;
                    break;
                }
            }
            if (matched) |pair| {
                if (cursor > literal_start) {
                    const lit = s[literal_start..cursor];
                    try w.writeAll(lit);
                    written += lit.len;
                }
                if (pair.new.len > 0) {
                    try w.writeAll(pair.new);
                    written += pair.new.len;
                }
                cursor += pair.old.len;
                literal_start = cursor;
            } else {
                cursor += 1;
            }
        }
        if (literal_start < s.len) {
            const tail = s[literal_start..];
            try w.writeAll(tail);
            written += tail.len;
        }
        return written;
    }

    /// Returns a newly allocated copy of `s` with all replacements performed.
    pub fn replace(self: Replacer, allocator: Allocator, s: []const u8) Allocator.Error![]u8 {
        var b = Builder.init(allocator);
        defer b.deinit();
        _ = self.writeString(b.writer(), s) catch return error.OutOfMemory;
        return b.toOwnedSlice();
    }
};

/// Returns a newly allocated copy of `s` with the first `n` non-overlapping instances of `old`
/// replaced by `new`. Pass `null` for `n` to replace all instances. If `old` is empty, matches
/// at the beginning of the string and after each UTF-8 sequence (matching Go's `strings.Replace`).
pub fn replace(
    allocator: Allocator,
    s: []const u8,
    old: []const u8,
    new: []const u8,
    n: ?usize,
) Allocator.Error![]u8 {
    if (n) |limit| {
        if (limit == 0) return allocator.dupe(u8, s);
    }

    var b = Builder.init(allocator);
    defer b.deinit();

    var remaining = n;
    if (old.len == 0) {
        _ = try b.writeString(new);
        if (remaining) |*r| r.* -= 1;
        var i: usize = 0;
        while (i < s.len) {
            const d = utf8.decodeRune(s[i..]);
            _ = try b.writeString(s[i .. i + d.size]);
            i += d.size;
            if (remaining == null or remaining.? > 0) {
                _ = try b.writeString(new);
                if (remaining) |*r| r.* -= 1;
            }
        }
        return allocator.dupe(u8, b.string());
    }

    if (s.len == 0) {
        return allocator.alloc(u8, 0);
    }

    var cursor: usize = 0;
    while (remaining == null or remaining.? > 0) {
        const idx = std.mem.indexOfPos(u8, s, cursor, old) orelse break;
        _ = try b.writeString(s[cursor..idx]);
        _ = try b.writeString(new);
        cursor = idx + old.len;
        if (remaining) |*r| r.* -= 1;
    }
    _ = try b.writeString(s[cursor..]);
    return allocator.dupe(u8, b.string());
}

/// Returns a newly allocated copy of `s` with all non-overlapping instances of `old`
/// replaced by `new`. If `old` is empty, matches at the beginning of the string and
/// after each UTF-8 sequence (matching Go's `strings.ReplaceAll`).
pub fn replaceAll(
    allocator: Allocator,
    s: []const u8,
    old: []const u8,
    new: []const u8,
) Allocator.Error![]u8 {
    return replace(allocator, s, old, new, null);
}

/// Returns a newly allocated string consisting of `n` copies of `s`.
pub fn repeat(allocator: Allocator, s: []const u8, n: usize) Allocator.Error![]u8 {
    return bytes.repeat(allocator, s, n);
}

fn mapCase(allocator: Allocator, s: []const u8, comptime to_upper: bool) Allocator.Error![]u8 {
    var has_non_ascii = false;
    for (s) |c| {
        if (c >= utf8.RuneSelf) {
            has_non_ascii = true;
            break;
        }
    }
    if (!has_non_ascii) {
        const res = try allocator.alloc(u8, s.len);
        for (s, 0..) |c, i| {
            res[i] = if (to_upper) std.ascii.toUpper(c) else std.ascii.toLower(c);
        }
        return res;
    }

    var b = Builder.init(allocator);
    defer b.deinit();
    var enc_buf: [utf8.UTFMax]u8 = undefined;

    var i: usize = 0;
    while (i < s.len) {
        if (s[i] < utf8.RuneSelf) {
            const c = if (to_upper) std.ascii.toUpper(s[i]) else std.ascii.toLower(s[i]);
            try b.writeByte(c);
            i += 1;
            continue;
        }
        const d = utf8.decodeRune(s[i..]);
        if (d.rune == utf8.RuneError and d.size == 1) {
            try b.writeByte(s[i]);
        } else {
            const mapped = if (to_upper)
                unicode_letter.toUpper(d.rune)
            else
                unicode_letter.toLower(d.rune);
            const n = utf8.encodeRune(&enc_buf, mapped);
            _ = try b.writeString(enc_buf[0..n]);
        }
        i += d.size;
    }
    return try allocator.dupe(u8, b.string());
}

/// Returns a newly allocated copy of `s` with all Unicode letters mapped to lower case.
/// Invalid UTF-8 bytes are preserved verbatim; call `stdgo.unicode.utf8.validString(s)`
/// beforehand if invalid UTF-8 must be rejected.
pub fn toLower(allocator: Allocator, s: []const u8) Allocator.Error![]u8 {
    return mapCase(allocator, s, false);
}

/// Returns a newly allocated copy of `s` with all Unicode letters mapped to upper case.
/// Invalid UTF-8 bytes are preserved verbatim; call `stdgo.unicode.utf8.validString(s)`
/// beforehand if invalid UTF-8 must be rejected.
pub fn toUpper(allocator: Allocator, s: []const u8) Allocator.Error![]u8 {
    return mapCase(allocator, s, true);
}

test "strings utility functions" {
    const testing = std.testing;

    try testing.expect(contains("hello world", "world"));
    try testing.expect(hasPrefix("https://zig.guide", "https://"));
    try testing.expect(hasSuffix("archive.tar.gz", ".gz"));

    try testing.expectEqualStrings("foo", trimSpace("  \t foo \n"));
    try testing.expectEqualStrings("foo", trimSpace("\x0b\x0c\u{3000}\u{00a0}foo\u{3000}"));
    try testing.expectEqualStrings("test.txt", trimPrefix("test.txt", "sub/"));
    try testing.expectEqualStrings(".txt", trimPrefix("sub/test.txt", "sub/test"));

    // UTF-8 rune-aware trim: must not corrupt multi-byte chars sharing prefix bytes
    try testing.expectEqualStrings("串hello", trim("串hello", "中"));
    try testing.expectEqualStrings("hello", trim("中中hello文", "中文"));

    const parts = try split(testing.allocator, "a,b,c", ",");
    defer freeSplit(testing.allocator, parts);
    try testing.expectEqual(@as(usize, 3), parts.len);
    try testing.expectEqualStrings("a", parts[0]);
    try testing.expectEqualStrings("b", parts[1]);
    try testing.expectEqualStrings("c", parts[2]);

    const joined = try join(testing.allocator, parts, " - ");
    defer testing.allocator.free(joined);
    try testing.expectEqualStrings("a - b - c", joined);

    const fds = try fields(testing.allocator, "  one\ttwo \u{3000} three\x0b ");
    defer freeSplit(testing.allocator, fds);
    try testing.expectEqual(@as(usize, 3), fds.len);
    try testing.expectEqualStrings("one", fds[0]);
    try testing.expectEqualStrings("two", fds[1]);
    try testing.expectEqualStrings("three", fds[2]);

    const repl = try replaceAll(testing.allocator, "banana", "a", "o");
    defer testing.allocator.free(repl);
    try testing.expectEqualStrings("bonono", repl);

    const repl_empty = try replaceAll(testing.allocator, "中文", "", "-");
    defer testing.allocator.free(repl_empty);
    try testing.expectEqualStrings("-中-文-", repl_empty);

    const up = try toUpper(testing.allocator, "zig lang café");
    defer testing.allocator.free(up);
    try testing.expectEqualStrings("ZIG LANG CAFÉ", up);

    const lo = try toLower(testing.allocator, "ÜBER CAFÉ");
    defer testing.allocator.free(lo);
    try testing.expectEqualStrings("über café", lo);

    // cut / cutPrefix / cutSuffix
    const kv = cut("host=127.0.0.1=extra", "=").?;
    try testing.expectEqualStrings("host", kv.before);
    try testing.expectEqualStrings("127.0.0.1=extra", kv.after);
    try testing.expect(cut("no-sep", "=") == null);
    try testing.expectEqualStrings("world", cutPrefix("hello world", "hello ").?);
    try testing.expect(cutPrefix("hello", "bye") == null);
    try testing.expectEqualStrings("archive", cutSuffix("archive.tar", ".tar").?);
    try testing.expect(cutSuffix("archive.tar", ".gz") == null);

    // index / lastIndex / count
    try testing.expectEqual(@as(?usize, 1), index("banana", "an"));
    try testing.expectEqual(@as(?usize, 3), lastIndex("banana", "an"));
    try testing.expectEqual(@as(?usize, null), index("banana", "zz"));
    try testing.expectEqual(@as(usize, 2), count("banana", "an"));
    try testing.expectEqual(@as(usize, 3), count("中文", ""));
    try testing.expectEqual(@as(usize, 1), count("", ""));

    // equalFold
    try testing.expect(equalFold("Content-Type", "content-type"));
    try testing.expect(equalFold("CAFÉ", "café"));
    try testing.expect(!equalFold("café", "cafe"));

    // trimLeft / trimRight
    try testing.expectEqualStrings("hello文", trimLeft("中中hello文", "中文"));
    try testing.expectEqualStrings("中中hello", trimRight("中中hello文", "中文"));

    // lines (zero-allocation iterator)
    var lit = lines("a\r\nb\nc\n");
    try testing.expectEqualStrings("a", lit.next().?);
    try testing.expectEqualStrings("b", lit.next().?);
    try testing.expectEqualStrings("c", lit.next().?);
    try testing.expect(lit.next() == null);
    var empty_lit = lines("");
    try testing.expect(empty_lit.next() == null);

    // splitN
    const sn = try splitN(testing.allocator, "a:b:c:d", ":", 2);
    defer freeSplit(testing.allocator, sn);
    try testing.expectEqual(@as(usize, 2), sn.len);
    try testing.expectEqualStrings("a", sn[0]);
    try testing.expectEqualStrings("b:c:d", sn[1]);

    const sn_utf8 = try splitN(testing.allocator, "中文测试", "", 2);
    defer freeSplit(testing.allocator, sn_utf8);
    try testing.expectEqual(@as(usize, 2), sn_utf8.len);
    try testing.expectEqualStrings("中", sn_utf8[0]);
    try testing.expectEqualStrings("文测试", sn_utf8[1]);

    // replace (limited n) & clone
    const r2 = try replace(testing.allocator, "oink oink oink", "k", "ky", 2);
    defer testing.allocator.free(r2);
    try testing.expectEqualStrings("oinky oinky oink", r2);

    const r0 = try replace(testing.allocator, "abc", "a", "z", 0);
    defer testing.allocator.free(r0);
    try testing.expectEqualStrings("abc", r0);

    const cloned = try clone(testing.allocator, "stdgo");
    defer testing.allocator.free(cloned);
    try testing.expectEqualStrings("stdgo", cloned);

    // length (UTF-8 rune count)
    try testing.expectEqual(@as(usize, 0), length(""));
    try testing.expectEqual(@as(usize, 5), length("hello"));
    try testing.expectEqual(@as(usize, 4), length("你好🚀!"));

    // containsAny / indexAny / lastIndexAny
    try testing.expect(containsAny("你好世界", "界x"));
    try testing.expect(!containsAny("串hello", "中"));
    try testing.expectEqual(@as(?usize, 3), indexAny("你好世界", "好世"));
    try testing.expectEqual(@as(?usize, 6), lastIndexAny("你好世界", "好世"));
    try testing.expect(indexAny("abc", "") == null);

    // indexFunc / lastIndexFunc / trimFunc / fieldsFunc / map
    const isDigit = struct {
        fn check(r: u21) bool {
            return r >= '0' and r <= '9';
        }
    }.check;
    try testing.expectEqual(@as(?usize, 3), indexFunc("abc123def", isDigit));
    try testing.expectEqual(@as(?usize, 5), lastIndexFunc("abc123def", isDigit));
    try testing.expectEqualStrings("abc456", trimLeftFunc("123abc456", isDigit));
    try testing.expectEqualStrings("123abc", trimRightFunc("123abc456", isDigit));
    try testing.expectEqualStrings("abc", trimFunc("123abc456", isDigit));

    const fparts = try fieldsFunc(testing.allocator, "foo1bar23baz", isDigit);
    defer freeSplit(testing.allocator, fparts);
    try testing.expectEqual(@as(usize, 3), fparts.len);
    try testing.expectEqualStrings("foo", fparts[0]);
    try testing.expectEqualStrings("bar", fparts[1]);
    try testing.expectEqualStrings("baz", fparts[2]);

    const dropDigitsAndUpper = struct {
        fn f(r: u21) ?u21 {
            if (r >= '0' and r <= '9') return null;
            return unicode_letter.toUpper(r);
        }
    }.f;
    const mapped = try map(testing.allocator, dropDigitsAndUpper, "a1b2café3");
    defer testing.allocator.free(mapped);
    try testing.expectEqualStrings("ABCAFÉ", mapped);

    // Replacer (single-pass multi-pair replace & streaming writeString)
    const html_replacer = Replacer.init(&.{
        .{ .old = "&", .new = "&amp;" },
        .{ .old = "<", .new = "&lt;" },
        .{ .old = ">", .new = "&gt;" },
        .{ .old = "", .new = "IGNORED" },
    });
    const escaped = try html_replacer.replace(testing.allocator, "<b>a & b</b>");
    defer testing.allocator.free(escaped);
    try testing.expectEqualStrings("&lt;b&gt;a &amp; b&lt;/b&gt;", escaped);

    var out_b = Builder.init(testing.allocator);
    defer out_b.deinit();
    const w_n = try html_replacer.writeString(out_b.writer(), "x < y");
    try testing.expectEqual(@as(usize, 8), w_n);
    try testing.expectEqualStrings("x &lt; y", out_b.string());

    // runes (zero-allocation UTF-8 rune iterator)
    var rit = runes("A你🚀");
    const ri0 = rit.next().?;
    try testing.expectEqual(@as(usize, 0), ri0.index);
    try testing.expectEqual(@as(u21, 'A'), ri0.rune);
    try testing.expectEqualStrings("A", ri0.slice);

    const ri1 = rit.next().?;
    try testing.expectEqual(@as(usize, 1), ri1.index);
    try testing.expectEqual(@as(u21, '你'), ri1.rune);
    try testing.expectEqualStrings("你", ri1.slice);

    const ri2 = rit.next().?;
    try testing.expectEqual(@as(usize, 4), ri2.index);
    try testing.expectEqual(@as(u21, 0x1F680), ri2.rune);
    try testing.expectEqualStrings("🚀", ri2.slice);

    try testing.expect(rit.next() == null);
}

test {
    _ = builder_mod;
    _ = reader_mod;
}
