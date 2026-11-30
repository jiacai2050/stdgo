//! Example demonstrating stdgo.math (rand, big, bits).
//! Run with: zig build run-math

const std = @import("std");
const stdgo = @import("stdgo");
const rand = stdgo.math.rand;
const big = stdgo.math.big;
const bits = stdgo.math.bits;

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();

    std.debug.print("=== stdgo: math (rand, big, bits) Example ===\n\n", .{});

    // 1. math.rand: Deterministic PRNG
    std.debug.print("1. math.rand.Rand:\n", .{});
    var r = rand.Rand.init(20261108);
    std.debug.print("   uint32(): 0x{X:0>8}, intn(100): {d}, float64(): {d:.6}\n\n", .{
        r.uint32(),
        r.intn(100),
        r.float64(),
    });

    // 2. math.big: Arbitrary-precision integer arithmetic
    std.debug.print("2. math.big.Int:\n", .{});
    var a = try big.newInt(allocator);
    defer a.deinit();
    _ = try a.setString("340282366920938463463374607431768211456", 10);

    var b = try big.fromInt64(allocator, 123456789);
    defer b.deinit();

    var prod = try big.newInt(allocator);
    defer prod.deinit();
    _ = try prod.mul(&a, &b);

    const prod_str = try prod.string(allocator);
    defer allocator.free(prod_str);
    std.debug.print("   2^128 * 123456789 = {s}\n", .{prod_str});

    var hex_val = try big.fromString(allocator, "0xCAFE_BABE", 0);
    defer hex_val.deinit();
    std.debug.print("   0xCAFE_BABE = {d}\n\n", .{hex_val.uint64().?});

    // 3. math.bits: Bitwise primitives & 128-bit arithmetic
    std.debug.print("3. math.bits:\n", .{});
    const x: u64 = 0x8000000000000000;
    const mul_res = bits.mul64(1 << 32, 1 << 32);
    std.debug.print("   leadingZeros64(0x{x}) = {d}\n", .{ x, bits.leadingZeros64(x) });
    std.debug.print("   mul64(2^32, 2^32) = hi=0x{x}, lo=0x{x}\n", .{ mul_res.hi, mul_res.lo });

    std.debug.print("\n=== math demo completed successfully! ===\n", .{});
}
