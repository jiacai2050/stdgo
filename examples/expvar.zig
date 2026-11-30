//! Example demonstrating stdgo.expvar runtime metrics & JSON export.
//! Run with: zig build run-expvar

const std = @import("std");
const stdgo = @import("stdgo");
const expvar = stdgo.expvar;

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();

    std.debug.print("=== stdgo: expvar Example ===\n\n", .{});

    var reg = expvar.Registry.init(gpa);
    defer reg.deinit();

    var req_counter = expvar.Int{};
    req_counter.set(1000);
    req_counter.add(42);
    try reg.publish("http_requests_total", req_counter.var_ref());

    var app_version = try expvar.String.init(gpa, "stdgo-v1.0.0");
    defer app_version.deinit();
    try reg.publish("app_version", app_version.var_ref());

    var api_latencies = try expvar.Map.init(gpa);
    defer api_latencies.deinit();
    try api_latencies.add("p50_ms", 12);
    try api_latencies.add("p99_ms", 45);
    try reg.publish("latencies", api_latencies.var_ref());

    const metrics_json = try reg.toJson(gpa);
    defer gpa.free(metrics_json);
    std.debug.print("Exported Metrics JSON:\n{s}\n", .{metrics_json});
}
