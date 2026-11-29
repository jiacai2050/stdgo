# Timeouts and Deadlines: Implementation Boundaries and Go Comparison

This document describes stdgo's current timeout behavior and implementation boundaries so you can pick the right APIs and understand resource state after a timeout. References to "Go" refer to the Go standard library's public APIs; `semaphore` and `rate` correspond to `golang.org/x/sync/semaphore` and `golang.org/x/time/rate`, respectively. As in Go, third-party implementations and database drivers still require cooperative cancellation checks—Go's `context` does not forcibly interrupt arbitrary code either.

## General Boundaries

- `stdgo.io.Deadline` represents either `.none` or an absolute timestamp on the `.awake` monotonic clock. It is not a cancellation signal; callers that want to share a time budget across layers must pass the same instance explicitly. It does not provide automatic expiration broadcast or a context tree.
- Timeouts are cooperative. Operations that rely on concurrent tasks cancel those tasks and wait for them to exit before returning, protecting borrowed buffers and connections. If the underlying I/O backend or a caller-provided reader ignores cancellation, the call may return past the deadline. If spawning the concurrent task fails, the operation returns the spawn error directly.
- A timeout does not mean the operation had no effect. A network write may have already transmitted a prefix; after a database write or transaction commit times out, the caller may need to verify the actual state. When a read completes at the same time as a timeout, the completed read result takes precedence.
- `Deadline.after(io, .zero)` expires immediately; for most optional timeout fields, a zero or negative value disables the timeout. In HTTP, a non-null `timeout_ns` takes precedence over `timeout`, even when set to `0`.

### Clock Sources and `.awake` Semantics

`stdgo.io.Deadline` is built consistently on Zig 0.17's `std.Io.Clock.awake` clock. The available Zig 0.17 clock sources and their underlying platform mappings compare as follows:

| Clock Source (`std.Io.Clock`) | Underlying Implementation (Linux / macOS) | Jumps / Steps Allowed | Counts System Sleep | Typical Use Cases |
| :--- | :--- | :--- | :--- | :--- |
| **`.real`** | `CLOCK_REALTIME` | **Yes** (NTP steps, manual clock changes) | Yes | Calendar dates, log timestamps, display time |
| **`.awake`** | `CLOCK_MONOTONIC` / `CLOCK_UPTIME_RAW` | **No** (strictly monotonic) | **No** (paused during sleep) | **I/O timeouts, RPC deadlines, lock waits, elapsed-time measurement** |
| **`.boot`** | `CLOCK_BOOTTIME` / `CLOCK_MONOTONIC_RAW` | **No** (strictly monotonic) | **Yes** (absolute time since boot) | System uptime, aligning long-running external tasks |
| **`.cpu_process`** / **`.cpu_thread`** | Process / thread CPU time | No | No | CPU profiling, compute usage accounting |

- **Platform mapping and properties**:
  - Maps to `CLOCK_MONOTONIC` on Linux and `CLOCK_UPTIME_RAW` on macOS.
  - **Strictly monotonic**: Unaffected by wall-clock jumps from manual clock changes, leap-second adjustments, or NTP step syncs; elapsed deltas are always non-negative.
  - **Excludes system suspend time**: Measures only time spent while the system is awake. While the machine is asleep or suspended, this clock pauses (unlike `.boot` / `CLOCK_BOOTTIME`, which tracks total time since boot).
- **Comparison with `.real` and `.boot`**:
  - `.real` (`CLOCK_REALTIME`): Vulnerable to large external clock adjustments. Using it for timeouts can cause spurious immediate timeouts or indefinite hangs during clock steps; never use it for timeouts or duration measurement.
  - `.boot` (`CLOCK_BOOTTIME`): Includes sleep time, which is appropriate for total uptime tracking. Used for timeout budgets, however, closing a laptop for a few hours and waking it would cause every in-flight I/O request to time out immediately on wake.
- **Rationale**:
  - A timeout represents an active time budget for computation and network I/O. Using `.awake` ensures system sleep does not burn through that budget, preserving the expected remaining wait time after wake.
  - Matches the clock basis used by Zig 0.17's native concurrency and networking primitives (such as `std.Io.Timeout` and `std.Io.Event.waitTimeout`).

## Comparison with Go

