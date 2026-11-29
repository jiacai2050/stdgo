//! Example demonstrating stdgo's testing.bench micro-benchmarking utilities:
//! 1. bench.run with bytes_per_op throughput reporting (SHA-256)
//! 2. bench.runB with Go 1.24-style `while (b.loop())` & allocation tracking (B/op, allocs/op)
//! 3. bench.runB with stopTimer / startTimer to exclude per-iteration setup
//! 4. bench.runParallel with `while (pb.next())` concurrent benchmarking

const std = @import("std");
const stdgo = @import("stdgo");
const bench = stdgo.testing.bench;
const sha256 = stdgo.crypto.sha256;
const strings = stdgo.strings;
const slices = stdgo.slices;
const expvar = stdgo.expvar;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    std.debug.print("=== stdgo: testing.bench Micro-Benchmark Example ===\n\n", .{});

    // 1. Simple throughput benchmark with bytes_per_op (MB/s)
    const payload: [2048]u8 = @splat('a');
    const sha_res = try bench.run(io, @as([]const u8, &payload), struct {
        fn work(data: []const u8) !void {
            const digest = sha256.sum256(data);
            bench.blackBox(&digest);
        }
    }.work, .{
        .min_duration_ns = 10 * std.time.ns_per_ms,
        .bytes_per_op = payload.len,
    });
    std.debug.print("1. BenchmarkSHA256_2048B:      {f}\n", .{sha_res});

    // 2. Go 1.24-style `while (b.loop())` with allocation tracking (B/op & allocs/op)
    const repl_res = try bench.runB(io, {}, struct {
        fn work(b: *bench.B, _: void) !void {
            const a = b.allocator();
            const input = "foo-bar-baz-foo-bar-baz";
            b.setBytes(input.len);
            while (b.loop()) {
                const out = try strings.replaceAll(a, input, "foo", "qux");
                bench.blackBox(out.ptr);
                a.free(out);
            }
        }
    }.work, .{
        .min_duration_ns = 10 * std.time.ns_per_ms,
        .allocator = gpa,
    });
    std.debug.print("2. BenchmarkStringsReplaceAll: {f}\n", .{repl_res});

    // 3. Benchmark with stopTimer / startTimer excluding per-iteration setup
    const sort_res = try bench.runB(io, {}, struct {
        fn work(b: *bench.B, _: void) !void {
            const template = [_]i32{ 42, 7, 99, 13, 1, 88, 25, 64, 3, 50, 19, 77, 8, 31, 60, 2 };
            var data: [template.len]i32 = undefined;
            while (b.loop()) {
                b.stopTimer();
                data = template;
                b.startTimer();

                slices.sort(i32, &data, struct {
                    fn less(lhs: i32, rhs: i32) bool {
                        return lhs < rhs;
                    }
                }.less);
                bench.blackBox(&data);
            }
        }
    }.work, .{
        .min_duration_ns = 10 * std.time.ns_per_ms,
    });
    std.debug.print("3. BenchmarkSlicesSort_16:     {f}\n", .{sort_res});

    // 4. Concurrent benchmark with runParallel (4 workers contending on atomic expvar.Int)
    var counter: expvar.Int = .{};
    const par_res = try bench.runParallel(io, 4, &counter, struct {
        fn work(pb: *bench.PB, c: *expvar.Int) !void {
            while (pb.next()) {
                c.add(1);
            }
        }
    }.work, .{
        .min_duration_ns = 10 * std.time.ns_per_ms,
    });
    std.debug.print("4. BenchmarkExpvarInt_4T:      {f}\n", .{par_res});

    std.debug.print("\n=== bench demo completed successfully! ===\n", .{});
}
