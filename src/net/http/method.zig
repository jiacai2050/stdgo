//! HTTP Methods conforming to Go's net/http.
pub const Method = enum {
    get,
    head,
    post,
    put,
    patch,
    delete,
    connect,
    options,
    trace,

    pub fn asString(self: Method) []const u8 {
        return switch (self) {
            .get => "GET",
            .head => "HEAD",
            .post => "POST",
            .put => "PUT",
            .patch => "PATCH",
            .delete => "DELETE",
            .connect => "CONNECT",
            .options => "OPTIONS",
            .trace => "TRACE",
        };
    }
};