| Area | stdgo | Go | Current Differences and Limitations |
| --- | --- | --- | --- |
| Cancellation & deadlines | Pass `Deadline` explicitly; task cancellation is managed via `std.Io.Future` / `Group` | `context.Context` combines cancellation and deadlines | stdgo does not automatically propagate deadlines down the call stack and has no context expiration broadcast. |
| TCP dialing | Earliest of `Dialer.timeout`, `Dialer.deadline`, and the per-call deadline | `net.Dialer.Timeout`, `Deadline`, and `DialContext` | DNS resolution and connect deadlines in stdgo rely on backend cooperation; HTTP transport does not yet expose separate DNS or connect timeout settings. |
| TCP read/write | Per-call deadlines via `Conn.readDeadline` / `writeDeadline` | `net.Conn.SetDeadline`, `SetReadDeadline`, `SetWriteDeadline` | stdgo has no persistent connection-level deadlines, so you cannot alter an in-flight call by updating a deadline; failed writes do not return a partial byte count. |
| Accepting connections | `Listener.accept` does not take a deadline | `net.TCPListener.SetDeadline` | `accept` in stdgo does not support deadlines. |
| UDP | `UDPConn` supports `readFromDeadline`, `readDeadline`, and `writeDeadline` (for connected sockets) | `net.PacketConn` and UDP connections support read/write deadlines | stdgo's `PacketConn` interface has no deadline-aware methods, `writeTo` does not support deadlines, and wrapping as a generic `Conn` does not expose underlying deadline hooks. |
| Standalone DNS lookup | `Resolver.timeout` bounds a single lookup | `net.Resolver` lookup methods accept `context.Context` | stdgo lookup methods do not take an explicit deadline parameter; `lookupIP` queries A and AAAA records sequentially under the same timeout budget. |
| Total HTTP request deadline | Earlier of `Client.timeout` / `timeout_ns` and `Client.do`'s deadline; covers redirects and body reads | `http.Client.Timeout` and per-request context | Both depend on the transport implementation; stdgo cannot forcibly interrupt custom `RoundTripper` implementations or non-cooperative body readers. |
| HTTP phase deadlines | Supports deadlines for TLS handshake, response headers, `100-continue` wait, and idle connection reaping | `http.Transport` provides matching knobs and custom dialing via `DialContext` | stdgo has no transport-level custom dialer or separate DNS/connect deadlines; all phase deadlines are bounded by the overall request deadline. |
| SQL queries & pool wait | `DB`, `Conn`, `Stmt`, and `Rows` accept a deadline; the SQLite driver and connection pool check deadlines | `database/sql` `*Context` methods accept a context | Task cancellation and deadline expiration are checked before execution; mid-execution interruption depends on the driver (e.g., SQLite supports VM interruption). As in Go, drivers without interruption hooks run best-effort. |
| SQL transactions | `begin`, individual operations, `commit`, and `rollback` each take their own deadline | The context passed to `BeginTx` governs the whole transaction and triggers automatic rollback on cancellation | stdgo does not inherit `begin`'s deadline and does not roll back automatically; if a deadline has already expired before a call, the caller still owns the transaction and must clean it up explicitly. |
| `semaphore` / `rate` | `Weighted.acquire` and `Limiter.waitN` accept a deadline | Corresponding Go extension wait methods accept a context | Waiting in stdgo includes lock contention and exit cleanup, so a deadline is not a hard upper bound on return time; cancelling a rate limiter reservation is not guaranteed to restore all tokens. |
| Subprocesses | `Cmd.run(io)` waits for process exit; task cancellation is deferred while waiting | `exec.CommandContext` sends a kill signal to the process when the context ends | stdgo does not currently kill subprocesses on timeout; cancellation during wait is handled only after the child exits. |

## Networking and DNS

TCP, UDP, and HTTP operations all use the injected `std.Io`. Network operations with a deadline may spawn internal concurrent tasks; if task completion races with a timeout, an already-completed network read or write cannot be undone. A timed UDP receive may return a timeout after having already dequeued a datagram, and a timed send returning a timeout does not guarantee the datagram was not transmitted.

`net.pipe` uses an in-memory queue and polls to check deadlines while waiting for data or buffer space. It is not a kernel socket, so long waits incur scheduling and CPU overhead. The `io` passed when creating the pipe must remain alive until both ends are closed.

