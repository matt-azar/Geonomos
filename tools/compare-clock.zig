//! Isolated comparison with the standalone park clock. See docs/separation.md.
const std = @import("std");
const geo = @import("geonomos");
const park = @import("reference");
const t = std.testing;

test "standalone time across stalls, pauses, speed changes and manual steps" {
    var source = park.Clock{};
    var engine = try geo.Clock.init(park.HZ);
    const durations = [_]u64{ 0, 1, 16_666_667, 66_666_666, 66_666_667, 511_000_001, 4_300_000_123, std.math.maxInt(u64) };
    for (0..16_384) |i| {
        if (i % 17 == 0) {
            const speed = ([_]u8{ 1, 4, 0, 2, 0 })[i / 17 % 5];
            try source.setSpeed(speed);
            engine.paused = speed == 0;
            if (speed != 0) try engine.setSpeed(@as(u16, speed) * 1000);
        }
        const ns = durations[i % durations.len];
        const n = try source.frame(ns);
        try engine.accumulateLimited(ns, park.MAX_TICKS);
        try t.expectEqual(n, engine.pending);
        for (0..n) |_| try t.expectEqual(try source.step(), engine.take().?);
        if (i % 31 == 0) try t.expectEqual(try source.step(), try engine.step());
        try t.expectEqual(source.tick, engine.tick);
        try t.expectEqual(@as(u64, source.phase) * 1000, engine.phase);
        try t.expectEqual(source.alpha(), engine.alpha());
    }
}
