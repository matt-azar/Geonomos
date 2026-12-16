//! Fixed partitions on the caller's Zig I/O runtime. No global worker state.
const std = @import("std");
pub const chunk_size = 256;
pub fn chunks(rows: usize) usize {
    return rows / chunk_size + @as(usize, @intFromBool(rows % chunk_size != 0));
}

pub fn laneCount(workers: usize, items: usize) !usize {
    if (workers == 0 or workers > 64) return error.InvalidWorkerCount;
    return @min(workers, items);
}

/// Run once per nonempty logical lane, with its index and the total count.
/// A lane can reuse private scratch for items i, i + count, i + 2*count ...
/// A lane is a partition of the input, independent of OS thread identity.
pub fn lanes(io: std.Io, workers: usize, items: usize, context: anytype, comptime body: fn (@TypeOf(context), usize, usize) void) !void {
    const count = try laneCount(workers, items);
    if (count == 0) return;
    var group: std.Io.Group = .init;
    for (1..count) |lane| group.async(io, body, .{ context, lane, count });
    body(context, 0, count);
    try group.await(io);
}

/// Each callback owns [first,end) and output slot 'chunk'. Read shared inputs
/// from a snapshot. Merge outputs by chunk number after this call returns.
/// Passing one worker always runs inline. The runtime may use fewer helpers.
pub fn each(io: std.Io, workers: usize, rows: usize, context: anytype, comptime body: fn (@TypeOf(context), usize, usize, usize) void) !void {
    const Lane = struct {
        ctx: @TypeOf(context),
        count: usize,
        fn run(self: *const @This(), first_chunk: usize, stride: usize) void {
            var chunk = first_chunk;
            while (chunk < chunks(self.count)) : (chunk += stride) {
                const first = chunk * chunk_size;
                body(self.ctx, chunk, first, @min(first +| chunk_size, self.count));
            }
        }
    };
    const work: Lane = .{ .ctx = context, .count = rows };
    try lanes(io, workers, chunks(rows), &work, Lane.run);
}

test "a lane has one scratch owner even if the runtime runs inline" {
    const Scratch = struct {
        counts: [6]usize = @splat(0),
        fn run(self: *@This(), lane: usize, count: usize) void {
            self.counts[lane] += count;
        }
    };
    const t = std.testing;
    var scratch: Scratch = .{};
    try lanes(t.io, 4, 0, &scratch, Scratch.run);
    try lanes(t.io, 6, 3, &scratch, Scratch.run);
    try t.expectEqualSlices(usize, &.{ 3, 3, 3, 0, 0, 0 }, &scratch.counts);
    try t.expectError(error.InvalidWorkerCount, lanes(t.io, 65, 0, &scratch, Scratch.run));
}

test "complete partial chunks once, with ordered outputs across worker counts" {
    const Work = struct {
        values: [1027]u64 = @splat(0),
        sizes: [5]usize = @splat(0),
        fn fill(self: *@This(), chunk: usize, first: usize, end: usize) void {
            self.sizes[chunk] += end - first;
            for (first..end) |id| {
                var stream = @import("rng.zig").at(37, id, 10, 1);
                self.values[id] = stream.next();
            }
        }
    };
    var reference: Work = .{};
    try each(std.testing.io, 1, 1027, &reference, Work.fill);
    try std.testing.expectEqualSlices(usize, &.{ 256, 256, 256, 256, 3 }, &reference.sizes);
    for ([_]usize{ 2, 4, 64 }) |workers| {
        var actual: Work = .{};
        try each(std.testing.io, workers, 0, &actual, Work.fill);
        try each(std.testing.io, workers, 1027, &actual, Work.fill);
        try std.testing.expectEqualDeep(reference, actual);
    }
    try std.testing.expectError(error.InvalidWorkerCount, each(std.testing.io, 0, 0, &reference, Work.fill));
}
