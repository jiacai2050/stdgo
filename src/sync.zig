const waitgroup = @import("sync/waitgroup.zig");
const once = @import("sync/once.zig");
const mutex = @import("sync/mutex.zig");
const pool = @import("sync/pool.zig");
const errgroup = @import("sync/errgroup.zig");
const semaphore = @import("sync/semaphore.zig");
const singleflight = @import("sync/singleflight.zig");

pub const WaitGroup = waitgroup.WaitGroup;
pub const Once = once.Once;
pub const Mutex = mutex.Mutex;
pub const Pool = pool.Pool;
pub const ErrGroup = errgroup.Group;
pub const Semaphore = semaphore.Weighted;
pub const SingleFlight = singleflight.Group;

test {
    @import("std").testing.refAllDecls(@This());
    _ = waitgroup;
    _ = once;
    _ = mutex;
    _ = pool;
    _ = errgroup;
    _ = semaphore;
    _ = singleflight;
}
