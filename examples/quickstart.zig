//! Quickstart example featured in README.md.
//! Run with: zig build run (or zig build run-quickstart)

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
