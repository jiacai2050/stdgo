//! Package testing/iotest implements Readers and Writers useful mainly for testing.
//!
//! Provides fault injection, byte-by-byte chunking, timeout simulation,
//! and truncation wrappers around standard stream abstractions.

const std = @import("std");
pub const Reader = std.Io.Reader;
pub const Writer = std.Io.Writer;

/// ErrReader returns an io.Reader that always returns ReadFailed (simulating an I/O read failure).
pub const ErrReader = struct {
    err: anyerror,
    reader_inst: std.Io.Reader = undefined,

    /// Initializes a new ErrReader that always fails with the given error.
    pub fn init(err: anyerror) ErrReader {
        return .{ .err = err };
    }

    /// Reader returns the underlying std.Io.Reader interface.
    pub fn reader(self: *ErrReader) *Reader {
        self.reader_inst = .{
            .buffer = &.{},
            .seek = 0,
            .end = 0,
            .vtable = &.{
                .stream = streamImpl,
            },
        };
        return &self.reader_inst;
    }

    fn streamImpl(
        _: *std.Io.Reader,
        _: *std.Io.Writer,
        _: std.Io.Limit,
    ) std.Io.Reader.StreamError!usize {
        return error.ReadFailed;
    }
};

/// OneByteReader returns a Reader that reads at most 1 byte per call from r,
/// forcing callers to loop rather than assuming large contiguous reads.
pub const OneByteReader = struct {
    r: *Reader,
    reader_inst: std.Io.Reader = undefined,

    /// Initializes a new OneByteReader wrapping r.
    pub fn init(r: *Reader) OneByteReader {
        return .{ .r = r };
    }

    /// Reader returns the underlying std.Io.Reader interface.
    pub fn reader(self: *OneByteReader) *Reader {
        self.reader_inst = .{
            .buffer = &.{},
            .seek = 0,
            .end = 0,
            .vtable = &.{
                .stream = streamImpl,
            },
        };
        return &self.reader_inst;
    }

    fn streamImpl(
        r: *std.Io.Reader,
        w: *std.Io.Writer,
        limit: std.Io.Limit,
    ) std.Io.Reader.StreamError!usize {
        if (@backingInt(limit) == 0) return 0;
        const self: *OneByteReader = @alignCast(@fieldParentPtr("reader_inst", r));
        return try self.r.stream(w, .limited(1));
    }
};

/// HalfReader returns a Reader that reads at most half of the requested bytes per call.
pub const HalfReader = struct {
    r: *Reader,
    reader_inst: std.Io.Reader = undefined,

    /// Initializes a new HalfReader wrapping r.
    pub fn init(r: *Reader) HalfReader {
        return .{ .r = r };
    }

    /// Reader returns the underlying std.Io.Reader interface.
    pub fn reader(self: *HalfReader) *Reader {
        self.reader_inst = .{
            .buffer = &.{},
            .seek = 0,
            .end = 0,
            .vtable = &.{
                .stream = streamImpl,
            },
        };
        return &self.reader_inst;
    }

    fn streamImpl(
        r: *std.Io.Reader,
        w: *std.Io.Writer,
        limit: std.Io.Limit,
    ) std.Io.Reader.StreamError!usize {
        const max_bytes = @backingInt(limit);
        if (max_bytes == 0) return 0;
        const self: *HalfReader = @alignCast(@fieldParentPtr("reader_inst", r));
        const half = if (max_bytes <= 1) 1 else max_bytes / 2;
        return try self.r.stream(w, .limited(half));
    }
};

/// TimeoutReader returns a Reader that returns ReadFailed (timeout) on the second read call,
/// testing client resilience to interrupted or timed-out network streams.
pub const TimeoutReader = struct {
    r: *Reader,
    count: usize = 0,
    timed_out: bool = false,
    reader_inst: std.Io.Reader = undefined,

    /// Initializes a new TimeoutReader wrapping r.
    pub fn init(r: *Reader) TimeoutReader {
        return .{ .r = r };
    }

    /// Reader returns the underlying std.Io.Reader interface.
    pub fn reader(self: *TimeoutReader) *Reader {
        self.reader_inst = .{
            .buffer = &.{},
            .seek = 0,
            .end = 0,
            .vtable = &.{
                .stream = streamImpl,
            },
        };
        return &self.reader_inst;
    }

    fn streamImpl(
        r: *std.Io.Reader,
        w: *std.Io.Writer,
        limit: std.Io.Limit,
    ) std.Io.Reader.StreamError!usize {
        const self: *TimeoutReader = @alignCast(@fieldParentPtr("reader_inst", r));
        self.count += 1;
        if (self.count >= 2) {
            self.timed_out = true;
            return error.ReadFailed;
        }
        return try self.r.stream(w, limit);
    }
};

