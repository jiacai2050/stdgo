const std = @import("std");
const bytes = @import("../bytes.zig");
const utf8 = @import("../unicode/utf8.zig");
const Allocator = std.mem.Allocator;

/// A Unicode code point (`u21`), equivalent to Go's built-in `rune` type.
const Rune = utf8.Rune;

/// Builder is used to efficiently build a string using write methods.
/// Small strings (<= 64 bytes) stay in an inline stack buffer without heap allocation.
pub const Builder = struct {
    buf: bytes.Buffer,

    /// Initializes a new empty Builder backed by `allocator`.
    pub fn init(allocator: Allocator) Builder {
        return .{
            .buf = bytes.Buffer.init(allocator),
        };
    }

    /// Releases any heap memory owned by the Builder.
    pub fn deinit(self: *Builder) void {
        self.buf.deinit();
    }

    /// Appends the contents of `p` to the Builder's buffer and returns `p.len`.
    pub fn write(self: *Builder, p: []const u8) Allocator.Error!usize {
        return self.buf.write(p);
    }

    /// Appends the contents of `s` to the Builder's buffer and returns `s.len`.
    pub fn writeString(self: *Builder, s: []const u8) Allocator.Error!usize {
        return self.buf.write(s);
    }

    /// Appends a single byte `c` to the Builder's buffer.
    pub fn writeByte(self: *Builder, c: u8) Allocator.Error!void {
        return self.buf.writeByte(c);
    }

    /// Appends the UTF-8 encoding of Unicode code point `r` and returns the number of bytes written.
    /// Invalid code points are encoded as `utf8.RuneError` (`U+FFFD`).
    pub fn writeRune(self: *Builder, r: Rune) Allocator.Error!usize {
        var buf: [utf8.UTFMax]u8 = undefined;
        const n = utf8.encodeRune(&buf, r);
        _ = try self.buf.write(buf[0..n]);
        return n;
    }

    /// Returns a `*std.Io.Writer` interface backed by this Builder for streaming/formatted writes.
    pub fn writer(self: *Builder) *std.Io.Writer {
        return self.buf.writer();
    }

    /// Transfers ownership of the accumulated bytes to the caller as a newly owned slice
    /// and resets the Builder to empty. Caller must free the returned slice with `allocator`.
    pub fn toOwnedSlice(self: *Builder) Allocator.Error![]u8 {
        return self.buf.toOwnedSlice();
    }

    /// Returns the accumulated string slice. Valid until the next mutating call or `deinit()`.
    pub fn string(self: *const Builder) []const u8 {
        return self.buf.string();
    }

    /// Returns the number of accumulated bytes.
    pub fn len(self: *const Builder) usize {
        return self.buf.len();
    }

    /// Returns the capacity of the Builder's underlying byte buffer.
    pub fn cap(self: *const Builder) usize {
        return self.buf.cap();
    }

    /// Resets the Builder to be empty while retaining allocated capacity.
    pub fn reset(self: *Builder) void {
        self.buf.reset();
    }

    /// Grows the Builder's capacity, if necessary, to guarantee space for another `n` bytes.
    pub fn grow(self: *Builder, n: usize) Allocator.Error!void {
        return self.buf.grow(n);
    }
};

test "strings.Builder writeString, writer, toOwnedSlice, and runes" {
    const testing = std.testing;

    var b = Builder.init(testing.allocator);
    defer b.deinit();

    _ = try b.writeString("Hello");
    try b.writeByte(' ');
    try b.writer().print("{s}#{d}", .{ "World", 1 });
    _ = try b.writeRune(0x2728); // ✨ Sparkles rune

    try testing.expectEqualStrings("Hello World#1✨", b.string());
    try testing.expect(b.len() > 13);

    const owned = try b.toOwnedSlice();
    defer testing.allocator.free(owned);
    try testing.expectEqualStrings("Hello World#1✨", owned);
    try testing.expectEqual(@as(usize, 0), b.len());

    b.reset();
    try testing.expectEqual(@as(usize, 0), b.len());
    try testing.expectEqualStrings("", b.string());
}

test "strings.Builder bootstrap avoids heap allocation for <= 64 bytes" {
    const testing = std.testing;
    var failing_alloc = testing.FailingAllocator.init(
        testing.allocator,
        .{ .fail_index = 0 },
    );
    const no_alloc = failing_alloc.allocator();

    var b = Builder.init(no_alloc);
    defer b.deinit();

    _ = try b.writeString("Hello from strings.Builder! ");
    try b.writeByte('@');
    _ = try b.writeRune(0x2728);

    try testing.expect(b.len() <= 64);
    try testing.expectEqualStrings("Hello from strings.Builder! @✨", b.string());
    try testing.expectEqual(@as(usize, 64), b.cap());
}

test "strings.Builder writeRune encodes invalid code point as U+FFFD" {
    const testing = std.testing;
    var b = Builder.init(testing.allocator);
    defer b.deinit();

    const n1 = try b.writeRune(0xD800); // surrogate
    const n2 = try b.writeRune(0x110000); // > MaxRune
    try testing.expectEqual(@as(usize, 3), n1);
    try testing.expectEqual(@as(usize, 3), n2);
    try testing.expectEqualStrings("\u{FFFD}\u{FFFD}", b.string());
}
