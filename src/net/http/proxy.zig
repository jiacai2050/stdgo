//! HTTP/HTTPS Proxy detection, environment parsing, and proxy authentication.
const std = @import("std");
const base64 = @import("../../encoding/base64.zig");
const strings = @import("../../strings.zig");
const Allocator = std.mem.Allocator;

/// Checks whether `host` (which may include a port like `example.com:8080`) matches NO_PROXY rules.
pub fn isNoProxy(no_proxy: []const u8, host_with_port: []const u8) bool {
    const trimmed_rule = strings.trimSpace(no_proxy);
    if (trimmed_rule.len == 0) return false;
    if (std.mem.eql(u8, trimmed_rule, "*")) return true;

    // Separate host and port (handling bracketed IPv6 literals with or without port)
    var req_host = host_with_port;
    if (strings.cutPrefix(host_with_port, "[")) |after_lb| {
        if (strings.cut(after_lb, "]")) |parts| {
            req_host = parts.before;
        }
    } else if (strings.index(host_with_port, ":")) |first_colon| {
        if (strings.lastIndex(host_with_port, ":").? == first_colon) {
            req_host = host_with_port[0..first_colon];
        }
    }

    var iter = std.mem.splitScalar(u8, no_proxy, ',');
    while (iter.next()) |raw_entry| {
        const entry = strings.trimSpace(raw_entry);
        if (entry.len == 0) continue;
        if (std.mem.eql(u8, entry, "*")) return true;

        // Exact match with full host:port
        if (std.ascii.eqlIgnoreCase(entry, host_with_port)) return true;

        const entry_host = if (strings.hasPrefix(entry, "[") and strings.hasSuffix(entry, "]"))
            entry[1 .. entry.len - 1]
        else
            entry;

        // Exact match with host only
        if (std.ascii.eqlIgnoreCase(entry_host, req_host)) return true;

        // Domain suffix match (e.g. .example.com or example.com matching sub.example.com)
        const domain = strings.trimPrefix(entry_host, ".");
        if (std.ascii.endsWithIgnoreCase(req_host, domain)) {
            if (req_host.len == domain.len) return true;
            if (req_host.len > domain.len and req_host[req_host.len - domain.len - 1] == '.') {
                return true;
            }
        }
    }

    return false;
}

/// Resolves proxy using an explicitly provided std.process.Environ.Map.
pub fn proxyFromEnvWithMap(
    allocator: Allocator,
    scheme: []const u8,
    host: []const u8,
    map: *const std.process.Environ.Map,
) !?[]const u8 {
    const no_proxy = map.get("NO_PROXY") orelse map.get("no_proxy");
    if (no_proxy) |np| {
        if (isNoProxy(np, host)) return null;
    }

    var proxy_val: ?[]const u8 = null;
    const is_https = std.ascii.eqlIgnoreCase(scheme, "https");

    if (is_https) {
        proxy_val = map.get("HTTPS_PROXY") orelse map.get("https_proxy") orelse
            map.get("ALL_PROXY") orelse map.get("all_proxy") orelse
            map.get("HTTP_PROXY") orelse map.get("http_proxy");
    } else {
        proxy_val = map.get("HTTP_PROXY") orelse map.get("http_proxy") orelse
            map.get("ALL_PROXY") orelse map.get("all_proxy");
    }

    if (proxy_val) |p| {
        const trimmed = strings.trimSpace(p);
        if (trimmed.len > 0) {
            return try allocator.dupe(u8, trimmed);
        }
    }
    return null;
}