/// TruncateWriter returns a Writer that writes at most n bytes to w before silently
/// discarding the rest.
pub const TruncateWriter = struct {
    w: *Writer,
    remaining: usize,
    writer_inst: std.Io.Writer = undefined,

    /// Initializes a new TruncateWriter wrapping w with an n-byte cap.
    pub fn init(w: *Writer, n: usize) TruncateWriter {
        return .{ .w = w, .remaining = n };
    }

    /// Writer returns the underlying std.Io.Writer interface.
    pub fn writer(self: *TruncateWriter) *Writer {
        self.writer_inst = .{
            .buffer = &.{},
            .end = 0,
            .vtable = &.{
                .drain = drainImpl,
            },
        };
        return &self.writer_inst;
    }

    fn drainImpl(
        w: *std.Io.Writer,
        data: []const []const u8,
        splat: usize,
    ) std.Io.Writer.Error!usize {
        const self: *TruncateWriter = @alignCast(@fieldParentPtr("writer_inst", w));
        var written: usize = 0;
        if (data.len > 1) {
            for (data[0 .. data.len - 1]) |chunk| {
                if (self.remaining > 0) {
                    const to_write = @min(self.remaining, chunk.len);
                    try self.w.writeAll(chunk[0..to_write]);
                    self.remaining -= to_write;
                }
                written += chunk.len;
            }
        }
        if (data.len > 0 and splat > 0) {
            const last = data[data.len - 1];
            if (last.len > 0) {
                var reps_left = splat;
                while (reps_left > 0 and self.remaining > 0) : (reps_left -= 1) {
                    const to_write = @min(self.remaining, last.len);
                    try self.w.writeAll(last[0..to_write]);
                    self.remaining -= to_write;
                }
                written += last.len * splat;
            }
        }
        return written;
    }
};

test "iotest ErrReader" {
    const testing = std.testing;

    var er = ErrReader.init(error.DiskFailure);
    var r = er.reader();
    var buf: [16]u8 = undefined;
    const res = r.readSliceShort(&buf);
    try testing.expectError(error.ReadFailed, res);
}

test "iotest OneByteReader and HalfReader" {
    const testing = std.testing;

    const msg = "ABCDEFGHIJ"; // 10 bytes
    var src = std.Io.Reader.fixed(msg);
    var one_byte = OneByteReader.init(&src);
    var obr = one_byte.reader();

    var buf: [16]u8 = undefined;
    var dst = std.Io.Writer.fixed(&buf);
    const n1 = try obr.stream(&dst, .unlimited);
    try testing.expectEqual(@as(usize, 1), n1);
    try testing.expectEqual(@as(u8, 'A'), buf[0]);

    // Test HalfReader
    var src2 = std.Io.Reader.fixed(msg);
    var half = HalfReader.init(&src2);
    var hr = half.reader();

    var buf2: [16]u8 = undefined;
    var dst2 = std.Io.Writer.fixed(&buf2);
    // Requesting up to 8 bytes, HalfReader should transfer at most 4 bytes
    const n2 = try hr.stream(&dst2, .limited(8));
    try testing.expect(n2 <= 4);
    try testing.expectEqualStrings(msg[0..n2], buf2[0..n2]);
}

/// Errors returned by `testReader` when a `std.Io.Reader` violates the Reader contract
/// or produces bytes that do not match the expected content.
pub const TestReaderError = error{
    /// A zero-length read returned a non-zero byte count.
    ZeroReadReturnedData,
    /// Reading again after reaching EOF returned data instead of 0.
    DataAfterEof,
    /// The complete byte sequence read did not match `expected`.
    ContentMismatch,
};

