//! HTTP Methods conforming to Go's net/http.
pub const Method = enum {
    GET,
    HEAD,
    POST,
    PUT,
    PATCH,
    DELETE,
    CONNECT,
    OPTIONS,
    TRACE,

    pub fn asString(self: Method) []const u8 {
        return @tagName(self);
    }
};