/// Testable proxy resolver accepting a custom environment lookup function.
pub fn proxyFromEnvWithLookup(
    allocator: Allocator,
    scheme: []const u8,
    host: []const u8,
    lookup: *const fn ([]const u8) ?[]const u8,
) !?[]const u8 {
    const no_proxy = lookup("NO_PROXY") orelse lookup("no_proxy");
    if (no_proxy) |np| {
        if (isNoProxy(np, host)) return null;
    }

    var proxy_val: ?[]const u8 = null;
    const is_https = std.ascii.eqlIgnoreCase(scheme, "https");

    if (is_https) {
        proxy_val = lookup("HTTPS_PROXY") orelse lookup("https_proxy") orelse
            lookup("ALL_PROXY") orelse lookup("all_proxy") orelse
            lookup("HTTP_PROXY") orelse lookup("http_proxy");
    } else {
        proxy_val = lookup("HTTP_PROXY") orelse lookup("http_proxy") orelse
            lookup("ALL_PROXY") orelse lookup("all_proxy");
    }

    if (proxy_val) |p| {
        const trimmed = strings.trimSpace(p);
        if (trimmed.len > 0) {
            if (std.ascii.startsWithIgnoreCase(trimmed, "http://") or
                std.ascii.startsWithIgnoreCase(trimmed, "https://") or
                std.ascii.startsWithIgnoreCase(trimmed, "socks5://") or
                std.ascii.startsWithIgnoreCase(trimmed, "socks5h://"))
            {
                return try allocator.dupe(u8, trimmed);
            }
        }
    }

    return null;
}

pub const ProxyDetails = struct {
    clean_proxy_url: []const u8,
    proxy_auth: ?[]const u8,
    is_socks5: bool = false,
    socks_user: ?[]const u8 = null,
    socks_pass: ?[]const u8 = null,

    pub fn deinit(self: *ProxyDetails, allocator: Allocator) void {
        allocator.free(self.clean_proxy_url);
        if (self.proxy_auth) |auth| allocator.free(auth);
        if (self.socks_user) |u| allocator.free(u);
        if (self.socks_pass) |p| allocator.free(p);
    }
};

/// Parses a proxy URL and extracts Basic Auth or SOCKS5 credentials if present in userinfo.
/// e.g. "http://admin:secret123@proxy.com:8080" ->
/// clean_proxy_url = "http://proxy.com:8080"
/// proxy_auth = "Basic YWRtaW46c2VjcmV0MTIz"
pub fn parseProxyDetails(allocator: Allocator, raw_proxy_url: []const u8) !ProxyDetails {
    const is_socks = std.ascii.startsWithIgnoreCase(raw_proxy_url, "socks5://") or
        std.ascii.startsWithIgnoreCase(raw_proxy_url, "socks5h://");

    const scheme_sep = strings.index(raw_proxy_url, "://");
    const prefix_len = if (scheme_sep) |idx| idx + 3 else 0;
    const scheme = if (scheme_sep) |idx| raw_proxy_url[0 .. idx + 3] else "http://";
    const rest = raw_proxy_url[prefix_len..];
    const auth_end = strings.indexAny(rest, "/?#") orelse rest.len;
    const authority = rest[0..auth_end];

    const at_idx = strings.lastIndex(authority, "@");
    if (at_idx) |idx| {
        const userinfo = authority[0..idx];
        const host_port = rest[idx + 1 ..];

        const clean_url = try std.fmt.allocPrint(allocator, "{s}{s}", .{ scheme, host_port });
        errdefer allocator.free(clean_url);

        var socks_user: ?[]const u8 = null;
        errdefer if (socks_user) |u| allocator.free(u);
        var socks_pass: ?[]const u8 = null;

        if (is_socks) {
            if (strings.cut(userinfo, ":")) |creds| {
                socks_user = try allocator.dupe(u8, creds.before);
                socks_pass = try allocator.dupe(u8, creds.after);
            } else {
                socks_user = try allocator.dupe(u8, userinfo);
            }
            return .{
                .clean_proxy_url = clean_url,
                .proxy_auth = null,
                .is_socks5 = true,
                .socks_user = socks_user,
                .socks_pass = socks_pass,
            };
        } else {
            const b64_userinfo = try base64.std_encoding.encodeToString(allocator, userinfo);
            defer allocator.free(b64_userinfo);

            const auth_header = try std.fmt.allocPrint(allocator, "Basic {s}", .{b64_userinfo});

            return .{
                .clean_proxy_url = clean_url,
                .proxy_auth = auth_header,
                .is_socks5 = false,
            };
        }
    }

    return .{
        .clean_proxy_url = try allocator.dupe(u8, raw_proxy_url),
        .proxy_auth = null,
        .is_socks5 = is_socks,
    };
}

