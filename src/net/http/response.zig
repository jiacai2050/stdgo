//! HTTP Response representation conforming to Go's net/http Response.
const std = @import("std");
const strings = @import("../../strings.zig");
const Header = @import("header.zig").Header;
const Status = @import("status.zig").Status;
const HttpConn = @import("conn.zig").HttpConn;
const ConnPool = @import("pool.zig").ConnPool;
const io_mod = @import("../../io.zig");
const flate = std.compress.flate;

pub const BodyMode = enum {
    fixed,
    chunked,
    close_eof,
};

pub const GzipState = struct {
    bridge_reader: std.Io.Reader,
    decompress: flate.Decompress,
    window: []u8,
    input_buf: [4096]u8,
    parent: *ResponseBodyReader,

    pub const bridge_vtable: std.Io.Reader.VTable = .{
        .stream = bridgeStream,
    };

    fn bridgeStream(
        r: *std.Io.Reader,
        w: *std.Io.Writer,
        limit: std.Io.Limit,
    ) std.Io.Reader.StreamError!usize {
        const state: *GzipState = @fieldParentPtr("bridge_reader", r);
        var tmp: [4096]u8 = undefined;
        const max_len = if (limit == .unlimited) tmp.len else @min(tmp.len, @backingInt(limit));
        const n = state.parent.readRaw(tmp[0..max_len]) catch |err| {
            state.parent.read_err = err;
            return error.ReadFailed;
        };
        if (n == 0) return error.EndOfStream;
        w.writeAll(tmp[0..n]) catch return error.WriteFailed;
        return n;
    }
};

