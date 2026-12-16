//! Fixed work, one stream and one draw per entity per tick.
const std = @import("std");
const geo = @import("geonomos");

pub fn main(init: std.process.Init) !void {
    const entities = 4096;
    const ticks = 1024;
    var checksum: u64 = 0;
    const start = std.Io.Clock.awake.now(init.io);
    for (0..ticks) |tick| {
        for (0..entities) |id| {
            var stream = geo.rng.at(73, id, tick, 0);
            checksum +%= stream.next();
        }
    }
    std.mem.doNotOptimizeAway(checksum);
    const elapsed = start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds();
    if (checksum != 0x86d36c9f491dd42b) return error.UnexpectedStreamChecksum;
    std.debug.print("{d} streams + first draw in {d} ns, checksum 0x{x}\n", .{
        entities * ticks, elapsed, checksum,
    });
}
