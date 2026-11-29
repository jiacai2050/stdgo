//! Lightweight micro-benchmark runner inspired by Go's `testing.B`.
//! Uses injected `std.Io` monotonic `.awake` clock with automatic warmup, iteration scaling,
//! Go 1.24-style `while (b.loop())`, timer controls (`stopTimer` / `startTimer` / `resetTimer`),
//! concurrent benchmarking (`runParallel` + `PB.next()`), and thread-safe allocation tracking
//! (`B/op` and `allocs/op`).

const std = @import("std");

/// Maximum concurrency supported by `runParallel` without heap-allocating future slots.
pub const max_concurrency: usize = 64;

/// Thread-safe wrapper around `std.mem.Allocator` that counts allocations and allocated bytes
/// while enabled.
pub const CountingAllocator = struct {
    child: std.mem.Allocator,
    enabled: std.atomic.Value(bool) = .init(false),
    allocs: std.atomic.Value(u64) = .init(0),
    bytes: std.atomic.Value(u64) = .init(0),

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    /// Initializes a `CountingAllocator` wrapping `child`.
    pub fn init(child: std.mem.Allocator) CountingAllocator {
        return .{ .child = child };
    }

    /// Returns a `std.mem.Allocator` interface backed by this `CountingAllocator`.
    /// Must remain at a stable address while the returned allocator is in use.
    pub fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    /// Resets allocation counters to zero.
    pub fn reset(self: *CountingAllocator) void {
        self.allocs.store(0, .monotonic);
        self.bytes.store(0, .monotonic);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        if (self.enabled.load(.monotonic)) {
            _ = self.allocs.fetchAdd(1, .monotonic);
            _ = self.bytes.fetchAdd(len, .monotonic);
        }
        return ptr;
    }

    fn resize(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ok = self.child.rawResize(memory, alignment, new_len, ret_addr);
        if (ok and self.enabled.load(.monotonic) and new_len > memory.len) {
            _ = self.bytes.fetchAdd(new_len - memory.len, .monotonic);
        }
        return ok;
    }

    fn remap(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (self.enabled.load(.monotonic)) {
            if (ptr != memory.ptr) {
                _ = self.allocs.fetchAdd(1, .monotonic);
                _ = self.bytes.fetchAdd(new_len, .monotonic);
            } else if (new_len > memory.len) {
                _ = self.bytes.fetchAdd(new_len - memory.len, .monotonic);
            }
        }
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

/// Benchmark control handle passed to `runB` callbacks (analogous to Go's `*testing.B`).
pub const B = struct {
    io: std.Io,
    /// Number of iterations to execute in the current benchmark round (when using `for (0..b.n)`).
    n: usize,
    timer_on: bool = false,
    start_ts: std.Io.Timestamp = .{ .nanoseconds = 0 },
    accumulated_ns: u64 = 0,
    bytes_per_op: u64 = 0,
    counting_alloc: ?*CountingAllocator = null,

    // Go 1.24-style `while (b.loop())` state
    min_duration_ns: u64 = 50 * std.time.ns_per_ms,
    max_iters: usize = 1_000_000_000,
    warmup_iters: usize = 0,
    loop_i: usize = 0,
    loop_target: usize = 0,
    loop_warming: bool = false,
    loop_used: bool = false,

    /// Starts (or resumes) timing and allocation counting.
    pub fn startTimer(self: *B) void {
        if (!self.timer_on) {
            self.start_ts = std.Io.Clock.awake.now(self.io);
            self.timer_on = true;
            if (self.counting_alloc) |ca| ca.enabled.store(true, .monotonic);
        }
    }

    /// Pauses timing and allocation counting (useful to exclude per-iteration setup/teardown).
    pub fn stopTimer(self: *B) void {
        if (self.timer_on) {
            const elapsed = self.start_ts.untilNow(self.io, .awake);
            if (elapsed.nanoseconds > 0) {
                self.accumulated_ns += @intCast(elapsed.nanoseconds);
            }
            self.timer_on = false;
            if (self.counting_alloc) |ca| ca.enabled.store(false, .monotonic);
        }
    }

    /// Zeroes accumulated elapsed time and allocation counters without changing running state.
    pub fn resetTimer(self: *B) void {
        self.accumulated_ns = 0;
        if (self.counting_alloc) |ca| ca.reset();
        if (self.timer_on) {
            self.start_ts = std.Io.Clock.awake.now(self.io);
        }
    }

    /// Records the number of bytes processed in a single operation (enables `MB/s` reporting).
    pub fn setBytes(self: *B, bytes: u64) void {
        self.bytes_per_op = bytes;
    }

    /// Returns the tracked `std.mem.Allocator` configured via `Options.allocator`.
    /// Asserts that `Options.allocator` was provided.
    pub fn allocator(self: *B) std.mem.Allocator {
        const ca = self.counting_alloc orelse
            @panic("bench.B.allocator() requires Options.allocator to be set");
        return ca.allocator();
    }

    /// Drives a Go 1.24-style `while (b.loop())` benchmark loop.
    /// Setup before the first `b.loop()` call runs only once (excluded from timing/allocs);
    /// warmup and iteration scaling happen automatically inside the loop.
    pub fn loop(self: *B) bool {
        if (self.loop_i < self.loop_target) {
            self.loop_i += 1;
            return true;
        }
        return self.loopSlow();
    }

    fn loopSlow(self: *B) bool {
        @branchHint(.cold);
        if (!self.loop_used) {
            self.loop_used = true;
            self.stopTimer();
            self.resetTimer();
            if (self.warmup_iters > 0) {
                self.loop_warming = true;
                self.loop_target = self.warmup_iters;
                self.loop_i = 1;
                return true;
            }
            self.loop_target = 1;
            self.loop_i = 1;
            self.startTimer();
            return true;
        }

        if (self.loop_warming) {
            self.loop_warming = false;
            self.resetTimer();
            self.loop_target = 1;
            self.loop_i = 1;
            self.startTimer();
            return true;
        }

        // Check elapsed time after completing the current batch.
        self.stopTimer();
        const elapsed_ns = self.accumulated_ns;
        if (elapsed_ns >= self.min_duration_ns or self.loop_i >= self.max_iters) {
            self.n = self.loop_i;
            return false;
        }

        const next_target = scaleIterations(self.loop_i, elapsed_ns, self.min_duration_ns, self.max_iters);
        self.loop_target = next_target;
        self.loop_i += 1;
        self.startTimer();
        return true;
    }
};

/// Parallel benchmark worker handle passed to `runParallel` callbacks (analogous to Go's `*testing.PB`).
pub const PB = struct {
    remaining: *std.atomic.Value(usize),
    local_remaining: usize = 0,
    batch_size: usize = 1,
    counting_alloc: ?*CountingAllocator = null,

    /// Advances the worker to the next iteration, returning `false` when all iterations are claimed.
    pub fn next(self: *PB) bool {
        if (self.local_remaining > 0) {
            self.local_remaining -= 1;
            return true;
        }
        while (true) {
            const cur = self.remaining.load(.monotonic);
            if (cur == 0) return false;
            const take = @min(cur, self.batch_size);
            if (self.remaining.cmpxchgWeak(cur, cur - take, .monotonic, .monotonic) == null) {
                self.local_remaining = take - 1;
                return true;
            }
        }
    }

    /// Returns the tracked thread-safe `std.mem.Allocator` configured via `Options.allocator`.
    /// Asserts that `Options.allocator` was provided.
    pub fn allocator(self: *PB) std.mem.Allocator {
        const ca = self.counting_alloc orelse
            @panic("bench.PB.allocator() requires Options.allocator to be set");
        return ca.allocator();
    }
};

/// Configuration options for `run`, `runB`, and `runParallel`.
pub const Options = struct {
    /// Minimum measurement window in nanoseconds; iteration count scales up until this duration is reached.
    min_duration_ns: u64 = 50 * std.time.ns_per_ms,
    /// Number of unmeasured warmup iterations executed before timing begins.
    warmup_iters: usize = 1,
    /// Upper bound on iterations per measurement round.
    max_iters: usize = 1_000_000_000,
    /// Optional bytes processed per iteration, used to compute throughput (`mbPerSec`).
    bytes_per_op: u64 = 0,
    /// Optional backing allocator; when set, enables `B.allocator()`, `PB.allocator()`, `B/op`, and `allocs/op`.
    allocator: ?std.mem.Allocator = null,
};

/// Benchmark timing and allocation result returned by `run`, `runB`, and `runParallel`.
pub const Result = struct {
    /// Number of iterations executed in the final timed round.
    iterations: usize,
    /// Total elapsed wall time in nanoseconds for the final timed round.
    total_ns: u64,
    /// Bytes processed per iteration (from `Options.bytes_per_op` or `B.setBytes`).
    bytes_per_op: u64 = 0,
    /// Whether allocation statistics were collected (`Options.allocator != null`).
    report_allocs: bool = false,
    /// Total bytes allocated across the final timed round.
    total_alloc_bytes: u64 = 0,
    /// Total allocation calls across the final timed round.
    total_allocs: u64 = 0,

    /// Returns average nanoseconds per operation.
    pub fn nsPerOp(self: Result) f64 {
        if (self.iterations == 0) return 0;
        return @as(f64, @floatFromInt(self.total_ns)) / @as(f64, @floatFromInt(self.iterations));
    }

    /// Returns throughput in MB/s (10^6 bytes/sec) when `bytes_per_op > 0`, or `null` otherwise.
    pub fn mbPerSec(self: Result) ?f64 {
        if (self.bytes_per_op == 0 or self.total_ns == 0) return null;
        const total_bytes: f64 = @as(f64, @floatFromInt(self.bytes_per_op)) *
            @as(f64, @floatFromInt(self.iterations));
        const total_sec: f64 = @as(f64, @floatFromInt(self.total_ns)) / 1e9;
        return (total_bytes / 1e6) / total_sec;
    }

    /// Returns average bytes allocated per operation when `report_allocs` is true, or `null`.
    pub fn allocBytesPerOp(self: Result) ?u64 {
        if (!self.report_allocs or self.iterations == 0) return null;
        return self.total_alloc_bytes / self.iterations;
    }

    /// Returns average allocations per operation when `report_allocs` is true, or `null`.
    pub fn allocsPerOp(self: Result) ?u64 {
        if (!self.report_allocs or self.iterations == 0) return null;
        return self.total_allocs / self.iterations;
    }

    /// Formats the result in Go `testing.B` style
    /// (e.g. `10000 ops  123.4 ns/op  810.40 MB/s  64 B/op  1 allocs/op`).
    pub fn format(self: Result, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d} ops  {d:.1} ns/op", .{ self.iterations, self.nsPerOp() });
        if (self.mbPerSec()) |mb| {
            try w.print("  {d:.2} MB/s", .{mb});
        }
        if (self.report_allocs) {
            try w.print("  {d} B/op  {d} allocs/op", .{
                self.allocBytesPerOp() orelse 0,
                self.allocsPerOp() orelse 0,
            });
        }
    }
};

fn scaleIterations(n: usize, elapsed_ns: u64, min_duration_ns: u64, max_iters: usize) usize {
    const next_n: usize = if (elapsed_ns == 0)
        n *| 10
    else blk: {
        const target_ns = min_duration_ns + (min_duration_ns / 5);
        const scaled = (@as(u128, n) * target_ns) / elapsed_ns;
        const capped: usize = @intCast(@min(scaled, @as(u128, max_iters)));
        break :blk @max(n *| 2, capped);
    };
    return @min(next_n, max_iters);
}

/// Runs a Go-style benchmark `f(b, ctx)`.
/// Supports both Go 1.24-style `while (b.loop())` (setup runs once) and classic `for (0..b.n)`
/// with `b.stopTimer()`, `b.startTimer()`, `b.resetTimer()`, `b.setBytes()`, and `b.allocator()`.
pub fn runB(
    io: std.Io,
    ctx: anytype,
    comptime f: fn (*B, @TypeOf(ctx)) anyerror!void,
    opts: Options,
) anyerror!Result {
    std.debug.assert(opts.max_iters > 0);

    var ca: CountingAllocator = if (opts.allocator) |child|
        CountingAllocator.init(child)
    else
        undefined;
    const ca_ptr: ?*CountingAllocator = if (opts.allocator != null) &ca else null;

    var n: usize = 1;
    var warmed = false;
    while (true) {
        if (ca_ptr) |p| p.reset();
        var b = B{
            .io = io,
            .n = n,
            .bytes_per_op = opts.bytes_per_op,
            .counting_alloc = ca_ptr,
            .min_duration_ns = opts.min_duration_ns,
            .max_iters = opts.max_iters,
            .warmup_iters = opts.warmup_iters,
        };
        b.startTimer();
        try f(&b, ctx);
        b.stopTimer();

        // If `f` used `while (b.loop())`, warmup and iteration scaling are already complete.
        if (b.loop_used) {
            return .{
                .iterations = b.n,
                .total_ns = b.accumulated_ns,
                .bytes_per_op = b.bytes_per_op,
                .report_allocs = ca_ptr != null,
                .total_alloc_bytes = if (ca_ptr) |p| p.bytes.load(.monotonic) else 0,
                .total_allocs = if (ca_ptr) |p| p.allocs.load(.monotonic) else 0,
            };
        }

        // Classic `for (0..b.n)` mode: discard the initial warmup round if requested.
        if (!warmed and opts.warmup_iters > 0) {
            warmed = true;
            if (opts.warmup_iters > 1) {
                var warm_b = B{
                    .io = io,
                    .n = opts.warmup_iters - 1,
                    .bytes_per_op = opts.bytes_per_op,
                    .counting_alloc = ca_ptr,
                };
                try f(&warm_b, ctx);
                if (ca_ptr) |p| {
                    p.enabled.store(false, .monotonic);
                    p.reset();
                }
            }
            continue;
        }
        warmed = true;

        const elapsed_ns = b.accumulated_ns;
        if (elapsed_ns >= opts.min_duration_ns or n >= opts.max_iters) {
            return .{
                .iterations = n,
                .total_ns = elapsed_ns,
                .bytes_per_op = b.bytes_per_op,
                .report_allocs = ca_ptr != null,
                .total_alloc_bytes = if (ca_ptr) |p| p.bytes.load(.monotonic) else 0,
                .total_allocs = if (ca_ptr) |p| p.allocs.load(.monotonic) else 0,
            };
        }

        n = scaleIterations(n, elapsed_ns, opts.min_duration_ns, opts.max_iters);
    }
}

/// Runs `f(pb, ctx)` concurrently across `concurrency` workers (analogous to Go's `b.RunParallel`),
/// splitting total iterations across workers via `while (pb.next())`.
/// `concurrency` must be in `1..max_concurrency`.
pub fn runParallel(
    io: std.Io,
    concurrency: usize,
    ctx: anytype,
    comptime f: fn (*PB, @TypeOf(ctx)) anyerror!void,
    opts: Options,
) anyerror!Result {
    std.debug.assert(concurrency >= 1 and concurrency <= max_concurrency);
    std.debug.assert(opts.max_iters > 0);

    var ca: CountingAllocator = if (opts.allocator) |child|
        CountingAllocator.init(child)
    else
        undefined;
    const ca_ptr: ?*CountingAllocator = if (opts.allocator != null) &ca else null;

    const Worker = struct {
        fn runOne(
            rem: *std.atomic.Value(usize),
            batch: usize,
            alloc_ptr: ?*CountingAllocator,
            c: @TypeOf(ctx),
        ) anyerror!void {
            var pb = PB{
                .remaining = rem,
                .batch_size = batch,
                .counting_alloc = alloc_ptr,
            };
            try f(&pb, c);
        }
    };

    const runRound = struct {
        fn exec(
            task_io: std.Io,
            workers: usize,
            total_iters: usize,
            alloc_ptr: ?*CountingAllocator,
            c: @TypeOf(ctx),
        ) anyerror!void {
            var rem: std.atomic.Value(usize) = .init(total_iters);
            const batch = @max(@as(usize, 1), @min(total_iters / (workers * 4), @as(usize, 64)));
            var futures: [max_concurrency]std.Io.Future(anyerror!void) = undefined;
            var spawned: usize = 0;
            errdefer {
                for (0..spawned) |i| {
                    _ = futures[i].cancel(task_io) catch {};
                }
            }
            for (0..workers) |i| {
                futures[i] = try task_io.concurrent(Worker.runOne, .{ &rem, batch, alloc_ptr, c });
                spawned += 1;
            }
            var first_err: ?anyerror = null;
            for (0..spawned) |i| {
                if (futures[i].await(task_io)) |_| {} else |err| {
                    if (first_err == null) first_err = err;
                }
            }
            if (first_err) |err| return err;
        }
    }.exec;

    if (opts.warmup_iters > 0) {
        try runRound(io, concurrency, opts.warmup_iters, ca_ptr, ctx);
        if (ca_ptr) |p| p.reset();
    }

    var n: usize = concurrency;
    while (true) {
        if (ca_ptr) |p| {
            p.reset();
            p.enabled.store(true, .monotonic);
        }
        const start = std.Io.Clock.awake.now(io);
        try runRound(io, concurrency, n, ca_ptr, ctx);
        const elapsed = start.untilNow(io, .awake);
        if (ca_ptr) |p| p.enabled.store(false, .monotonic);

        const elapsed_ns: u64 = if (elapsed.nanoseconds > 0) @intCast(elapsed.nanoseconds) else 0;
        if (elapsed_ns >= opts.min_duration_ns or n >= opts.max_iters) {
            return .{
                .iterations = n,
                .total_ns = elapsed_ns,
                .bytes_per_op = opts.bytes_per_op,
                .report_allocs = ca_ptr != null,
                .total_alloc_bytes = if (ca_ptr) |p| p.bytes.load(.monotonic) else 0,
                .total_allocs = if (ca_ptr) |p| p.allocs.load(.monotonic) else 0,
            };
        }

        n = scaleIterations(n, elapsed_ns, opts.min_duration_ns, opts.max_iters);
    }
}

/// Prevents the compiler from optimizing away `val` (e.g. dead-code elimination of benchmark outputs).
/// Thin wrapper around `std.mem.doNotOptimizeAway`.
pub fn blackBox(val: anytype) void {
    std.mem.doNotOptimizeAway(val);
}

/// Convenience wrapper for simple single-operation benchmarks `f(ctx)` that do not need `*B`.
pub fn run(
    io: std.Io,
    ctx: anytype,
    comptime f: fn (@TypeOf(ctx)) anyerror!void,
    opts: Options,
) anyerror!Result {
    const Adapter = struct {
        fn call(b: *B, c: @TypeOf(ctx)) anyerror!void {
            while (b.loop()) {
                try f(c);
            }
        }
    };
    return runB(io, ctx, Adapter.call, opts);
}

test "testing.bench run, b.loop, timer control, alloc tracking, and runParallel" {
    const t = std.testing;

    // 1. Simple run() with bytes_per_op
    const State = struct {
        acc: u64 = 0,
        fn work(s: *@This()) !void {
            var x = s.acc;
            for (0..64) |i| {
                x +%= @as(u64, i) *% 2654435761;
            }
            blackBox(&x);
            s.acc = x;
        }
    };

    var st = State{};
    const res = try run(t.io, &st, State.work, .{
        .min_duration_ns = 1 * std.time.ns_per_ms,
        .warmup_iters = 2,
        .bytes_per_op = 64,
    });
    try t.expect(res.iterations >= 1);
    try t.expect(res.nsPerOp() >= 0);
    if (res.total_ns > 0) {
        try t.expect(res.mbPerSec() != null);
    }

    var buf: [128]u8 = undefined;
    const formatted = try std.fmt.bufPrint(&buf, "{f}", .{res});
    try t.expect(std.mem.indexOf(u8, formatted, "ns/op") != null);

    // 2. Go 1.24-style while (b.loop()): setup runs once and is excluded from alloc counts
    var setup_calls: usize = 0;
    const loop_res = try runB(t.io, &setup_calls, struct {
        fn work(b: *B, calls: *usize) !void {
            const a = b.allocator();
            calls.* += 1;
            // Setup allocation before b.loop() must NOT be counted
            const setup_buf = try a.alloc(u8, 512);
            defer a.free(setup_buf);

            while (b.loop()) {
                const mem = try a.alloc(u8, 32);
                blackBox(mem.ptr);
                a.free(mem);
            }
        }
    }.work, .{
        .min_duration_ns = 1 * std.time.ns_per_ms,
        .warmup_iters = 2,
        .allocator = t.allocator,
    });
    try t.expectEqual(@as(usize, 1), setup_calls);
    try t.expectEqual(@as(?u64, 32), loop_res.allocBytesPerOp());
    try t.expectEqual(@as(?u64, 1), loop_res.allocsPerOp());

    // 3. Classic runB() with stopTimer/startTimer/resetTimer and CountingAllocator
    const alloc_res = try runB(t.io, {}, struct {
        fn benchAlloc(b: *B, _: void) !void {
            const a = b.allocator();
            const setup = try a.alloc(u8, 128);
            defer a.free(setup);
            b.resetTimer();

            for (0..b.n) |_| {
                b.stopTimer();
                const tmp = try a.alloc(u8, 256);
                b.startTimer();

                const measured = try a.alloc(u8, 64);
                blackBox(measured.ptr);
                a.free(measured);

                b.stopTimer();
                a.free(tmp);
                b.startTimer();
            }
        }
    }.benchAlloc, .{
        .min_duration_ns = 1 * std.time.ns_per_ms,
        .warmup_iters = 1,
        .allocator = t.allocator,
    });

    try t.expect(alloc_res.report_allocs);
    try t.expectEqual(@as(?u64, 64), alloc_res.allocBytesPerOp());
    try t.expectEqual(@as(?u64, 1), alloc_res.allocsPerOp());

    const alloc_fmt = try std.fmt.bufPrint(&buf, "{f}", .{alloc_res});
    try t.expect(std.mem.indexOf(u8, alloc_fmt, "64 B/op") != null);
    try t.expect(std.mem.indexOf(u8, alloc_fmt, "1 allocs/op") != null);

    // 4. Concurrent runParallel() with atomic counter and allocation tracking
    var total_ops: std.atomic.Value(usize) = .init(0);
    const par_res = try runParallel(t.io, 4, &total_ops, struct {
        fn work(pb: *PB, ops: *std.atomic.Value(usize)) !void {
            const a = pb.allocator();
            while (pb.next()) {
                _ = ops.fetchAdd(1, .monotonic);
                const mem = try a.alloc(u8, 48);
                blackBox(mem.ptr);
                a.free(mem);
            }
        }
    }.work, .{
        .min_duration_ns = 1 * std.time.ns_per_ms,
        .warmup_iters = 4,
        .allocator = t.allocator,
    });
    try t.expect(par_res.iterations >= 4);
    try t.expect(total_ops.load(.monotonic) >= par_res.iterations);
    try t.expectEqual(@as(?u64, 48), par_res.allocBytesPerOp());
    try t.expectEqual(@as(?u64, 1), par_res.allocsPerOp());
}
