//! Timed passage across sliding gates. Route planning sees a permanent
//! gate edge, while traffic checks its moving leaves at the crossing.
//! Consecutive collinear leaves share one motor and one hold timer.
const std = @import("std");
const Map = @import("network.zig").Map;
const Allocator = std.mem.Allocator;

pub const Timing = struct {
    /// Number of ticks from fully closed to fully open.
    travel: u16,
    /// Travel required before passage is safe.
    clearance: u16,
    /// Ticks of opening or holding after the last call. A short hold
    /// requires repeated calls from approaching traffic.
    hold: u16,

    pub fn valid(self: Timing) bool {
        return self.hold > 0 and self.clearance > 0 and self.clearance <= self.travel;
    }
};

pub const Motor = struct {
    travelled: u16 = 0,
    remaining: u16 = 0,

    pub fn request(self: *Motor, timing: Timing) bool {
        self.remaining = timing.hold;
        return self.clear(timing);
    }

    pub fn clear(self: Motor, timing: Timing) bool {
        return self.travelled >= timing.clearance;
    }

    pub fn fraction(self: Motor, timing: Timing) f32 {
        return @as(f32, @floatFromInt(self.travelled)) / @as(f32, @floatFromInt(timing.travel));
    }

    /// Returns false once this motor is fully closed and idle.
    pub fn tick(self: *Motor, timing: Timing) bool {
        if (self.remaining == 0) {
            self.travelled -|= 1;
        } else {
            self.remaining -= 1;
            if (self.travelled < timing.travel) self.travelled += 1;
        }
        return self.remaining != 0 or self.travelled != 0;
    }
};

/// Grid line and interval in cell units. With vertical=true the line is a
/// constant x, separating columns line-1 and line, and start is the first z.
pub const Run = struct {
    vertical: bool,
    line: u16,
    start: u16,
    count: u16,
    motor: Motor = .{},

    fn limit(self: Run, map: *const Map) usize {
        return if (self.vertical) map.grid.height else map.grid.width;
    }

    fn gateAt(self: Run, map: *const Map, at: usize) bool {
        if (at >= self.limit(map)) return false;
        const width = map.grid.width;
        const b = if (self.vertical) at * width + self.line else self.line * width + at;
        const delta: usize = if (self.vertical) 1 else width;
        return (map.edge(b - delta, b) catch return false) == .gate;
    }

    fn locate(map: *const Map, a: usize, b: usize) Run {
        const width = map.grid.width;
        const to = @max(a, b);
        const vertical = a / width == b / width;
        const x = to % width;
        const z = to / width;
        var run = Run{
            .vertical = vertical,
            .line = @intCast(if (vertical) x else z),
            .start = @intCast(if (vertical) z else x),
            .count = 1,
        };
        var end = run.start + 1;
        while (run.start != 0 and run.gateAt(map, run.start - 1)) run.start -= 1;
        while (run.gateAt(map, end)) end += 1;
        run.count = end - run.start;
        return run;
    }

    fn intact(self: Run, map: *const Map) bool {
        if (self.count == 0 or self.line == 0 or self.line >=
            (if (self.vertical) map.grid.width else map.grid.height)) return false;
        const end = @as(usize, self.start) + self.count;
        if (end > self.limit(map)) return false;
        if (self.start > 0 and self.gateAt(map, self.start - 1)) return false;
        if (self.gateAt(map, end)) return false;
        for (self.start..end) |i| if (!self.gateAt(map, i)) return false;
        return true;
    }

    fn key(self: Run) u64 {
        return (@as(u64, @intFromBool(self.vertical)) << 48) | (@as(u64, self.line) << 32) |
            (@as(u64, self.start) << 16) | self.count;
    }

    /// A body may already have crossed the threshold while its rear is
    /// still between the leaves. All lengths are in cell units.
    pub fn overlaps(self: Run, x: f64, z: f64, half_length: f64, margin: f64) bool {
        const normal = if (self.vertical) x else z;
        const along = if (self.vertical) z else x;
        const start: f64 = @floatFromInt(self.start);
        return @abs(normal - @as(f64, @floatFromInt(self.line))) <= half_length and
            along >= start - margin and along <= start + @as(f64, @floatFromInt(self.count)) + margin;
    }
};