test "proxy isNoProxy wildcard and suffix" {
    try std.testing.expect(isNoProxy("*", "example.com:80"));
    const no_proxy_rule = "localhost, 127.0.0.1, .internal.net";
    try std.testing.expect(isNoProxy(no_proxy_rule, "localhost:8080"));
    try std.testing.expect(isNoProxy(no_proxy_rule, "service.internal.net"));
    try std.testing.expect(isNoProxy(no_proxy_rule, "internal.net"));
    try std.testing.expect(!isNoProxy(no_proxy_rule, "external.com"));
    try std.testing.expect(!isNoProxy(no_proxy_rule, "fakeinternal.net"));
    try std.testing.expect(isNoProxy("::1", "[::1]"));
    try std.testing.expect(isNoProxy("[::1]", "[::1]:8080"));
    try std.testing.expect(isNoProxy("::1", "[::1]:8080"));
    try std.testing.expect(!isNoProxy("::1", "[::2]"));
}

test "proxy parseProxyDetails basic auth" {
    const allocator = std.testing.allocator;
    var details = try parseProxyDetails(allocator, "http://admin:secret123@proxy.example.com:8888");
    defer details.deinit(allocator);

    try std.testing.expectEqualStrings("http://proxy.example.com:8888", details.clean_proxy_url);
    try std.testing.expect(details.proxy_auth != null);
    try std.testing.expectEqualStrings("Basic YWRtaW46c2VjcmV0MTIz", details.proxy_auth.?);

    // Password containing '@'
    var at_pass = try parseProxyDetails(allocator, "http://user:p@ss@proxy.example.com:8888");
    defer at_pass.deinit(allocator);
    try std.testing.expectEqualStrings("http://proxy.example.com:8888", at_pass.clean_proxy_url);
    try std.testing.expect(at_pass.proxy_auth != null);

    // '@' in path must not be treated as userinfo
    var at_path = try parseProxyDetails(allocator, "http://proxy.example.com:8888/@path");
    defer at_path.deinit(allocator);
    try std.testing.expectEqualStrings("http://proxy.example.com:8888/@path", at_path.clean_proxy_url);
    try std.testing.expect(at_path.proxy_auth == null);
}

test "proxy proxyFromEnvWithLookup" {
    const allocator = std.testing.allocator;

    const mockLookup = struct {
        fn get(key: []const u8) ?[]const u8 {
            if (std.mem.eql(u8, key, "HTTP_PROXY")) return "http://127.0.0.1:8080";
            if (std.mem.eql(u8, key, "HTTPS_PROXY")) return "http://127.0.0.1:8443";
            if (std.mem.eql(u8, key, "NO_PROXY")) return "localhost,127.0.0.1";
            return null;
        }
    }.get;

    // NO_PROXY bypass
    const p1 = try proxyFromEnvWithLookup(allocator, "http", "localhost:80", mockLookup);
    try std.testing.expect(p1 == null);

    // HTTP proxy
    const p2 = try proxyFromEnvWithLookup(allocator, "http", "example.com:80", mockLookup);
    try std.testing.expect(p2 != null);
    defer allocator.free(p2.?);
    try std.testing.expectEqualStrings("http://127.0.0.1:8080", p2.?);

    // HTTPS proxy
    const p3 = try proxyFromEnvWithLookup(allocator, "https", "example.com:443", mockLookup);
    try std.testing.expect(p3 != null);
    defer allocator.free(p3.?);
    try std.testing.expectEqualStrings("http://127.0.0.1:8443", p3.?);
}
