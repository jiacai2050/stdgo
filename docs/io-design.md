# stdgo I/O Design Evolution & Architecture Specification

This document records the evolution of `stdgo`'s stream abstractions (`io.Reader` / `io.Writer`), key design trade-offs, a low-level capability comparison with Zig 0.17's native `std.Io`, and the resulting **native unified architecture**.

---

## 1. Architectural Evolution & Final Decision

In the early stages of `stdgo`, two approaches were explored:
1. **Initial Exploration (Go-style stateless vtable)**: A minimal `read([]u8)` / `write([]const u8)` vtable, paired with an external `bufio` layer and a bridging adapter (`bridge.zig`).
2. **Final Architecture (Native Unified Architecture)**: **Adopt Zig 0.17's native `std.Io.Reader` and `std.Io.Writer` directly as `stdgo`'s primary stream abstractions, completely removing the redundant `bufio` and `bridge.zig` layers.**

### Rationale
- **No Performance Compromise**: `stdgo` aims to bring the rich ecosystem and ergonomics of the Go standard library to Zig, **without sacrificing performance**. Zig 0.17's native `std.Io` provides built-in three-pointer sliding windows, vectorized (scatter-gather) I/O, native pattern repetition (`splat`), and kernel-space direct transfers (`sendFile` / `sendFileAll`)—levels of machine efficiency that Go's classic stateless vtable cannot match.
- **Eliminate Redundant Abstractions**: Because Zig 0.17's `std.Io.Reader` and `std.Io.Writer` are already stateful, high-performance buffered containers, Go-era wrappers like `bufio.Reader` and `bufio.Writer` serve no purpose in Zig 0.17. Removing them eliminates extra memory relay layers and double vtable dispatch.

---

## 2. Core Stream Model Comparison

| Dimension | Legacy Go Vtable Model (Deprecated) | Final Unified Architecture (Zig 0.17 Native `std.Io`) |
| :--- | :--- | :--- |
| **Base Type** | Custom stateless fat pointer (`ptr + vtable`) | Native container alias `pub const Reader = std.Io.Reader;` |
| **Buffering** | External `bufio` wrapper with heap-allocated buffer | Intrusive three-pointer built-in (`buffer` / `seek` / `end`), zero heap allocation |
| **Data Transfer** | External 32KB scratch buffer copied in a loop | Native `src.stream(dst, limit)` with fast paths and `sendFileAll` |
| **Lookahead / Peeking** | Caller supplies a slice and copies bytes into it | `take` / `peek` borrow internal slices in place, O(1) zero-copy |
| **Flush Semantics** | Only `bufio` requires flush; others write immediately | Writers are buffered; explicit `try w.flush()` at stream end guarantees delivery |
| **Interoperability** | Requires `bridge.zig` conversion, breaking kernel pipelines | 100% seamless interop with Zig's standard library and third-party ecosystem |

---

## 3. Technical Highlights & Zero-Copy Implementation

By unifying directly on `std.Io`, modules across `stdgo` achieve system-level efficiency:

### 1) Native Zero-Copy Memory Streams
- **`bytes.Reader`**: Wraps `std.Io.Reader.fixed(b)` internally, exposing the caller's immutable byte slice directly as a ready buffer so `read`, `buffered`, and `stream` are O(1) and allocation-free.
- **`bytes.Buffer`**: Mounts its dynamically growing array directly as the internal buffer of `std.Io.Writer` via `@fieldParentPtr`. When capacity is sufficient, `w.writeAll` hits an inline `@memcpy` fast path; when full, `drain` grows the buffer and remounts the new slice automatically.

### 2) Streamlined Data Transfer: `io.copy`
With complex probing logic removed, `stdgo.io.copy` delegates directly to Zig 0.17's native streaming engine:
```zig
pub fn copy(dst: *Writer, src: *Reader) anyerror!u64 {
    const bytes = try src.stream(dst, .unlimited);
    return @intCast(bytes);
}
```
When `src` or `dst` supports kernel-space file transfer, it automatically dispatches to the OS `copy_file_range` / `fcopyfile` path with zero userspace copies.

### 3) Zero-Copy Lookahead in Protocol Parsers
In streaming parsers such as `encoding/csv`, `archive/tar`, `compress/gzip`, and `net/http`:
- `r.takeDelimiterExclusive('\n')` and `r.take(512)` borrow slices directly from the sliding window in place.
- The CSV parser returns sub-slices directly for unescaped fields, avoiding intermediate `bytes.Buffer` heap allocations and redundant copies.

---

## 4. Key Code Patterns

### 1) Reading (`Reader` Consumer)
```zig
const stdgo = @import("stdgo");
const io = stdgo.io;

// Accept a *io.Reader pointer to drive reads
pub fn processStream(r: *io.Reader) !void {
    var line_buf: [256]u8 = undefined;
    const n = try r.readSliceShort(&line_buf);
    _ = n;
}
```

### 2) Writing (`Writer` Producer)
```zig
const stdgo = @import("stdgo");
const io = stdgo.io;

// Call flush explicitly after writing to ensure buffered data is delivered
pub fn writeOutput(w: *io.Writer) !void {
    try w.writeAll("hello world\n");
    try w.flush();
}
```

### 3) Implementing `writer()` on a Custom Component
Integrate natively with `std.Io.Writer` using `@fieldParentPtr`:
```zig
pub fn writer(self: *MyComponent) *io.Writer {
    self.writer_inst = .{
        .buffer = &.{},
        .vtable = &.{
            .drain = drainImpl,
            .flush = flushImpl,
        },
    };
    return &self.writer_inst;
}

fn drainImpl(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    const self: *MyComponent = @alignCast(@fieldParentPtr("writer_inst", w));
    // Consume data slices directly and handle splat expansion
    ...
}
```

---

## 5. Summary

`stdgo` is built on a clear principle: **"Adopt the ergonomics and rich ecosystem of the Go standard library without compromising on performance."** By fully embracing Zig 0.17's `std.Io` architecture and stripping away legacy redundancy, `stdgo` delivers Go-style intuitive APIs alongside the peak performance and memory safety of modern Zig systems I/O.