pub const Controller = struct {
    allocator: Allocator,
    timing: Timing,
    active: std.ArrayList(Run) = .empty,
    revision: u64,

    pub fn init(a: Allocator, map: *const Map, timing: Timing) !Controller {
        if (!timing.valid()) return error.InvalidTiming;
        return .{ .allocator = a, .timing = timing, .revision = map.revision };
    }

    pub fn deinit(self: *Controller) void {
        self.active.deinit(self.allocator);
        self.* = undefined;
    }

    /// Preserve ongoing movement across unrelated edits. A split or
    /// joined gate restarts closed to avoid an overlapping set of motors.
    pub fn reconcile(self: *Controller, map: *const Map) void {
        var kept: usize = 0;
        for (self.active.items) |run| {
            if (!run.intact(map)) continue;
            self.active.items[kept] = run;
            kept += 1;
        }
        self.active.items.len = kept;
        self.revision = map.revision;
    }

    fn find(self: *const Controller, run: Run) ?usize {
        for (self.active.items, 0..) |entry, i| if (entry.key() == run.key()) return i;
        return null;
    }

    /// Check edge clearance, requesting timed passage if necessary.
    /// The host still owns permissions and blocked-cell checks.
    pub fn request(self: *Controller, map: *const Map, a: usize, b: usize) !bool {
        if (self.revision != map.revision) self.reconcile(map);
        switch (try map.edge(a, b)) {
            .open => return true,
            .wall => return false,
            .gate => {},
        }
        var run = Run.locate(map, a, b);
        if (self.find(run)) |i| return self.active.items[i].motor.request(self.timing);
        _ = run.motor.request(self.timing);
        try self.active.append(self.allocator, run);
        return false;
    }

    pub fn fraction(self: *const Controller, map: *const Map, a: usize, b: usize) !f32 {
        switch (try map.edge(a, b)) {
            .open => return 1,
            .wall => return 0,
            .gate => {},
        }
        const i = self.find(Run.locate(map, a, b)) orelse return 0;
        return self.active.items[i].motor.fraction(self.timing);
    }

    pub fn holdNear(self: *Controller, x: f64, z: f64, half_length: f64, margin: f64) void {
        for (self.active.items) |*run| {
            if (run.overlaps(x, z, half_length, margin)) _ = run.motor.request(self.timing);
        }
    }

    pub fn tick(self: *Controller, map: *const Map) void {
        if (self.revision != map.revision) self.reconcile(map);
        var kept: usize = 0;
        for (self.active.items) |entry| {
            var run = entry;
            if (!run.motor.tick(self.timing)) continue;
            self.active.items[kept] = run;
            kept += 1;
        }
        self.active.items.len = kept;
    }

    /// Borrow active motors in call order for a checkpoint or visual pass.
    pub fn runs(self: *const Controller) []const Run {
        return self.active.items;
    }

    /// Validate an entire checkpoint before replacing live state.
    pub fn restore(self: *Controller, map: *const Map, entries: []const Run) !void {
        if (entries.len > map.grid.cells.len * 2) return error.InvalidRun;
        var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer seen.deinit(self.allocator);
        for (entries) |run| {
            const m = run.motor;
            if (m.travelled > self.timing.travel or m.remaining > self.timing.hold or
                (m.travelled == 0 and m.remaining == 0) or !run.intact(map)) return error.InvalidRun;
            if (m.remaining != 0 and m.travelled < @min(self.timing.travel, self.timing.hold - m.remaining))
                return error.InvalidRun;
            if ((try seen.getOrPut(self.allocator, run.key())).found_existing) return error.InvalidRun;
        }
        const copy = try self.allocator.dupe(Run, entries);
        self.active.deinit(self.allocator);
        self.active = .fromOwnedSlice(copy);
        self.revision = map.revision;
    }
};

const t = std.testing;
const config = Timing{ .travel = 25, .clearance = 23, .hold = 23 };

test "two leaves share motion, clearance, body hold and close through restore" {
    var map = try Map.init(t.allocator, 5, 3);
    defer map.deinit();
    try map.setEdge(0, 1, .gate);
    try map.setEdge(5, 6, .gate);
    var g = try Controller.init(t.allocator, &map, config);
    defer g.deinit();
    try t.expect(!try g.request(&map, 6, 5));
    for (0..22) |_| g.tick(&map);
    try t.expect(!try g.request(&map, 0, 1));
    try t.expectEqual(1, g.runs().len);
    g.tick(&map);
    try t.expect(try g.request(&map, 1, 0));
    try t.expectEqual(@as(f32, 0.92), try g.fraction(&map, 5, 6));
    for (0..30) |_| {
        g.holdNear(1.8, 2.12, 1, 0.15);
        g.tick(&map);
    }
    try t.expectEqual(1, try g.fraction(&map, 0, 1));
    for (0..25) |_| g.tick(&map);
    var loaded = try Controller.init(t.allocator, &map, config);
    defer loaded.deinit();
    try loaded.restore(&map, g.runs());
    const run = loaded.runs()[0];
    try t.expectError(error.InvalidRun, loaded.restore(&map, &.{ run, run }));
    var impossible = run;
    impossible.motor = .{ .remaining = 1 };
    try t.expectError(error.InvalidRun, loaded.restore(&map, &.{impossible}));
    try t.expectEqualDeep(run, loaded.runs()[0]);
    for (0..25) |_| {
        g.tick(&map);
        loaded.tick(&map);
        try t.expectEqualDeep(g.runs(), loaded.runs());
    }
    try t.expectEqual(0, loaded.runs().len);
}

test "horizontal runs survive unrelated edits, invalidate after joining or splitting" {
    var map = try Map.init(t.allocator, 4, 3);
    defer map.deinit();
    try map.setEdge(3, 7, .gate);
    try map.setEdge(1, 5, .gate);
    var g = try Controller.init(t.allocator, &map, config);
    defer g.deinit();
    _ = try g.request(&map, 3, 7);
    _ = try g.request(&map, 5, 1);
    try map.setEdge(0, 1, .wall);
    g.tick(&map);
    try t.expectEqual(2, g.runs().len);
    try t.expect(!try g.request(&map, 0, 1));
    try t.expect(try g.request(&map, 4, 8));
    const previous = g.runs()[0];
    try map.setEdge(2, 6, .gate);
    try t.expectError(error.InvalidRun, g.restore(&map, &.{previous}));
    g.tick(&map);
    try t.expectEqual(0, g.runs().len);
    _ = try g.request(&map, 2, 6);
    try t.expectEqual(3, g.runs()[0].count);
    try map.setEdge(2, 6, .open);
    g.tick(&map);
    try t.expectEqual(0, g.runs().len);
    try t.expectError(error.InvalidEdge, g.request(&map, 3, 4));
    var bad = previous;
    bad.start = 65535;
    bad.count = 65535;
    try t.expectError(error.InvalidRun, g.restore(&map, &.{bad}));
}
