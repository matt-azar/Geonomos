//! Fixed partitions on the caller's Zig I/O runtime. No global worker state.
const std = @import("std");
pub const chunk_size = 256;
pub fn chunks(rows: usize) usize {
    return rows / chunk_size + @as(usize, @intFromBool(rows % chunk_size != 0));
}

/// Each callback owns [first,end) and output slot 'chunk'. Read shared inputs
/// from a snapshot. Merge outputs by chunk number after this call returns.
/// Passing one worker always runs inline. The runtime may use fewer helpers.
pub fn each(io: std.Io, workers: usize, rows: usize, context: anytype, comptime body: fn (@TypeOf(context), usize, usize, usize) void) !void {
    if (workers == 0 or workers > 64) return error.InvalidWorkerCount;
    if (rows == 0) return;
    const lanes = @min(workers, chunks(rows));
    const Lane = struct {
        fn run(ctx: @TypeOf(context), count: usize, first_chunk: usize, stride: usize) void {
            var chunk = first_chunk;
            while (chunk < chunks(count)) : (chunk += stride) {
                const first = chunk * chunk_size;
                body(ctx, chunk, first, @min(first +| chunk_size, count));
            }
        }
    };
    var group: std.Io.Group = .init;
    for (1..lanes) |lane| group.async(io, Lane.run, .{ context, rows, lane, lanes });
    Lane.run(context, rows, 0, lanes);
    try group.await(io);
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
