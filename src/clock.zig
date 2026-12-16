//! Fixed-step time. The host provides elapsed nanoseconds, so replay never
//! needs to query a system clock. By default a slow frame creates debt instead of
//! discarding ticks or increasing the length of a simulation step.
const std = @import("std");
const t = std.testing;

pub const Clock = struct {
    pub const unit: u64 = std.time.ns_per_s * 1000;

    hz: u16,
    /// 1000 is real-time, 500 half speed, 4000 four times real-time.
    speed_milli: u16 = 1000,
    paused: bool = false,
    tick: u64 = 0,
    pending: u64 = 0,
    /// Fractional tick, in trillionths of a tick, independent of current speed.
    phase: u64 = 0,

    pub fn init(hz: u16) !Clock {
        if (hz == 0) return error.InvalidFrequency;
        return .{ .hz = hz };
    }

    pub fn valid(self: Clock) bool {
        return self.hz > 0 and self.speed_milli > 0 and self.phase < unit and
            self.pending <= std.math.maxInt(u64) - self.tick;
    }

    pub fn setSpeed(self: *Clock, milli: u16) !void {
        if (milli == 0) return error.InvalidSpeed;
        self.speed_milli = milli;
    }

    /// No rounding per frame, even at frequencies like 15 or 60 Hz.
    /// On overflow the clock is unchanged.
    pub fn accumulate(self: *Clock, elapsed_ns: u64) !void {
        try self.accumulateLimited(elapsed_ns, std.math.maxInt(u64));
    }

    /// Queue at most max_ticks newly due ticks from this frame. Discard
    /// excess whole ticks while retaining the fractional phase and any
    /// existing debt. Drain the queue each frame for a strict frame cap.
    pub fn accumulateLimited(self: *Clock, elapsed_ns: u64, max_ticks: u64) !void {
        if (!self.valid()) return error.InvalidClock;
        if (self.paused) return;
        const scaled = @as(u128, elapsed_ns) * self.hz * self.speed_milli + self.phase;
        const due = @min(scaled / unit, max_ticks);
        if (due > std.math.maxInt(u64) - self.tick - self.pending) return error.TickOverflow;
        self.pending += @intCast(due);
        self.phase = @intCast(scaled % unit);
    }

    /// Consume one due tick. A host can stop here at any per-frame budget.
    pub fn take(self: *Clock) ?u64 {
        if (self.paused or self.pending == 0) return null;
        self.pending -= 1;
        self.tick += 1;
        return self.tick;
    }

    /// Explicit step, also usable when paused. Pays down debt first.
    pub fn step(self: *Clock) !u64 {
        if (self.tick == std.math.maxInt(u64)) return error.TickOverflow;
        self.pending -|= 1;
        self.tick += 1;
        return self.tick;
    }

    /// Rendering fraction between the previous and current states.
    pub fn alpha(self: Clock) f64 {
        if (self.pending != 0) return 1;
        return @as(f64, @floatFromInt(self.phase)) / unit;
    }
};

test "uneven frame partitions and speed changes preserve sub-tick time" {
    var split = try Clock.init(15);
    var joined = split;
    for (0..1000) |_| try split.accumulate(1_000_001);
    try joined.accumulate(1_000_001_000);
    try t.expectEqualDeep(split, joined);
    try t.expectEqual(15, split.pending);
    for (1..16) |tick| try t.expectEqual(tick, split.take().?);
    try t.expect(split.take() == null);
    try t.expectApproxEqAbs(0.000015, split.alpha(), 1e-12);
    try split.setSpeed(500);
    try split.accumulate(std.time.ns_per_s);
    try t.expectEqual(7, split.pending);
    try split.setSpeed(4000);
    try split.accumulate(25_000_000);
    try t.expectEqual(9, split.pending);
    try t.expectEqual(1.0, split.alpha());
}

test "pause freezes debt, explicit step advances once, overflow is atomic" {
    var clock = try Clock.init(60);
    try clock.accumulate(std.time.ns_per_s);
    clock.paused = true;
    try clock.accumulate(std.math.maxInt(u64));
    try t.expect(clock.take() == null);
    try t.expectEqual(1, try clock.step());
    try t.expectEqual(59, clock.pending);
    clock.paused = false;
    try t.expectEqual(2, clock.take().?);
    try t.expectError(error.InvalidFrequency, Clock.init(0));
    try t.expectError(error.InvalidSpeed, clock.setSpeed(0));
    clock.tick = std.math.maxInt(u64) - clock.pending;
    const before = clock;
    try t.expectError(error.TickOverflow, clock.accumulate(std.time.ns_per_s));
    try t.expectEqualDeep(before, clock);
    while (clock.take()) |_| {}
    try t.expectError(error.TickOverflow, clock.step());
}

test "bounded catch-up preserves phase and existing debt, even near tick overflow" {
    var c = try Clock.init(15);
    try c.accumulate(100_000_000);
    try c.accumulateLimited(1_010_000_000, 8);
    try t.expectEqual(9, c.pending);
    try t.expectEqual(650_000_000_000, c.phase);
    while (c.take()) |_| {}
    try c.accumulateLimited(1_010_000_000, 0);
    try t.expectEqual(0, c.pending);
    try t.expectEqual(800_000_000_000, c.phase);
    c.tick = std.math.maxInt(u64) - 8;
    try c.accumulateLimited(std.math.maxInt(u64), 8);
    const before = c;
    try t.expectError(error.TickOverflow, c.accumulateLimited(std.time.ns_per_s, 8));
    try t.expectEqualDeep(before, c);
}