/// Tests that `r` behaves correctly as a `std.Io.Reader` and yields exactly `expected`
/// (equivalent to Go's `iotest.TestReader`).
///
/// Exercises zero-length reads, varying short buffer sizes (1, 3, 7, 64 bytes), and
/// repeated reads after EOF.
pub fn testReader(
    allocator: std.mem.Allocator,
    r: *std.Io.Reader,
    expected: []const u8,
) (TestReaderError || std.Io.Reader.Error || std.mem.Allocator.Error)!void {
    // 1. A zero-byte read must return 0 without consuming data.
    var empty: [0]u8 = .{};
    if (try r.readSliceShort(&empty) != 0) {
        return error.ZeroReadReturnedData;
    }

    // 2. Read through EOF using alternating small chunk sizes.
    var collected = std.ArrayList(u8).empty;
    defer collected.deinit(allocator);

    const chunk_sizes = [_]usize{ 1, 3, 7, 64 };
    var scratch: [64]u8 = undefined;
    var step: usize = 0;

    while (true) : (step += 1) {
        const size = chunk_sizes[step % chunk_sizes.len];
        const n = try r.readSliceShort(scratch[0..size]);
        if (n == 0) break;
        try collected.appendSlice(allocator, scratch[0..n]);
    }

    // 3. Subsequent reads after EOF must continue returning 0.
    for (0..2) |_| {
        if (try r.readSliceShort(scratch[0..8]) != 0) {
            return error.DataAfterEof;
        }
    }

    if (!std.mem.eql(u8, collected.items, expected)) {
        return error.ContentMismatch;
    }
}

test "iotest TimeoutReader and TruncateWriter" {
    const testing = std.testing;

    const msg = "hello world";
    var src = std.Io.Reader.fixed(msg);
    var tr = TimeoutReader.init(&src);
    var r = tr.reader();

    var buf: [4]u8 = undefined;
    const n1 = try r.readSliceShort(&buf);
    try testing.expectEqual(@as(usize, 4), n1);

    // Second read must return error.ReadFailed and set timed_out flag
    const res = r.readSliceShort(&buf);
    try testing.expectError(error.ReadFailed, res);
    try testing.expect(tr.timed_out);

    // TruncateWriter test
    var out_buf: [32]u8 = undefined;
    var dst = std.Io.Writer.fixed(&out_buf);
    var tw = TruncateWriter.init(&dst, 5);
    var w = tw.writer();

    try w.writeAll("hello world");
    try testing.expectEqualStrings("hello", dst.buffered());

    // Verify splat handling and zero-limit reader behavior.
    var splat_buf: [16]u8 = undefined;
    var splat_dst = std.Io.Writer.fixed(&splat_buf);
    var tw2 = TruncateWriter.init(&splat_dst, 5);
    var w2 = tw2.writer();
    try w2.splatByteAll('x', 8);
    try testing.expectEqualStrings("xxxxx", splat_dst.buffered());

    var src_zero = std.Io.Reader.fixed("abc");
    var obr_zero = OneByteReader.init(&src_zero);
    var hr_zero = HalfReader.init(&src_zero);
    var zbuf: [4]u8 = undefined;
    var zdst = std.Io.Writer.fixed(&zbuf);
    try testing.expectEqual(@as(usize, 0), try obr_zero.reader().stream(&zdst, .limited(0)));
    try testing.expectEqual(@as(usize, 0), try hr_zero.reader().stream(&zdst, .limited(0)));
}

test "iotest testReader" {
    const testing = std.testing;
    const payload = "The quick brown fox jumps over the lazy dog 0123456789!";

    // Standard fixed reader
    var r1 = std.Io.Reader.fixed(payload);
    try testReader(testing.allocator, &r1, payload);

    // OneByteReader wrapping fixed reader
    var src = std.Io.Reader.fixed(payload);
    var obr = OneByteReader.init(&src);
    try testReader(testing.allocator, obr.reader(), payload);

    // ContentMismatch detection
    var r2 = std.Io.Reader.fixed("actual");
    try testing.expectError(error.ContentMismatch, testReader(testing.allocator, &r2, "expected"));
}