In the standalone `Resolver`, A and AAAA lookups share a single timeout budget. If the A query succeeds but the subsequent AAAA query times out, `lookupIP` returns a timeout error and discards the A records. The HTTP client uses hostname resolution from the injected I/O backend when dialing and does not consult `Resolver.timeout`.

### Platform Limitations (Windows / Zig 0.17.0)

- **Linux / macOS**: The `std.Io.Threaded` engine backed by epoll/io_uring/kqueue fully supports socket deadline interruption and request timeout cancellation, passing all race and integration tests.
- **Windows**: `batchDrainSubmittedWindows` in Zig 0.17.0's standard library (`lib/std/Io/Threaded.zig`) has an upstream bug when cancelling timed socket reads/writes (reading `.submission` from a union already set to `.unused`, triggering a safety panic). As a result, deadline-bounded socket I/O and HTTP client timeout cancellation are currently unstable on Windows pending an upstream Zig fix.

Related implementations: [TCP and pipe](../src/net/conn.zig), [UDP](../src/net/udp.zig), [DNS](../src/net/dns.zig), [dialing](../src/net/connect.zig), [socket wait utilities](../src/net/io_util.zig).

## HTTP

The built-in client's overall request deadline starts when the request is initiated and is shared across redirects and response body reads. `response_header_timeout` starts after the request body has been fully sent and does not cover reading the response body; the TLS handshake deadline applies only to the handshake phase. There is currently no separate body idle-read timeout or chunked request-body write timeout—control these via the overall request deadline.

When `expect_continue_timeout` is zero, negative, or unset, the client sends the request body immediately. If a final response arrives while waiting for `100-continue`, the body is not sent. Letting the wait expire proceeds with sending the body rather than failing the request. When the response `std.Io.Reader` consumes bytes already buffered internally, it does not invoke the underlying socket, so reading buffered data may not re-check the deadline.

Idle connection timeouts are enforced proactively by a background task. When enabled, `Transport` must keep a stable memory address from the first request until `deinit`, and the injected `io` must support concurrent tasks. Proxy connections are not currently pooled. Custom `RoundTripper` implementations receive the deadline parameter but must enforce it themselves; caller-supplied body readers must likewise cooperate with cancellation.

Related implementations: [client](../src/net/http/client.zig), [transport](../src/net/http/transport.zig), [connection pool](../src/net/http/pool.zig), [response body](../src/net/http/response.zig).

## SQL and Transactions

During SQLite virtual machine (VM) execution, a progress handler checks the deadline and cancellation signal roughly every 1,000 instructions. Opening a database, filesystem I/O, lock acquisition, or other operations that do not trigger the progress handler may return past the deadline; very short operations may also finish between checks. Connection pool condition waits honor deadlines, though mutex acquisition can still introduce delay.

Each operation in a transaction takes its own deadline; to enforce a shared budget, reuse the same absolute `Deadline` instance. If a deadline has already expired before `commit` or `rollback` is called, the caller still owns the transaction and can call `rollback(.none)` to clean up the connection. If the driver returns an error after executing the callback, the transaction is consumed and the connection is discarded outright to avoid returning a connection in an unknown state to the pool.

Related implementations: [database pool and transactions](../src/database/sql.zig), [driver interface](../src/database/sql/driver.zig), [SQLite driver](../src/database/sql/sqlite.zig).

## Synchronization and Rate Limiting

In `Weighted` semaphore waits, if a grant and a timeout occur simultaneously, the call may return success; acquiring internal locks and cleaning up the wait queue after cancellation can also extend past the deadline. When cancelling a `Limiter` reservation, the limiter accounts for subsequent reservations and configuration changes, so it is not guaranteed to return all reserved tokens.

Related implementations: [semaphore](../src/sync/semaphore.zig), [rate limiter](../src/time/rate.zig), [subprocesses](../src/os/exec.zig).

## Go API References

- [net.Conn and net.Dialer](https://pkg.go.dev/net)
- [net/http Client and Transport](https://pkg.go.dev/net/http)
- [database/sql](https://pkg.go.dev/database/sql) and [driver](https://pkg.go.dev/database/sql/driver)
- [os/exec](https://pkg.go.dev/os/exec)
- [x/sync/semaphore](https://pkg.go.dev/golang.org/x/sync/semaphore) and [x/time/rate](https://pkg.go.dev/golang.org/x/time/rate)