pub const ResponseBodyReader = struct {
    io: std.Io,
    conn: *HttpConn,
    mode: BodyMode,
    remaining_bytes: u64 = 0,
    chunk_remaining: usize = 0,
    raw_eof: bool = false,
    eof_reached: bool = false,
    leftover: []const u8,
    leftover_pos: usize = 0,
    gzip_state: ?*GzipState = null,
    /// Preallocated reader interface storage, populated when `reader()` is called.
    /// Do not access this field directly before calling `reader()`.
    interface: std.Io.Reader = undefined,
    read_err: ?anyerror = null,

    pub fn init(
        io: std.Io,
        conn: *HttpConn,
        mode: BodyMode,
        content_length: u64,
        leftover: []const u8,
    ) ResponseBodyReader {
        return .{
            .io = io,
            .conn = conn,
            .mode = mode,
            .remaining_bytes = content_length,
            .raw_eof = false,
            .eof_reached = false,
            .leftover = leftover,
            .leftover_pos = 0,
            .gzip_state = null,
            .interface = undefined,
            .read_err = null,
        };
    }

    /// Returns a `std.Io.Reader` over the body that buffers into `buffer`.
    /// Calling it again discards any bytes buffered by the previous reader.
    /// When a read fails with `error.ReadFailed`, the cause is stored in `read_err`.
    pub fn reader(self: *ResponseBodyReader, buffer: []u8) *io_mod.Reader {
        self.interface = .{
            .vtable = &reader_vtable,
            .buffer = buffer,
            .seek = 0,
            .end = 0,
        };
        return &self.interface;
    }

    const reader_vtable: std.Io.Reader.VTable = .{ .stream = stream };

    fn stream(
        r: *std.Io.Reader,
        w: *std.Io.Writer,
        limit: std.Io.Limit,
    ) std.Io.Reader.StreamError!usize {
        const self: *ResponseBodyReader = @fieldParentPtr("interface", r);
        // Writers with an empty buffer (e.g. hash writers) only accept bytes
        // through `drain`, so read into scratch space and forward them.
        if (w.buffer.len == 0) {
            var tmp: [4096]u8 = undefined;
            const n = self.read(limit.slice(&tmp)) catch |err| {
                self.read_err = err;
                return error.ReadFailed;
            };
            if (n == 0) return error.EndOfStream;
            try w.writeAll(tmp[0..n]);
            return n;
        }
        const dest = limit.slice(try w.writableSliceGreedy(1));
        const n = self.read(dest) catch |err| {
            self.read_err = err;
            return error.ReadFailed;
        };
        if (n == 0) return error.EndOfStream;
        w.advance(n);
        return n;
    }

    pub fn enableGzip(self: *ResponseBodyReader, allocator: std.mem.Allocator) !void {
        const state = try allocator.create(GzipState);
        errdefer allocator.destroy(state);

        const win = try allocator.alloc(u8, flate.max_window_len);
        errdefer allocator.free(win);

        state.window = win;
        state.parent = self;

        const n = try self.readRaw(&state.input_buf);
        state.bridge_reader = .{
            .vtable = &GzipState.bridge_vtable,
            .buffer = &state.input_buf,
            .seek = 0,
            .end = n,
        };
        state.decompress = flate.Decompress.init(&state.bridge_reader, .gzip, win);

        self.gzip_state = state;
        self.eof_reached = false;
    }

    pub fn read(self: *ResponseBodyReader, buf: []u8) anyerror!usize {
        if (self.eof_reached or buf.len == 0) return 0;
        if (self.read_err) |err| return err;
        return self.readInner(buf) catch |err| {
            self.read_err = err;
            return err;
        };
    }

    fn readInner(self: *ResponseBodyReader, buf: []u8) anyerror!usize {
        try self.conn.checkDeadline();
        if (self.gzip_state) |state| {
            const n = state.decompress.reader.readSliceShort(buf) catch |err| {
                return self.read_err orelse err;
            };
            if (n == 0) {
                self.eof_reached = true;
            }
            return n;
        }
        if (self.raw_eof) {
            self.eof_reached = true;
            return 0;
        }
        const n = try self.readRaw(buf);
        if (n == 0) {
            self.eof_reached = true;
        }
        return n;
    }

    pub fn readRaw(self: *ResponseBodyReader, buf: []u8) !usize {
        if (self.raw_eof or buf.len == 0) return 0;

        switch (self.mode) {
            .fixed => {
                if (self.remaining_bytes == 0) {
                    self.raw_eof = true;
                    return 0;
                }
                const to_read = @min(buf.len, self.remaining_bytes);
                const n = try self.readDirect(buf[0..to_read]);
                if (n == 0) {
                    return error.UnexpectedEof;
                }
                self.remaining_bytes -= n;
                if (self.remaining_bytes == 0) {
                    self.raw_eof = true;
                }
                return n;
            },
            .close_eof => {
                const n = try self.readDirect(buf);
                if (n == 0) {
                    self.raw_eof = true;
                }
                return n;
            },
            .chunked => {
                while (self.chunk_remaining == 0) {
                    const chunk_size = try self.readChunkHeader();
                    if (chunk_size == 0) {
                        try self.consumeChunkTrailers();
                        self.raw_eof = true;
                        return 0;
                    }
                    self.chunk_remaining = chunk_size;
                }

                const to_read = @min(buf.len, self.chunk_remaining);
                const n = try self.readDirect(buf[0..to_read]);
                if (n == 0) {
                    return error.UnexpectedEof;
                }
                self.chunk_remaining -= n;
                if (self.chunk_remaining == 0) {
                    try self.consumeCrlf();
                }
                return n;
            },
        }
    }

    fn readDirect(self: *ResponseBodyReader, buf: []u8) !usize {
        if (self.leftover_pos < self.leftover.len) {
            const avail = self.leftover.len - self.leftover_pos;
            const n = @min(avail, buf.len);
            @memcpy(buf[0..n], self.leftover[self.leftover_pos .. self.leftover_pos + n]);
            self.leftover_pos += n;
            return n;
        }

        return self.conn.read(buf);
    }

    fn readByte(self: *ResponseBodyReader) !u8 {
        var b: [1]u8 = undefined;
        const n = try self.readDirect(&b);
        if (n == 0) return error.UnexpectedEof;
        return b[0];
    }

    fn consumeCrlf(self: *ResponseBodyReader) !void {
        const c1 = try self.readByte();
        const c2 = try self.readByte();
        if (c1 != '\r' or c2 != '\n') return error.MalformedChunk;
    }

    fn consumeChunkTrailers(self: *ResponseBodyReader) !void {
        const max_trailer_lines: usize = 128;
        const max_line_len: usize = 8192;
        var lines: usize = 0;
        while (lines < max_trailer_lines) : (lines += 1) {
            var line_len: usize = 0;
            while (line_len < max_line_len) : (line_len += 1) {
                const c = try self.readByte();
                if (c == '\r') {
                    const lf = try self.readByte();
                    if (lf != '\n') return error.MalformedChunk;
                    if (line_len == 0) return;
                    break;
                }
            } else {
                return error.ChunkHeaderTooLarge;
            }
        }
        return error.MalformedChunk;
    }

    fn readChunkHeader(self: *ResponseBodyReader) !usize {
        var hex_buf: [16]u8 = undefined;
        var hex_len: usize = 0;

        while (true) {
            const b = try self.readByte();
            if (b == '\r') {
                const lf = try self.readByte();
                if (lf != '\n') return error.MalformedChunkHeader;
                break;
            }
            if (b == ';') {
                const chunk_extension_bytes_max: usize = 1024;
                var ext_len: usize = 0;
                while (ext_len < chunk_extension_bytes_max) : (ext_len += 1) {
                    const ext_b = try self.readByte();
                    if (ext_b == '\r') {
                        const lf = try self.readByte();
                        if (lf != '\n') return error.MalformedChunkHeader;
                        break;
                    }
                } else {
                    return error.ChunkHeaderTooLarge;
                }
                break;
            }
            if (hex_len < hex_buf.len) {
                hex_buf[hex_len] = b;
                hex_len += 1;
            } else {
                return error.ChunkHeaderTooLarge;
            }
        }

        const trimmed = strings.trim(hex_buf[0..hex_len], " \t");
        return std.fmt.parseInt(usize, trimmed, 16) catch error.MalformedChunkSize;
    }
};

