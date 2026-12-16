//! Per-entity SplitMix64 streams for reproducible simulations.
//! Give each decision a stable purpose number. Scheduling and unrelated
//! decisions then have no effect on the sequence a particular entity sees.
//! These streams are for simulation, not security.
const std = @import("std");
const step = 0x9e3779b97f4a7c15;

fn scramble(input: u64) u64 {
    var value = input;
    value = (value ^ (value >> 30)) *% 0xbf58476d1ce4e5b9;
    value = (value ^ (value >> 27)) *% 0x94d049bb133111eb;
    return value ^ (value >> 31);
}

/// Return a fresh stream at the start of this decision. Keep the result
/// locally for multiple draws. All four inputs are part of the replay format.
pub fn at(seed: u64, id: u64, tick: u64, purpose: u64) Rng {
    var state = seed ^ 0x51afd7ed558ccd;
    for ([_]u64{ id, tick, purpose *% 0xd6e8feb86659fd93 }) |offset| {
        state = scramble(state +% step) +% offset;
    }
    return .{ .s = state };
}

pub const Rng = struct {
    s: u64,

    pub fn next(self: *Rng) u64 {
        self.s +%= step;
        return scramble(self.s);
    }

    /// Uniform 53-bit fraction in [0, 1).
    pub fn float(self: *Rng) f64 {
        const bits: f64 = @floatFromInt(self.next() >> 11);
        return bits * 0x1p-53;
    }

    /// Linear interpolation. Floating-point rounding can reach hi.
    pub fn range(self: *Rng, lo: f64, hi: f64) f64 {
        return lo + (hi - lo) * self.float();
    }

    /// A value below n (nonzero). Modulo reduction preserves existing
    /// replays and has a small bias when n does not divide 2^64.
    pub fn below(self: *Rng, n: u64) u64 {
        std.debug.assert(n != 0);
        return self.next() % n;
    }
};

test "reference streams from Dinosaur Park 46a5601, native/src/rng.zig" {
    const max = std.math.maxInt(u64);
    const cases = [_]struct { key: [4]u64, draws: [3]u64 }{
        .{ .key = .{ 0, 0, 0, 0 }, .draws = .{ 0xd94565bda0fdd02a, 0xee8b16f901ff4d65, 0x2e44cd540272cdae } },
        .{ .key = .{ 42, 123, 7200, 9 }, .draws = .{ 0x8e686c6beb0e7d53, 0x6e1ac995f646a162, 0x021a279e63b1de43 } },
        .{ .key = .{ max, max, max, max }, .draws = .{ 0xae6bae983ac2b8ed, 0xedf0a8dcfa638b8c, 0x55be7c192558c348 } },
    };
    for (cases) |case| {
        const seed, const id, const tick, const purpose = case.key;
        var stream = at(seed, id, tick, purpose);
        for (case.draws) |draw| try std.testing.expectEqual(draw, stream.next());
    }
}

test "helpers each consume exactly one draw" {
    var stream = at(42, 123, 7200, 9);
    var raw = stream;
    const fraction: f64 = @floatFromInt(raw.next() >> 11);
    try std.testing.expectEqual(fraction * 0x1p-53, stream.float());
    try std.testing.expectEqual(raw.next() % 7, stream.below(7));
    try std.testing.expectEqual(-2 + 4 * raw.float(), stream.range(-2, 2));
    try std.testing.expectEqual(raw.next(), stream.next());
}
