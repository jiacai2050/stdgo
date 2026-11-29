//! HTTP Response status line and headers parser.
const std = @import("std");
const strings = @import("../../strings.zig");
const Header = @import("header.zig").Header;
const isValidTokenChar = @import("header.zig").isValidTokenChar;
const Status = @import("status.zig").Status;

pub const ResponseHead = struct {
    status: Status,
    status_code: u16,
    proto: []const u8,
    headers: Header,
    head_bytes: usize,
};

pub fn parseResponseHead(allocator: std.mem.Allocator, buf: []const u8) !ResponseHead {
    const end_of_headers = strings.index(buf, "\r\n\r\n") orelse {
        return error.IncompleteHeaders;
    };
    const header_slice = buf[0..end_of_headers];

    var line_iter = std.mem.splitSequence(u8, header_slice, "\r\n");
    const status_line = line_iter.next() orelse return error.MalformedStatusLine;

    // e.g. "HTTP/1.1 200 OK"
    var part_iter = std.mem.splitScalar(u8, status_line, ' ');
    const proto = part_iter.next() orelse return error.MalformedStatusLine;
    if (!strings.hasPrefix(proto, "HTTP/")) return error.MalformedStatusLine;
    const code_str = part_iter.next() orelse return error.MalformedStatusLine;
    if (code_str.len != 3) return error.MalformedStatusCode;

    const code = std.fmt.parseInt(u16, code_str, 10) catch return error.MalformedStatusCode;
    if (code < 100 or code > 999) return error.MalformedStatusCode;
    const status: Status = @fromBackingInt(@intCast(code));

    var headers = Header.init(allocator);
    errdefer headers.deinit();

    while (line_iter.next()) |line| {
        if (line.len == 0) continue;
        const kv = strings.cut(line, ":") orelse return error.MalformedHeaderLine;
        const name = kv.before;
        if (name.len == 0) return error.MalformedHeaderName;
        for (name) |c| {
            if (!isValidTokenChar(c)) return error.MalformedHeaderName;
        }

        const val = strings.trim(kv.after, " \t");
        try headers.add(name, val);
    }

    return ResponseHead{
        .status = status,
        .status_code = code,
        .proto = proto,
        .headers = headers,
        .head_bytes = end_of_headers + 4,
    };
}

test "parseResponseHead trims trailing OWS and validates status line" {
    const testing = std.testing;

    var head = try parseResponseHead(
        testing.allocator,
        "HTTP/1.1 200 OK\r\nContent-Encoding:  gzip \t \r\nX-Test: val  \r\n\r\n",
    );
    defer head.headers.deinit();
    try testing.expectEqualStrings("gzip", head.headers.get("Content-Encoding").?);
    try testing.expectEqualStrings("val", head.headers.get("X-Test").?);

    try testing.expectError(
        error.MalformedStatusLine,
        parseResponseHead(testing.allocator, "NOTHTTP 200 OK\r\n\r\n"),
    );
    try testing.expectError(
        error.MalformedStatusCode,
        parseResponseHead(testing.allocator, "HTTP/1.1 99 Bad\r\n\r\n"),
    );
}
