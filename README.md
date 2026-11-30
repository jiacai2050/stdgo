# stdgo

[![CI](https://github.com/jiacai2050/stdgo/actions/workflows/ci.yml/badge.svg)](https://github.com/jiacai2050/stdgo/actions/workflows/ci.yml)
[![Docs](https://github.com/jiacai2050/stdgo/actions/workflows/docs.yml/badge.svg)](https://jiacai2050.github.io/stdgo/)
[![Zig Version](https://img.shields.io/badge/zig-0.17.x-blue.svg)](https://ziglang.org/download/0.17.0/release-notes.html)
[![License](https://img.shields.io/badge/license-MIT-green.svg)](LICENSE)

Zig is still pre-1.0, yet the language itself is already quite stable — most of the churn is in `std`.

So I built `stdgo` to bring **Go's standard library ergonomics** to Zig: familiar APIs with explicit dependency injection, zero hidden global state, and zero C dependencies by default (optional `-Dsqlite=true` for SQLite).

- 📖 **API Docs**: [https://jiacai2050.github.io/stdgo/](https://jiacai2050.github.io/stdgo/)
- 🗄️ **Database Guide**: [docs/database.md](docs/database.md)
- ⏱️ **Timeouts & Cancellation**: [docs/timeouts.md](docs/timeouts.md)
- 📋 **Changelog**: [CHANGELOG.md](CHANGELOG.md)
- 🗺️ **Roadmap & Status**: [roadmap.md](roadmap.md)

---

## Why stdgo?

- **Go Ergonomics, Zig Discipline**: Familiar APIs (`strings`, `regexp`, `log.slog`, `net.http`, `database.sql`, `html.template`) with explicit `Allocator` and `std.Io` — no hidden globals, no GC, no C shims.
- **Native `std.Io` Interop**: `stdgo.io.Reader` / `Writer` alias Zig's `std.Io.Reader` / `Writer` directly — no custom stream wrapper, zero-copy across HTTP, compression, archives, and encoding.
- **Zig-Native Concurrency**: Uses `std.Io.Future` / `Group`, `CancelSource`, and `Deadline` instead of `context.Context` (see [docs/timeouts.md](docs/timeouts.md)).
- **Batteries Included**: 30+ packages, 49 runnable examples, and tests ported from Go's test suites (leak-checked, TSan-ready).
- **Focused Scope**: `net.http` is client-only (pooling, TLS, gzip, redirects, cookies, HTTP/SOCKS5 proxies). For an HTTP server, see [lighting](https://github.com/jiacai2050/lighting/).

---

## Quick Start

### 1. Add Dependency

```bash
# Specific release (recommended)
zig fetch --save git+https://github.com/jiacai2050/stdgo.git#v0.1.0

# Latest development version (main)
zig fetch --save git+https://github.com/jiacai2050/stdgo.git
```

In your `build.zig`:

```zig
const stdgo = b.dependency("stdgo", .{
    .target = target,
    .optimize = optimize,
    // Optional: enable SQLite C driver for stdgo.database.sql.sqlite
    // .sqlite = true,
});
exe.root_module.addImport("stdgo", stdgo.module("stdgo"));
```

### 2. Code Example

```zig
const std = @import("std");
const stdgo = @import("stdgo");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    // 1. Go-style duration, regex & URL parsing
    const timeout = try stdgo.time.parseDuration("1h30m");
    var re = try stdgo.regexp.compile(gpa, "https?://[^ ]+");
    defer re.deinit();

    const text = "Repo: https://github.com/jiacai2050/stdgo";
    const matched = re.findString(text) orelse return error.NotFound;
    const u = try stdgo.net.url.parse(matched);

    // 2. Structured logging (log.slog) to any std.Io.Writer
    var log_buf = stdgo.bytes.Buffer.init(gpa);
    defer log_buf.deinit();

    var handler = stdgo.log.slog.TextHandler.init(log_buf.writer(), .info);
    var logger = stdgo.log.slog.Logger.init(handler.handler(), io);
    try logger.info("parsed repo", &.{
        .string("host", u.host),
        .string("path", u.path),
        .int("timeout_s", @intFromFloat(timeout.seconds())),
    });
    std.debug.print("{s}", .{log_buf.string()});

    // 3. Bounded structured concurrency (sync.ErrGroup)
    const Worker = struct {
        fn run(task_io: std.Io, id: usize) !void {
            try task_io.checkCancel();
            std.debug.print("worker {d} done\n", .{id});
        }
    };
    const Args = std.meta.ArgsTuple(@TypeOf(Worker.run));
    const tasks = [_]Args{ .{ io, 1 }, .{ io, 2 }, .{ io, 3 } };
    try stdgo.sync.ErrGroup.run(gpa, io, Worker.run, &tasks, 2);
}
```

---

## Modular Examples

Every module in `stdgo` has a dedicated runnable example under `examples/`. Highlights:

| Example Step | Source File | Description |
| :--- | :--- | :--- |
| `zig build run` | [`examples/quickstart.zig`](examples/quickstart.zig) | Quickstart demo from README |
| `zig build run-http` | [`examples/http_client.zig`](examples/http_client.zig) | HTTP client with SOCKS5/HTTP proxy, chunked upload, and gzip |
| `zig build run-sql -Dsqlite=true` | [`examples/sql.zig`](examples/sql.zig) | SQL connection pool (`DB`), `Conn`, `Tx`, `Stmt`, struct scanning, SQLite |
| `zig build run-bytes-strings` | [`examples/bytes_strings.zig`](examples/bytes_strings.zig) | `bytes.Buffer`, `strings.Builder`, UTF-8 `cut`/`lines`/`runes`/`Replacer` |
| `zig build run-slog` | [`examples/slog.zig`](examples/slog.zig) | Structured logging with `TextHandler`, `JSONHandler`, and chained `with()` |
| `zig build run-bench` | [`examples/bench.zig`](examples/bench.zig) | Micro-benchmarking (`b.loop()`, `B/op`, `allocs/op`, `runParallel`) |
| `zig build run-html-template` | [`examples/html_template.zig`](examples/html_template.zig) | Context-aware XSS auto-escaping for HTML/JS/CSS/URL templates |

<details>
<summary>Show all modular examples</summary>

| Example Step | Source File | Description |
| :--- | :--- | :--- |
| `zig build run` | [`examples/quickstart.zig`](examples/quickstart.zig) | Quickstart demo from README (`run-quickstart`) |
| `zig build run-http` | [`examples/http_client.zig`](examples/http_client.zig) | HTTP client with SOCKS5/HTTP proxy, chunked upload, and gzip |
| `zig build run-slog` | [`examples/slog.zig`](examples/slog.zig) | Structured logging with `TextHandler`, `JSONHandler`, and attributes |
| `zig build run-errgroup` | [`examples/errgroup.zig`](examples/errgroup.zig) | Bounded task group with error propagation and sibling cancellation |
| `zig build run-multipart` | [`examples/multipart.zig`](examples/multipart.zig) | RFC 2046 multipart form-data writer and streaming reader |
| `zig build run-hmac` | [`examples/hmac.zig`](examples/hmac.zig) | HMAC-SHA256, HMAC-MD5 signing and constant-time verification |
| `zig build run-archive` | [`examples/archive.zig`](examples/archive.zig) | In-memory TAR and ZIP archive creation and inspection |
| `zig build run-io` | [`examples/io.zig`](examples/io.zig) | Native buffered streaming, `io.copy`, `LimitReader`, `TeeReader`, `CancelSource`, `io.fs` |
| `zig build run-bufio` | [`examples/bufio.zig`](examples/bufio.zig) | `bufio.Scanner` tokenization, `scanLines`, `scanWords`, `scanRunes` |
| `zig build run-bytes-strings` | [`examples/bytes_strings.zig`](examples/bytes_strings.zig) | `bytes.Buffer`, `strings.Builder`, UTF-8 `cut`/`lines`/`runes`/`Replacer` |
| `zig build run-compress` | [`examples/compress.zig`](examples/compress.zig) | `gzip`, `zlib`, `flate`, `lzw`, and `bzip2` streaming compression/decompression |
| `zig build run-container` | [`examples/container.zig`](examples/container.zig) | Doubly-linked list (`List`), Min-heap (`Heap`), circular ring buffer (`Ring`) |
| `zig build run-crypto` | [`examples/crypto.zig`](examples/crypto.zig) | One-shot and streaming SHA-256 and MD5 cryptographic digests |
| `zig build run-encoding` | [`examples/encoding.zig`](examples/encoding.zig) | CSV, Binary/Varint, Base64, Hex, XML, and ASCII85 |
| `zig build run-base32` | [`examples/base32.zig`](examples/base32.zig) | RFC 4648 Base32 encoding, `StdEncoding`, `HexEncoding`, TOTP unpadded |
| `zig build run-exec` | [`examples/exec.zig`](examples/exec.zig) | External command execution and concurrent piped standard I/O streams |
| `zig build run-flag` | [`examples/flag.zig`](examples/flag.zig) | Command-line flag parsing (`FlagSet`), argument bindings, and defaults |
| `zig build run-json` | [`examples/json.zig`](examples/json.zig) | RFC 8259 JSON streaming `Decoder`/`Encoder`, Token iterator, `marshal`/`unmarshal` |
| `zig build run-net` | [`examples/net.zig`](examples/net.zig) | IPv4/IPv6 parsing, CIDR, `net.listen`, `net.Dialer`, `net.pipe()`, `lookupPort` |
| `zig build run-textproto` | [`examples/textproto.zig`](examples/textproto.zig) | Line-oriented network protocol reader/writer, MIME headers, dot-stuffing |
| `zig build run-text-scanner` | [`examples/text_scanner.zig`](examples/text_scanner.zig) | `text.scanner` UTF-8 lexical token scanner |
| `zig build run-os` | [`examples/os.zig`](examples/os.zig) | File I/O streaming, directory operations, process environment variables |
| `zig build run-math` | [`examples/math.zig`](examples/math.zig) | `math.rand`, `math.big` arbitrary precision, and `math.bits` |
| `zig build run-path` | [`examples/path.zig`](examples/path.zig) | Glob pattern matching (`*`, `?`, `[a-z]`) and OS path separators |
| `zig build run-regexp` | [`examples/regexp.zig`](examples/regexp.zig) | Linear-time regex search, URL extraction, and pattern replacement |
| `zig build run-slices` | [`examples/slices.zig`](examples/slices.zig) | Generic slice (`sort`, `compact`) and Go 1.21 generic `maps` utilities |
| `zig build run-sync` | [`examples/sync.zig`](examples/sync.zig) | Concurrency primitives: `WaitGroup`, `Once`, `Mutex`, and `Pool(T)` |
| `zig build run-semaphore` | [`examples/semaphore.zig`](examples/semaphore.zig) | Weighted semaphore rate limiting with FIFO queue and `std.Io` sleep |
| `zig build run-tabwriter` | [`examples/tabwriter.zig`](examples/tabwriter.zig) | Elastic Tabstops column alignment for terminal tables |
| `zig build run-template` | [`examples/template.zig`](examples/template.zig) | Data-driven template engine (`Template`), pipelines, conditions, range loops |
| `zig build run-html` | [`examples/html.zig`](examples/html.zig) | HTML entity escaping and unescaping |
| `zig build run-html-template` | [`examples/html_template.zig`](examples/html_template.zig) | Context-aware auto-escaping against XSS, HTML/JS/CSS/URL sanitization |
| `zig build run-sql` | [`examples/sql.zig`](examples/sql.zig) | SQL connection pool (`DB`), `Conn`, `Tx`, `Stmt`, struct scanning, SQLite (`-Dsqlite=true`) |
| `zig build run-time` | [`examples/time.zig`](examples/time.zig) | Duration parsing (`parseDuration`), timestamp arithmetic, cooperative sleep |
| `zig build run-time-formatting` | [`examples/time_formatting.zig`](examples/time_formatting.zig) | Go layout formatting & parsing (`RFC3339`, `RFC1123`, `DateTime`), civil calendar |
| `zig build run-rate-limiter` | [`examples/rate_limiter.zig`](examples/rate_limiter.zig) | `x/time/rate` token bucket rate limiter, burst capacity, `wait(io, deadline)` |
| `zig build run-mime` | [`examples/mime.zig`](examples/mime.zig) | Media type parsing/formatting, extension lookup, and `quotedprintable` |
| `zig build run-mail` | [`examples/mail.zig`](examples/mail.zig) | RFC 5322 email address parsing (`Address`), `parseAddressList`, `readMessage` |
| `zig build run-url` | [`examples/url.zig`](examples/url.zig) | RFC 3986 URL parsing, query parameter mutation (`Values`), escaping |
| `zig build run-utf8` | [`examples/utf8.zig`](examples/utf8.zig) | RFC 3629 UTF-8 decoding (`decodeRune`, `decodeLastRune`), encoding, validation |
| `zig build run-unicode` | [`examples/unicode.zig`](examples/unicode.zig) | `unicode` rune classification, case folding, and `unicode.utf16` transcoding |
| `zig build run-strconv` | [`examples/strconv.zig`](examples/strconv.zig) | Base conversion, float/int formatting, and Go string quoting/unquoting |
| `zig build run-hash-checksums` | [`examples/hash_checksums.zig`](examples/hash_checksums.zig) | CRC-32/64, Adler-32, FNV-1/1a, and streaming `hash.Hash` interface |
| `zig build run-singleflight` | [`examples/singleflight.zig`](examples/singleflight.zig) | `sync.SingleFlight` duplicate suppression and result sharing |
| `zig build run-smtp-udp-dns` | [`examples/smtp_udp_dns.zig`](examples/smtp_udp_dns.zig) | UDP datagram `PacketConn`, RFC 1035 DNS `Resolver`, RFC 5321 SMTP `sendMail` |
| `zig build run-expvar` | [`examples/expvar.zig`](examples/expvar.zig) | Thread-safe runtime metrics & JSON export |
| `zig build run-index` | [`examples/index.zig`](examples/index.zig) | `index.suffixarray` fast substring search |
| `zig build run-image` | [`examples/image.zig`](examples/image.zig) | `image`, `image.color`, `image.draw`, PNG, and GIF89a encode/decode |
| `zig build run-debug` | [`examples/debug.zig`](examples/debug.zig) | `elf`, `macho`, `pe`, `plan9obj`, and `dwarf` binary/debug parsers |
| `zig build run-testing` | [`examples/testing.zig`](examples/testing.zig) | `testing.iotest` fault injection and `testing.quick` property-based testing |
| `zig build run-bench` | [`examples/bench.zig`](examples/bench.zig) | Micro-benchmarking (`b.loop()`, `MB/s`, `B/op`, `allocs/op`, `runParallel`) |

</details>

To execute **all examples at once**:

```bash
zig build run-examples
```

---

## Building & Testing

This project targets **Zig 0.17.x** with strict memory leak detection and assertions enabled:

```bash
# Run all unit and integration tests (zero C dependencies)
zig build test --summary all

# Run tests with SQLite driver and ThreadSanitizer enabled
zig build test -Dsqlite=true -Dtsan=true --summary all

# Run all modular examples
zig build run-examples
zig build run-sql -Dsqlite=true

# Run the quickstart demo
zig build run

# Generate interactive web API documentation (emitted to zig-out/docs)
zig build docs

# Full local CI check (fmt-check + build + test with SQLite/TSan + all examples)
make ci
```

---

## License

This project is licensed under the [MIT License](LICENSE).