pub const Response = struct {
    allocator: std.mem.Allocator,
    status: Status,
    status_code: u16,
    proto: []const u8,
    header: Header,
    body: *ResponseBodyReader,
    conn: *HttpConn,
    pool: ?*ConnPool = null,
    pool_host: ?[]const u8 = null,
    pool_port: u16 = 0,
    can_keep_alive: bool = false,
    closed: bool = false,
    raw_head: []const u8,
    uncompressed: bool = false,

    /// Returns a `std.Io.Reader` over the body that buffers into `buffer`.
    /// See `ResponseBodyReader.reader`.
    pub fn reader(self: *Response, buffer: []u8) *io_mod.Reader {
        return self.body.reader(buffer);
    }

    pub fn close(self: *Response) void {
        if (self.closed) return;
        self.closed = true;

        if (self.body.gzip_state) |state| {
            self.allocator.free(state.window);
            self.allocator.destroy(state);
            self.body.gzip_state = null;
        }

        const body_ptr = self.body;

        if (self.pool) |pool| {
            if (self.can_keep_alive and self.pool_host != null) {
                // If raw EOF not yet reached, drain remaining small fixed-size body
                // so the connection can be safely reused.
                const is_drainable = !body_ptr.raw_eof and
                    body_ptr.read_err == null and
                    body_ptr.mode == .fixed and
                    body_ptr.remaining_bytes <= 16 * 1024;
                if (is_drainable) {
                    var drain_buf: [1024]u8 = undefined;
                    while (!body_ptr.raw_eof) {
                        const n = body_ptr.readRaw(&drain_buf) catch |err| {
                            body_ptr.read_err = err;
                            break;
                        };
                        if (n == 0) break;
                    }
                }

                if (body_ptr.raw_eof and body_ptr.read_err == null) {
                    pool.release(
                        body_ptr.io,
                        self.pool_host.?,
                        self.pool_port,
                        self.conn.is_tls,
                        self.conn,
                    );
                    if (self.pool_host) |h| {
                        self.allocator.free(h);
                    }
                    self.allocator.destroy(body_ptr);
                    self.header.deinit();
                    self.allocator.free(self.raw_head);
                    return;
                }
            }
        }

        self.conn.close(body_ptr.io);
        self.allocator.destroy(self.conn);
        self.allocator.destroy(body_ptr);

        if (self.pool_host) |h| {
            self.allocator.free(h);
        }
        self.header.deinit();
        self.allocator.free(self.raw_head);
    }

    pub fn readAllAlloc(self: *Response, max_size: usize) ![]u8 {
        var list = std.ArrayListUnmanaged(u8).empty;
        errdefer list.deinit(self.allocator);

        var buf: [4096]u8 = undefined;
        while (true) {
            const n = try self.body.read(&buf);
            if (n == 0) break;
            if (list.items.len + n > max_size) return error.ResponseTooLarge;
            try list.appendSlice(self.allocator, buf[0..n]);
        }
        return list.toOwnedSlice(self.allocator);
    }

    pub fn cookies(
        self: *const Response,
        allocator: std.mem.Allocator,
    ) ![]@import("cookie.zig").Cookie {
        var list = std.ArrayListUnmanaged(@import("cookie.zig").Cookie).empty;
        errdefer list.deinit(allocator);

        for (self.header.entries.items) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.name, "Set-Cookie")) {
                if (@import("cookie.zig").parseSetCookie(entry.value)) |c| {
                    try list.append(allocator, c);
                }
            }
        }
        return list.toOwnedSlice(allocator);
    }

    /// location returns the URL of the response's "Location" header, if present.
    pub fn location(self: *const Response) ?[]const u8 {
        return self.header.get("Location");
    }

    /// locationUrl parses the response's "Location" header as a URL.
    pub fn locationUrl(self: *const Response) !?@import("../url.zig").URL {
        if (self.location()) |loc| {
            return try @import("../url.zig").parse(loc);
        }
        return null;
    }
};

