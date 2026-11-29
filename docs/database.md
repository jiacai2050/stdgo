# database/sql: Design, Usage Guide, and Go Comparison

`stdgo.database.sql` provides a Zig 0.17 counterpart to Go's standard library `database/sql`, including connection pooling, transactions, prepared statements, and streaming result-set scanning.

---

## 1. Core Architecture and Design Principles

1. **Explicit Dependency Injection (No Hidden State)**:
   - No implicit global state or global driver registry (unlike Go's package-import `init()` and `sql.Register`). `Allocator`, `std.Io`, and `driver.Driver` are all explicitly passed into `DB.open` by the caller.
2. **Stack-Allocated Parameter Binding (Zero-Allocation Bindings)**:
   - Instead of Go's runtime `[]any` boxing, parameter binding allocates fixed-size buffers on the stack at compile time based on the tuple or struct type, with zero heap allocation overhead.
3. **Compile-Time Strongly Typed Scanning (Comptime Struct Scanning)**:
   - `nextStruct` / `nextStructOwned` and `scanStruct` / `scanStructOwned` decode rows into target structs at compile time strictly by **case-sensitive column name** (supporting arbitrary column order and `SELECT *` subset projection with zero reflection overhead).
4. **Unified Timeout Control (Monotonic Awake Deadline)**:
   - Operations involving I/O or pool waiting accept a `Deadline`. Time is tracked using the monotonic `std.Io.Clock.awake` clock, so timeout budgets are not consumed while the system is asleep.

---

## 2. Quick Start

### 2.1 Pool Initialization and Configuration

```zig
const std = @import("std");
const stdgo = @import("stdgo");
const sql = stdgo.database.sql;

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const io = init.io;

    // 1. Initialize the driver (like std.mem.Allocator / std.Io, the driver must outlive DB)
    var sqlite_drv = sql.sqlite.SQLiteDriver.init(allocator, .{
        .busy_timeout_ms = 5000,
        .foreign_keys = true,
        .journal_mode = .wal,
        .synchronous = .normal,
    });

    // 2. Open the connection pool
    const db = try sql.DB.open(
        allocator,
        io,
        sqlite_drv.driver(),
        "file:test.db?mode=memory&cache=shared",
    );
    defer db.close();

    // 3. Configure connection pool settings
    db.setMaxOpenConns(10);
    db.setMaxIdleConns(5);
    db.setConnMaxLifetime(std.time.ns_per_hour);
    db.setConnMaxIdleTime(10 * std.time.ns_per_min);

    // 4. Health check
    try db.ping(.none);
}
```

Common `SQLiteDriver.Config` options:
- `create` (default `true`): Whether to automatically create an empty database file in read-write mode if it does not exist; when `false`, a missing file returns `error.SQLiteOpenFailed`.
- `read_only` (default `false`): Open in read-only mode (`SQLITE_OPEN_READONLY` + `PRAGMA query_only = ON`).
- `journal_mode` (`?JournalMode`):
  - `.delete`: Default rollback journal mode; deletes the journal file after each transaction commit.
  - `.truncate`: Truncates the journal file to 0 bytes on commit instead of deleting it, which is faster on filesystems where file deletion is expensive.
  - `.persist`: Zeroes out the journal header on commit without deleting the file, avoiding directory metadata updates on every commit.
  - `.memory`: Stores the rollback journal in memory; fast, but a crash or power loss mid-transaction may corrupt the database file.
  - `.wal`: Write-Ahead Logging; readers and writers do not block each other. Recommended for concurrent workloads.
  - `.off`: Disables the rollback journal completely; rollbacks are unavailable and crashes can easily corrupt the database. Suitable only for rebuildable temporary data.
- `synchronous` (`?Synchronous`):
  - `.off`: No `fsync`; fastest, but a system crash or power loss may corrupt the database.
  - `.normal`: Syncs at critical moments; safe from corruption when paired with `.wal` (at most the last few committed transactions may be lost on power failure). Recommended with `.wal`.
  - `.full`: Syncs on every critical write, guaranteeing committed transactions survive power loss; default for rollback journal modes.
  - `.extra`: Extends `.full` with directory syncs when deleting journal files for extra durability on power loss.

### 2.2 Parameter Binding Rules (Bind)

`stdgo` distinguishes between positional and named parameters. Mixing the two is disallowed, and count or type mismatches fail immediately:

- **Positional parameters (`?`)**: Pass an anonymous tuple `.{ ... }`.
  ```zig
  _ = try db.exec(
      "INSERT INTO users (name, age, balance) VALUES (?, ?, ?)",
      .{ "Alice", 30, 100.50 },
      .none,
  );
  ```
- **Named parameters (`:name`, `@name`, `$name`)**: Pass an anonymous struct literal `.{ .name = ... }`.
  ```zig
  _ = try db.exec(
      "INSERT INTO users (name, age) VALUES (:name, :age)",
      .{ .name = "Bob", .age = 25 },
      .none,
  );
  ```
- **No parameters**: Pass an empty tuple `.{}`.
  ```zig
  _ = try db.exec("DELETE FROM users", .{}, .none);
  ```
- **Validation rules**:
  - Passing a positional tuple when the SQL contains named placeholders (such as `:name`) returns `error.SQLitePositionalArgForNamedParam`.
  - A mismatch between the number of arguments and placeholders returns `error.SQLiteParameterCountMismatch`.

### 2.3 Executing Write Operations (Exec)

```zig
const res = try db.exec(
    "UPDATE users SET balance = balance + ? WHERE id = ?",
    .{ 50.0, 1 },
    .none,
);

const affected = try res.rowsAffected();
std.debug.print("Rows affected: {d}\n", .{affected});
```

### 2.4 Querying a Single Row (QueryRow & scanStruct)

```zig
const UserSummary = struct {
    name: []const u8,
    balance: f64,
};

var row = db.queryRow("SELECT name, balance FROM users WHERE id = ?", .{1}, .none);
defer row.close();

const user = row.scanStruct(UserSummary, .none) catch |err| switch (err) {
    error.ErrNoRows => {
        std.debug.print("User not found\n", .{});
        return;
    },
    else => return err,
};

std.debug.print("User: {s}, Balance: {d:.2}\n", .{ user.name, user.balance });
```

If you need to retain `[]const u8` / `Blob` fields in the struct after `row.close()`, use `scanStructOwned` (similar to `std.json.Parsed(T)`, returning a `sql.Owned(T)` wrapper that automatically deep-copies slices and immediately closes `row` to return the connection to the pool), and release it with `defer owned.deinit()`:

```zig
var owned_row = db.queryRow("SELECT name, balance FROM users WHERE id = ?", .{1}, .none);
const owned = try owned_row.scanStructOwned(allocator, UserSummary, .none);
defer owned.deinit();

// The connection is already returned to the pool; owned.value.name is safe to hold across scopes
std.debug.print("Owned user: {s}\n", .{owned.value.name});
```

### 2.5 Querying Multiple Rows (Query & nextStruct)

```zig
const User = struct {
    id: i64,
    name: []const u8,
    age: i64,
    balance: f64,
};

var rows = try db.query("SELECT id, name, age, balance FROM users WHERE age >= ?", .{18}, .none);
defer rows.close();

// Inspect column metadata
const col_count = rows.columnCount();
for (0..col_count) |i| {
    const col_type = try rows.columnType(i);
    std.debug.print("Col #{d}: {s} ({s})\n", .{
        i,
        col_type.name(),
        col_type.databaseTypeName() orelse "UNKNOWN",
    });
}

// Streaming strongly typed iteration
while (try rows.nextStruct(User, .none)) |u| {
    std.debug.print("User #{d}: {s}, Age: {d}\n", .{ u.id, u.name, u.age });
}

// Check for errors encountered during iteration
if (rows.err()) |err| return err;
```

> [!IMPORTANT]
> **Borrowed Lifetime of Strings and Slices (and `scanStructOwned`)**:
> - `scanStruct` / `scanStructOwned` / `nextStruct` / `nextStructOwned` map fields strictly by **case-sensitive column name** (independent of `SELECT` column order, ignoring extra columns not declared on the struct). Alias expression columns with `AS`. Missing fields return `error.ColumnNotFound`; duplicate column names return `error.AmbiguousColumnName`.
> - Scanned `[]const u8` values (strings or `Blob` data) borrow directly from the driver's internal buffers and are freed or reused once `rows.close()` or `row.close()` is called. To keep data alive after closing the result set, use `row.scanStructOwned(allocator, T, .none)` for single rows or `rows.nextStructOwned(allocator, T, .none)` for multi-row iteration (both return `sql.Owned(T)` with deep-copied slices, released via `defer owned.deinit()`).
> - Column name and type name slices returned by `rows.columnName(i)` and `rows.columnType(i)` also borrow from driver-internal memory and remain valid only until `rows.close()`.
> - For plain value structs containing no slices or pointers (e.g., `struct { count: i64 }`), `row.scanStruct()` automatically closes and returns the connection on success; pairing with `defer row.close()` is still recommended (it is idempotent).

### 2.6 Transactions (ACID Transactions)

```zig
var tx = try db.beginTx(.{
    .isolation = .serializable,
    .read_only = false,
}, .none);
// Use defer rather than errdefer to cover both error and early-return paths without leaking the connection;
// if commit() already succeeded, rollback() returns error.TxDone (without touching the DB), safely ignored by catch {}.
defer tx.rollback(.none) catch {};

_ = try tx.exec("UPDATE accounts SET balance = balance - 100 WHERE id = 1", .{}, .none);
_ = try tx.exec("UPDATE accounts SET balance = balance + 100 WHERE id = 2", .{}, .none);

// Commit the transaction
try tx.commit(.none);
```

### 2.7 Prepared Statements (Stmt)

```zig
var stmt = try db.prepare(
    "INSERT INTO users (name, age, balance) VALUES (:name, :age, :balance)",
    .none,
);
defer stmt.close();

const batch = [_]struct { name: []const u8, age: i64, balance: f64 }{
    .{ .name = "Charlie", .age = 22, .balance = 50.0 },
    .{ .name = "Dave", .age = 28, .balance = 80.0 },
};

for (batch) |item| {
    _ = try stmt.exec(item, .none);
}
```

> [!NOTE]
> **Connection Exclusivity, Parameter Lifetimes, and Multi-Statement Semantics**:
> - **`DB.prepare()` holds an exclusive connection from the pool** until `stmt.close()` is called (unlike Go's `database/sql`, where logical statements are shared across the pool). Scope statements locally with `defer stmt.close()`, and avoid caching `DB.prepare()` statements across requests to prevent pool exhaustion.
> - `exec()` binds slice parameters with zero copy (`SQLITE_STATIC`) and automatically resets the statement and clears bindings before returning. Parameterless `exec()` calls (`.{}`) support executing multiple sequential SQL statements (such as schema creation or migration scripts).
> - `query()` copies slice parameters inside the driver (`SQLITE_TRANSIENT`), so caller temporary buffers do not need to outlive `rows.close()`. `prepare()` and parameterized `exec()` strictly require a single SQL statement and return `error.SQLiteMultipleStatements` if trailing executable statements are present.
> - `Tx.commit()` / `Tx.rollback()` or an early `stmt.close()` automatically closes and invalidates any associated `Rows` and `Stmt`, preventing dangling cursors and use-after-free bugs.
> - `stdgo.time.Time` binds as Unix seconds (`i64`) by default; scanning supports Unix seconds as well as `RFC3339Nano`, `RFC3339`, `2006-01-02 15:04:05`, and `2006-01-02` strings. For sub-second write precision, format explicitly or implement a custom `.bind()`.
> - To inspect detailed SQLite error messages (such as constraint violations or syntax error details), acquire a dedicated connection via `var conn = try db.conn(.none); defer conn.close();` and call `conn.lastError()`, or call `rows.lastError()` on `Rows`. `conn.close()` is idempotent and automatically closes and invalidates any unclosed `Tx`, `Stmt`, or `Rows` derived from it (returning `error.ConnDone`).
> - To access driver-specific low-level capabilities (such as the native SQLite C API), call `conn.raw(ctx, callback)` on a borrowed `Conn`, safely cast via `SQLiteDriver.SQLiteConn.fromDriverConn(raw_conn)`, and access `sc.handle()` (checks the vtable pointer internally and returns `null` on mismatch; do not re-enter `Conn` methods inside the callback or let the underlying handle escape the callback).

---

## 3. Type System and `bind` / `scan` Protocol

Driver-level values are represented by `driver.Value`:

```zig
pub const Value = union(enum) {
    null,
    int: i64,
    float: f64,
    bool: bool,
    string: []const u8,
    bytes: []const u8,

    pub fn bind(val: anytype) Value { ... }
    pub fn scan(self: Value, comptime T: type) !T { ... }
};
```

### 3.1 Binary Large Objects (BLOB)

In Zig, both strings and byte slices have type `[]const u8`. To prevent binary data from being treated as SQL `TEXT` (and prematurely truncated on `\x00` bytes), `stdgo` provides a dedicated `sql.Blob` type:

```zig
// Write a BLOB
const data = sql.blob("BIN\x00\xFF\xAA\x55");
_ = try db.exec("INSERT INTO files (payload) VALUES (?)", .{data}, .none);

// Read a BLOB
const FileRecord = struct { payload: sql.Blob };
const file = try row.scanStruct(FileRecord, .none);
std.debug.print("Blob len: {d}\n", .{file.payload.data.len});
```

### 3.2 Custom Type Extensions (Custom Valuer / Scanner)

Custom types can participate directly in `bind` and `scan` by implementing the corresponding methods:

- **Writing custom types**: Implement `pub fn bind(self: @This()) Value`
  ```zig
  const CustomId = struct {
      id: i64,
      pub fn bind(self: @This()) sql.Value {
          return .{ .int = self.id };
      }
  };
  ```
- **Reading custom types**: Implement `pub fn scan(self: *@This(), v: Value) !void`
  ```zig
  const CustomJson = struct {
      count: usize = 0,
      pub fn scan(self: *@This(), v: sql.Value) !void {
          switch (v) {
              .string => |s| self.count = s.len,
              else => return error.ColumnTypeMismatch,
          }
      }
  };
  ```

---

## 4. Comparison with Go `database/sql`

| Aspect | stdgo (`database/sql`) | Go (`database/sql`) | Notes |
| :--- | :--- | :--- | :--- |
| **Memory & Environment Isolation** | Explicitly injects `allocator` and `std.Io` | Relies on implicit runtime and global GC | No hidden global state or global allocator; memory and I/O resources are supplied entirely by the caller. |
| **Driver Registration** | Explicitly instantiate driver and pass to `DB.open` | Package import `init()` + global `sql.Register` registry | Avoids import side effects; a single process can open multiple driver instances with different configurations simultaneously. |
| **Parameter Binding** | Anonymous tuples `.{}` and anonymous structs `.{ .name = ... }` | Variadic `args ...any` / `sql.Named` | Expanded on the stack at compile time with zero heap allocation; positional and named parameters are kept separate and cannot be mixed. |
| **Result-Set Scanning** | `rows.nextStruct(T)` compile-time direct decoding | `rows.Scan(&dest...)` / third-party `sqlx` | Scans multiple columns directly into strongly typed structs at compile time with no runtime reflection overhead. |
| **Timeouts & Cancellation** | Per-operation `Deadline` (monotonic `.awake`) | `context.Context` propagated through context trees | Explicit budget per operation; system sleep does not consume timeout quota; rollback timeouts are handled by the caller. |
| **In-Tx Stmt Lifecycle** | Automatically closed and invalidated on Commit / Rollback | Depends on driver implementation or manual caller close | Cleans up associated statements when a transaction ends; subsequent calls return `error.TxDone`, preventing leaks or lock contention after connection return. |
| **Custom Type Mapping** | Implement `.bind()` and `.scan()` methods | Implement `driver.Valuer` and `sql.Scanner` interfaces | Detected at compile time via `@hasDecl` with no dynamic interface dispatch (vtable) overhead. |
| **Binary Representation** | Dedicated `sql.Blob` / `sql.blob()` wrapper | Distinct native `[]byte` and `string` types | Zig does not distinguish byte slices from string slices; wrapping in `Blob` prevents truncation at `\0` as C-style text. |
| **Pool Statistics** | `DBStats` struct | `sql.DBStats` struct | Largely aligned fields covering max open connections, open count, in-use count, idle count, and wait statistics. |

---

## 5. Common Errors and Troubleshooting

- **`error.SQLitePositionalArgForNamedParam`**:
  The SQL contains named placeholders such as `:name` or `@name`, but a positional tuple (e.g., `.{ "val" }`) was passed. Switch to an anonymous struct such as `.{ .name = "val" }`.
- **`error.SQLiteParameterCountMismatch`**:
  The number of supplied arguments does not match the number of placeholders in the SQL statement.
- **`error.ConnDone`**:
  A dedicated connection borrowed via `db.conn()` has already been returned via `conn.close()`; operations cannot continue on that connection or any unclosed `Tx` / `Stmt` / `Rows` derived from it.
- **`error.StmtClosed`**:
  A prepared statement has already been closed via `stmt.close()`; you can no longer call `exec` / `query` on it or read from its associated `Rows`.
- **`error.IntegerOverflow`**:
  Returned when binding an unsigned integer that exceeds the `i64` range (such as a large `u64`), or when scanning an integer that overflows the target type's width.
- **`error.TxDone`**:
  The transaction has already been committed or rolled back; no further operations can be executed on the transaction or its `TxStmt`.
- **`error.ErrNoRows`**:
  `queryRow` matched no rows; equivalent to Go's `sql.ErrNoRows`.
- **`error.ColumnNotFound`**:
  A field on the target struct passed to `scanStruct` / `nextStruct` has no exact (case-sensitive) matching column name in the result set.
- **`error.AmbiguousColumnName`**:
  The result set contains multiple columns with the same name as a target struct field (common in `JOIN` queries); use `AS` to give each column a unique alias.
- **`error.ColumnCountMismatch`**:
  The length of the `[]Value` slice passed to `scanValues` or `Rows.next` does not match the number of columns returned by the query.
