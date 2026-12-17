//! Adapter used exclusively in an isolated standalone comparison. The
//! simulator calls one world at a time and supplies its own chunk lists.
const std = @import("std");
const jobs = @import("geonomos").jobs;
const gd = @import("storage.zig").host;
const List = @import("spatial.zig").List;
const check = @import("check.zig");

pub const MOST = 64;
pub const CHUNK = jobs.chunk_size;
pub const chunks = jobs.chunks;
pub var threads: usize = 1;
pub var chunks_caller: usize = 0;
pub var chunks_helpers: std.atomic.Value(usize) = .init(0);
var runtime: ?std.Io = null;

pub fn start(io: std.Io, workers: usize) !void {
    _ = try jobs.laneCount(workers, MOST);
    threads = workers;
    runtime = io;
}

pub fn halt() void {
    threads = 1;
    runtime = null;
}
pub const quiet = halt;

pub fn each(ctx: anytype, rows: usize, comptime body: fn (@TypeOf(ctx), usize, usize, usize) void) void {
    const Work = struct {
        owner: std.Thread.Id,
        single: bool,
        object: @TypeOf(ctx),

        fn run(w: *const @This(), chunk: usize, first: usize, end: usize) void {
            if (threads == 1 or w.single) return body(w.object, chunk, first, end);
            if (w.owner == std.Thread.getCurrentId()) {
                chunks_caller += 1;
            } else {
                _ = chunks_helpers.fetchAdd(1, .monotonic);
            }
            body(w.object, chunk, first, end);
        }
    };
    const work = Work{ .owner = std.Thread.getCurrentId(), .object = ctx, .single = chunks(rows) <= 1 };
    jobs.each(runtime orelse std.Io.failing, threads, rows, &work, Work.run) catch |err| @panic(@errorName(err));
}
