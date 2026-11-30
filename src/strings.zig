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

const builder = @import("strings/builder.zig");
const reader = @import("strings/reader.zig");

/// Growable string builder backed by an allocator.
pub const Builder = builder.Builder;
/// Read-only `std.Io.Reader` over a byte slice.
pub const Reader = reader.Reader;
const Rune = utf8.Rune;

/// Reports whether Unicode code point `r` is within `s`.
pub fn containsRune(s: []const u8, r: Rune) bool {
    return indexRune(s, r) != null;
}

/// Returns the byte index of the first instance of Unicode code point `r` in `s`,
/// or `null` if `r` is not present.
pub fn indexRune(s: []const u8, r: Rune) ?usize {
    if (r < utf8.RuneSelf) {
        return std.mem.indexOfScalar(u8, s, @intCast(r));
    }
    var i: usize = 0;
    while (i < s.len) {
        const d = utf8.decodeRune(s[i..]);
        if (d.rune == r) return i;
        i += d.size;
    }
    return null;
}

const ByteSet = [4]u64;

fn makeAsciiSet(chars: []const u8) ?ByteSet {
    var set: ByteSet = .{ 0, 0, 0, 0 };
    for (chars) |c| {
        if (c >= utf8.RuneSelf) return null;
        byteSetAdd(&set, c);
    }
    return set;
}

fn byteSetAdd(set: *ByteSet, c: u8) void {
    set[c >> 6] |= @as(u64, 1) << @as(u6, @truncate(c));
}

fn byteSetContains(set: ByteSet, c: u8) bool {
    return (set[c >> 6] & (@as(u64, 1) << @as(u6, @truncate(c)))) != 0;
}

