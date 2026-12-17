//! Rolling timing samples. Durations are in nanoseconds.
const std = @import("std");
const t = std.testing;
pub const Stats = struct {
    mean: f64,
    low1: f64,
    p50: u64,
    p95: u64,
    p99: u64,
    worst: u64,
    spikes: usize,
    /// Sort the input in place. Low 1% is throughput over the slowest group.
    pub fn measure(samples: []u64, budget: u64) !Stats {
        if (samples.len == 0) return error.NoSamples;
        std.mem.sort(u64, samples, {}, std.sort.asc(u64));
        var total: u128 = 0;
        var slow: u128 = 0;
        var spikes: usize = 0;
        const n = samples.len;
        const tail = @max(1, n / 100);
        for (samples, 0..) |ns, i| {
            total += ns;
            if (i >= n - tail) slow += ns;
            if (ns > budget) spikes += 1;
        }
        return .{ .mean = number(total) / number(n), .low1 = number(tail) * std.time.ns_per_s / number(@max(slow, 1)), .p50 = samples[n / 2], .p95 = samples[n - (n - 1) / 20 - 1], .p99 = samples[n - (n - 1) / 100 - 1], .worst = samples[n - 1], .spikes = spikes };
    }
};
fn number(n: anytype) f64 {
    return @floatFromInt(n);
}

pub const Sample = struct { frame: u64, update: u64, draw: u64, triangles: u64 = 0, calls: u64 = 0 };
pub const Report = struct { frame: Stats, update: Stats, draw: Stats, max_triangles: u64, max_calls: u64 };
pub fn Window(comptime capacity: usize) type {
    if (capacity == 0) @compileError("empty timing window");
    return struct {
        const Self = @This();
        rows: [capacity]Sample = undefined,
        cursor: usize = 0,
        len: usize = 0,
        pub fn push(self: *Self, s: Sample) void {
            self.rows[self.cursor] = s;
            self.cursor = (self.cursor + 1) % capacity;
            self.len = @min(capacity, self.len + 1);
        }
        pub fn report(self: *const Self, budget: u64, scratch: []u64) !Report {
            if (scratch.len < self.len) return error.ShortScratch;
            var r = Report{ .frame = undefined, .update = undefined, .draw = undefined, .max_triangles = 0, .max_calls = 0 };
            for (self.rows[0..self.len]) |row| {
                r.max_calls = @max(r.max_calls, row.calls);
                r.max_triangles = @max(r.max_triangles, row.triangles);
            }
            inline for (.{ "frame", "update", "draw" }) |field| {
                for (self.rows[0..self.len], 0..) |s, i| scratch[i] = @field(s, field);
                @field(r, field) = try Stats.measure(scratch[0..self.len], budget);
            }
            return r;
        }
    };
}
test "rolling statistics omit warmup and retain timing correlations" {
    var w = Window(200){};
    var scratch: [200]u64 = undefined;
    try t.expectError(error.NoSamples, w.report(33, &scratch));
    for (0..201) |i| w.push(.{ .frame = if (i == 0) 999 else i, .update = i / 2, .draw = 2, .calls = 4 });
    const r = try w.report(150, &scratch);
    try t.expectEqual(191, r.frame.p95);
    try t.expectEqual(199, r.frame.p99);
    try t.expectEqual(200, r.frame.worst);
    try t.expectEqual(50, r.frame.spikes);
    try t.expectEqual(100, r.update.worst);
    try t.expectApproxEqAbs(2e9 / 399.0, r.frame.low1, 0.001);
}