test "ResponseBodyReader.reader reads fixed and chunked bodies" {
    const testing = std.testing;
    const io = testing.io;
    var conn: HttpConn = undefined;
    conn.stream_reader = .init(io, undefined, &.{}, .none);
    var buf: [4]u8 = undefined;
    var out: [64]u8 = undefined;

    // The whole body is in `leftover`, so the connection is never read.
    var fixed = ResponseBodyReader.init(io, &conn, .fixed, 11, "hello worldEXTRA");
    const fixed_len = try fixed.reader(&buf).readSliceShort(&out);
    try testing.expectEqualStrings("hello world", out[0..fixed_len]);

    const chunked_payload = "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n";
    var chunked = ResponseBodyReader.init(io, &conn, .chunked, 0, chunked_payload);
    const r = chunked.reader(&buf);
    try testing.expectEqualStrings("hel", try r.take(3));
    const chunked_len = try r.readSliceShort(&out);
    try testing.expectEqualStrings("lo world", out[0..chunked_len]);
    try testing.expectError(error.EndOfStream, r.takeByte());
}

test "ResponseBodyReader.reader streams into writers with an empty buffer" {
    const testing = std.testing;
    const io = testing.io;
    var conn: HttpConn = undefined;
    conn.stream_reader = .init(io, undefined, &.{}, .none);
    const Digest = @import("../../crypto/sha256.zig").Digest;
    var buf: [4]u8 = undefined;

    const chunked_data = "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n";
    var body = ResponseBodyReader.init(io, &conn, .chunked, 0, chunked_data);
    var digest = Digest.init();
    const n = try body.reader(&buf).streamRemaining(digest.writer());
    try testing.expectEqual(@as(usize, 11), n);

    var got: [32]u8 = undefined;
    digest.sum(&got);
    var want: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("hello world", &want, .{});
    try testing.expectEqualSlices(u8, &want, &got);
}

test "ResponseBodyReader skips chunked trailers and detects premature EOF" {
    const testing = std.testing;
    const io = testing.io;
    var conn: HttpConn = undefined;
    conn.stream_reader = .init(io, undefined, &.{}, .none);
    var out: [64]u8 = undefined;

    const with_trailers = "5\r\nhello\r\n0\r\nX-Trailer: val\r\nX-Two: 2\r\n\r\n";
    var chunked = ResponseBodyReader.init(io, &conn, .chunked, 0, with_trailers);
    const n1 = try chunked.readRaw(&out);
    try testing.expectEqualStrings("hello", out[0..n1]);
    try testing.expectEqual(@as(usize, 0), try chunked.readRaw(&out));
    try testing.expect(chunked.raw_eof);
}