fn byteSetIsEmpty(set: ByteSet) bool {
    return std.mem.allEqual(u64, &set, 0);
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

/// Returns the number of UTF-8 runes (Unicode code points) in `s`.
/// Note: this is an O(N) scan (use `s.len` for O(1) byte length).
/// Each invalid UTF-8 byte is counted as 1 rune (`utf8.RuneError`). Call
/// `stdgo.unicode.utf8.valid(s)` first if strict UTF-8 validation is required.
pub fn length(s: []const u8) usize {
    return utf8.runeCount(s);
}

/// Returns an integer comparing two strings lexicographically (`.lt`, `.eq`, or `.gt`).
pub fn compare(a: []const u8, b: []const u8) std.math.Order {
    return std.mem.order(u8, a, b);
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

/// Returns the byte index of the first instance of `c` in `s`, or `null` if not present.
pub fn indexByte(s: []const u8, c: u8) ?usize {
    return std.mem.indexOfScalar(u8, s, c);
}

/// Returns the byte index of the last instance of `c` in `s`, or `null` if not present.
pub fn lastIndexByte(s: []const u8, c: u8) ?usize {
    return std.mem.lastIndexOfScalar(u8, s, c);
}

/// Returns the byte index of the first instance of any Unicode code point from `chars` in `s`,
/// or `null` if no code point from `chars` is present in `s`.
pub fn indexAny(s: []const u8, chars: []const u8) ?usize {
    if (s.len == 0 or chars.len == 0) return null;
    // Fast path: O(1) bitmap lookup when `chars` is ASCII-only.
    if (makeAsciiSet(chars)) |set| {
        for (s, 0..) |c, i| {
            if (c < utf8.RuneSelf and byteSetContains(set, c)) return i;
        }
        return null;
    }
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
    // Fast path: O(1) bitmap lookup when `chars` is ASCII-only.
    if (makeAsciiSet(chars)) |set| {
        var i: usize = s.len;
        while (i > 0) {
            i -= 1;
            if (s[i] < utf8.RuneSelf and byteSetContains(set, s[i])) return i;
        }
        return null;
    }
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
        // Fast path: compare ASCII bytes directly without UTF-8 decoding.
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
        var r = unicode_letter.simpleFold(sd.rune);
        while (r != sd.rune and r != td.rune) {
            r = unicode_letter.simpleFold(r);
        }
        if (r != td.rune) return false;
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
    // Fast path: O(1) bitmap lookup when `cutset` is ASCII-only.
    if (makeAsciiSet(cutset)) |set| {
        var start: usize = 0;
        while (start < s.len and s[start] < utf8.RuneSelf and byteSetContains(set, s[start])) {
            start += 1;
        }
        return s[start..];
    }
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
    // Fast path: O(1) bitmap lookup when `cutset` is ASCII-only.
    if (makeAsciiSet(cutset)) |set| {
        var end: usize = s.len;
        while (end > 0 and s[end - 1] < utf8.RuneSelf and byteSetContains(set, s[end - 1])) {
            end -= 1;
        }
        return s[0..end];
    }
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

fn splitGeneric(
    allocator: Allocator,
    s: []const u8,
    sep: []const u8,
    max_parts: ?usize,
    keep_sep: bool,
) Allocator.Error![][]const u8 {
    var list = std.ArrayList([]const u8).empty;
    errdefer list.deinit(allocator);

    if (max_parts) |n| {
        if (n == 0) return list.toOwnedSlice(allocator);
        if (n == 1) {
            try list.append(allocator, s);
            return list.toOwnedSlice(allocator);
        }
    }

    if (sep.len == 0) {
        // Empty separator splits after each UTF-8 rune; `keep_sep` has no effect.
        var i: usize = 0;
        while (i < s.len and (max_parts == null or list.items.len + 1 < max_parts.?)) {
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
    while (max_parts == null or list.items.len + 1 < max_parts.?) {
        if (std.mem.indexOfPos(u8, s, cursor, sep)) |idx| {
            const end = if (keep_sep) idx + sep.len else idx;
            try list.append(allocator, s[cursor..end]);
            cursor = idx + sep.len;
        } else {
            break;
        }
    }
    try list.append(allocator, s[cursor..]);
    return list.toOwnedSlice(allocator);
}

/// Slices `s` into all substrings separated by `sep`. If `sep` is empty,
/// splits after each UTF-8 sequence. Caller owns the returned slice and must free it with `freeSplit`.
pub fn split(allocator: Allocator, s: []const u8, sep: []const u8) Allocator.Error![][]const u8 {
    return splitGeneric(allocator, s, sep, null, false);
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
    return splitGeneric(allocator, s, sep, n, false);
}

/// Slices `s` into all substrings after each instance of `sep`. If `sep` is empty,
/// splits after each UTF-8 sequence. Caller owns the returned slice and must free it with `freeSplit`.
pub fn splitAfter(allocator: Allocator, s: []const u8, sep: []const u8) Allocator.Error![][]const u8 {
    return splitGeneric(allocator, s, sep, null, true);
}

/// Slices `s` into substrings after each instance of `sep`, returning at most `n` substrings.
/// If `n == 0`, returns an empty slice. The last substring holds any unsplit remainder.
/// Caller owns the returned slice and must free it with `freeSplit`.
pub fn splitAfterN(
    allocator: Allocator,
    s: []const u8,
    sep: []const u8,
    n: usize,
) Allocator.Error![][]const u8 {
    return splitGeneric(allocator, s, sep, n, true);
}

/// Zero-allocation iterator over substrings separated by `sep`, returned by `splitSeq` / `splitAfterSeq`.
pub const SplitIterator = struct {
    rest: []const u8,
    sep: []const u8,
    keep_sep: bool = false,
    done: bool = false,

    /// Returns the next substring, or `null` when exhausted.
    pub fn next(self: *SplitIterator) ?[]const u8 {
        if (self.done) return null;
        if (self.sep.len == 0) {
            if (self.rest.len == 0) {
                self.done = true;
                return null;
            }
            const d = utf8.decodeRune(self.rest);
            const part = self.rest[0..d.size];
            self.rest = self.rest[d.size..];
            if (self.rest.len == 0) self.done = true;
            return part;
        }
        if (std.mem.indexOf(u8, self.rest, self.sep)) |idx| {
            const end = if (self.keep_sep) idx + self.sep.len else idx;
            const part = self.rest[0..end];
            self.rest = self.rest[idx + self.sep.len ..];
            return part;
        }
        self.done = true;
        return self.rest;
    }
};

/// Returns a zero-allocation iterator over all substrings of `s` separated by `sep`.
pub fn splitSeq(s: []const u8, sep: []const u8) SplitIterator {
    return .{ .rest = s, .sep = sep };
}

/// Returns a zero-allocation iterator over all substrings of `s` split after each instance of `sep`.
pub fn splitAfterSeq(s: []const u8, sep: []const u8) SplitIterator {
    return .{ .rest = s, .sep = sep, .keep_sep = true };
}

/// Zero-allocation iterator over fields separated by `pred`, returned by `fieldsSeq` / `fieldsFuncSeq`.
pub const FieldsIterator = struct {
    rest: []const u8,
    pred: *const fn (Rune) bool,

    /// Returns the next non-empty field, or `null` when exhausted.
    pub fn next(self: *FieldsIterator) ?[]const u8 {
        var i: usize = 0;
        while (i < self.rest.len) {
            const d = utf8.decodeRune(self.rest[i..]);
            if (!self.pred(d.rune)) break;
            i += d.size;
        }
        if (i >= self.rest.len) {
            self.rest = self.rest[self.rest.len..];
            return null;
        }
        const start = i;
        while (i < self.rest.len) {
            const d = utf8.decodeRune(self.rest[i..]);
            if (self.pred(d.rune)) {
                const field = self.rest[start..i];
                self.rest = self.rest[i + d.size ..];
                return field;
            }
            i += d.size;
        }
        const field = self.rest[start..];
        self.rest = self.rest[self.rest.len..];
        return field;
    }
};

/// Returns a zero-allocation iterator over substrings of `s` split around Unicode white space.
pub fn fieldsSeq(s: []const u8) FieldsIterator {
    return .{ .rest = s, .pred = unicode_letter.isSpace };
}

/// Returns a zero-allocation iterator over substrings of `s` split around runes satisfying `f`.
pub fn fieldsFuncSeq(s: []const u8, f: *const fn (Rune) bool) FieldsIterator {
    return .{ .rest = s, .pred = f };
}

/// Frees the slice array returned by `split`, `splitN`, `splitAfter`, `splitAfterN`, `fields`, or `fieldsFunc`.
pub fn freeSplit(allocator: Allocator, parts: [][]const u8) void {
    allocator.free(parts);
}

/// Concatenates the elements of `elems` to create a single string, with `sep` placed between elements.
pub fn join(allocator: Allocator, elems: []const []const u8, sep: []const u8) Allocator.Error![]u8 {
    if (elems.len == 0) return try allocator.alloc(u8, 0);
    if (elems.len == 1) return try allocator.dupe(u8, elems[0]);

    // Overflow cannot be allocated in this address space; report as OutOfMemory.
    var total_len: usize = 0;
    for (elems) |e| {
        total_len = std.math.add(usize, total_len, e.len) catch return error.OutOfMemory;
    }
    const sep_total = std.math.mul(usize, sep.len, elems.len - 1) catch return error.OutOfMemory;
    total_len = std.math.add(usize, total_len, sep_total) catch return error.OutOfMemory;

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

    var it = fieldsFuncSeq(s, f);
    while (it.next()) |field| {
        try list.append(allocator, field);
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
    first_bytes: ByteSet,

    /// Initializes a `Replacer` borrowing `pairs`.
    pub fn init(pairs: []const Pair) Replacer {
        var first_bytes: ByteSet = .{ 0, 0, 0, 0 };
        for (pairs) |pair| {
            if (pair.old.len > 0) {
                byteSetAdd(&first_bytes, pair.old[0]);
            }
        }
        return .{ .pairs = pairs, .first_bytes = first_bytes };
    }

    /// Writes `s` to `w` with all replacements performed, returning total bytes written.
    pub fn writeString(self: Replacer, w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!usize {
        // Fast path: no non-empty replacement pairs, write input directly.
        if (byteSetIsEmpty(self.first_bytes)) {
            try w.writeAll(s);
            return s.len;
        }
        var written: usize = 0;
        var cursor: usize = 0;
        var literal_start: usize = 0;
        while (cursor < s.len) {
            var matched: ?Pair = null;
            // Fast path: skip pair scanning unless `s[cursor]` starts at least one `pair.old`.
            if (byteSetContains(self.first_bytes, s[cursor])) {
                for (self.pairs) |pair| {
                    if (pair.old.len == 0) continue;
                    if (std.mem.startsWith(u8, s[cursor..], pair.old)) {
                        matched = pair;
                        break;
                    }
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
        // `Builder.writer()` only fails on allocation failure.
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
        return b.toOwnedSlice();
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
    return b.toOwnedSlice();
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
    // Fast single-pass path for pure ASCII; falls back to Builder at the first non-ASCII byte.
    const ascii_buf = try allocator.alloc(u8, s.len);
    var non_ascii_idx: ?usize = null;
    for (s, 0..) |c, i| {
        if (c >= utf8.RuneSelf) {
            non_ascii_idx = i;
            break;
        }
        ascii_buf[i] = if (to_upper) std.ascii.toUpper(c) else std.ascii.toLower(c);
    }
    const start_idx = non_ascii_idx orelse return ascii_buf;

    var b = Builder.init(allocator);
    defer b.deinit();
    {
        defer allocator.free(ascii_buf);
        _ = try b.writeString(ascii_buf[0..start_idx]);
    }
    var enc_buf: [utf8.UTFMax]u8 = undefined;

    var i: usize = start_idx;
    while (i < s.len) {
        // Fast path: convert ASCII bytes without UTF-8 decoding.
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
    return b.toOwnedSlice();
}

/// Returns a copy of `s` with each run of invalid UTF-8 byte sequences replaced by `replacement`.
pub fn toValidUTF8(allocator: Allocator, s: []const u8, replacement: []const u8) Allocator.Error![]u8 {
    var b = Builder.init(allocator);
    defer b.deinit();

    var invalid = false;
    var valid_start: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        // Fast path: skip UTF-8 decoding for ASCII bytes and flush valid runs in bulk.
        if (s[i] < utf8.RuneSelf) {
            invalid = false;
            i += 1;
            continue;
        }
        const d = utf8.decodeRune(s[i..]);
        if (d.rune == utf8.RuneError and d.size == 1) {
            if (i > valid_start) {
                _ = try b.writeString(s[valid_start..i]);
            }
            if (!invalid) {
                invalid = true;
                _ = try b.writeString(replacement);
            }
            i += 1;
            valid_start = i;
            continue;
        }
        invalid = false;
        i += d.size;
    }
    if (s.len > valid_start) {
        _ = try b.writeString(s[valid_start..]);
    }
    return b.toOwnedSlice();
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

test "strings indexRune, containsRune, indexByte, lastIndexByte, lastIndexAny, compare" {
    const testing = std.testing;

    try testing.expect(containsRune("hello 世界", '世'));
    try testing.expect(!containsRune("hello 世界", 'x'));
    try testing.expectEqual(@as(?usize, 6), indexRune("hello 世界", '世'));
    try testing.expectEqual(@as(?usize, 1), indexRune("hello", 'e'));
    try testing.expect(indexRune("hello", 'z') == null);

    try testing.expectEqual(@as(?usize, 1), indexByte("hello", 'e'));
    try testing.expectEqual(@as(?usize, 3), lastIndexByte("hello", 'l'));
    try testing.expect(indexByte("hello", 'z') == null);

    try testing.expectEqual(std.math.Order.lt, compare("abc", "abd"));
    try testing.expectEqual(std.math.Order.eq, compare("abc", "abc"));
    try testing.expectEqual(std.math.Order.gt, compare("abd", "abc"));

    try testing.expectEqual(@as(?usize, 12), lastIndexAny("hello世界!?", "!?"));
    try testing.expect(lastIndexAny("hello世界", "xyz") == null);
}

test "strings splitAfter, splitAfterN, and zero-alloc iterators" {
    const testing = std.testing;

    const sa = try splitAfter(testing.allocator, "a,b,", ",");
    defer freeSplit(testing.allocator, sa);
    try testing.expectEqual(@as(usize, 3), sa.len);
    try testing.expectEqualStrings("a,", sa[0]);
    try testing.expectEqualStrings("b,", sa[1]);
    try testing.expectEqualStrings("", sa[2]);

    const san = try splitAfterN(testing.allocator, "a,b,c", ",", 2);
    defer freeSplit(testing.allocator, san);
    try testing.expectEqual(@as(usize, 2), san.len);
    try testing.expectEqualStrings("a,", san[0]);
    try testing.expectEqualStrings("b,c", san[1]);

    // split & splitN consistency on truncated/invalid UTF-8 with empty sep
    const bad_utf8 = [_]u8{ 0xE4, 0xB8, 'a' };
    const sp_bad = try split(testing.allocator, &bad_utf8, "");
    defer freeSplit(testing.allocator, sp_bad);
    const spn_bad = try splitN(testing.allocator, &bad_utf8, "", 10);
    defer freeSplit(testing.allocator, spn_bad);
    try testing.expectEqual(sp_bad.len, spn_bad.len);
    for (sp_bad, spn_bad) |a, b| {
        try testing.expectEqualStrings(a, b);
    }

    var sit = splitSeq("a,b,", ",");
    try testing.expectEqualStrings("a", sit.next().?);
    try testing.expectEqualStrings("b", sit.next().?);
    try testing.expectEqualStrings("", sit.next().?);
    try testing.expect(sit.next() == null);

    var sit_empty = splitSeq("a你", "");
    try testing.expectEqualStrings("a", sit_empty.next().?);
    try testing.expectEqualStrings("你", sit_empty.next().?);
    try testing.expect(sit_empty.next() == null);

    var sait = splitAfterSeq("a,b,", ",");
    try testing.expectEqualStrings("a,", sait.next().?);
    try testing.expectEqualStrings("b,", sait.next().?);
    try testing.expectEqualStrings("", sait.next().?);
    try testing.expect(sait.next() == null);

    var fit = fieldsSeq("  foo\tbar\u{3000}baz  ");
    try testing.expectEqualStrings("foo", fit.next().?);
    try testing.expectEqualStrings("bar", fit.next().?);
    try testing.expectEqualStrings("baz", fit.next().?);
    try testing.expect(fit.next() == null);
}

test "strings equalFold Unicode orbits including Kelvin and Greek sigma" {
    const testing = std.testing;

    try testing.expect(equalFold("kelvin", "\u{212A}ELVIN"));
    try testing.expect(equalFold("ς", "σ"));
    try testing.expect(equalFold("Σ", "ς"));
    try testing.expect(!equalFold("kelvin", "kelvinx"));
}

test "strings toValidUTF8, replace, mapCase, and Replacer fast paths" {
    const testing = std.testing;

    const valid_str = try toValidUTF8(testing.allocator, "a\xff\xfeb\x80c", "?");
    defer testing.allocator.free(valid_str);
    try testing.expectEqualStrings("a?b?c", valid_str);

    const valid_mixed = try toValidUTF8(testing.allocator, "hello世界\xff\xfetail", "?");
    defer testing.allocator.free(valid_mixed);
    try testing.expectEqualStrings("hello世界?tail", valid_mixed);

    const rep = try replace(testing.allocator, "a-b-c", "-", "+", 1);
    defer testing.allocator.free(rep);
    try testing.expectEqualStrings("a+b-c", rep);

    const up = try toUpper(testing.allocator, "café");
    defer testing.allocator.free(up);
    try testing.expectEqualStrings("CAFÉ", up);

    const low_ascii = try toLower(testing.allocator, "HELLO_WORLD");
    defer testing.allocator.free(low_ascii);
    try testing.expectEqualStrings("hello_world", low_ascii);

    const noop_replacer = Replacer.init(&.{.{ .old = "", .new = "x" }});
    const noop_out = try noop_replacer.replace(testing.allocator, "unchanged");
    defer testing.allocator.free(noop_out);
    try testing.expectEqualStrings("unchanged", noop_out);
}

test {
    _ = builder;
    _ = reader;
}
