//! Objective evaluation over integer metrics chosen by the host. A scenario
//! owns its rules and can be included directly in a snapshot.
const std = @import("std");
pub const Status = enum(u8) { ready, running, won, lost };
pub const Rule = struct {
    metric: u16,
    test_value: enum(u8) { at_least, at_most, equal },
    threshold: i64,
    pub fn met(self: Rule, value: i64) bool {
        return switch (self.test_value) {
            .at_least => value >= self.threshold,
            .at_most => value <= self.threshold,
            .equal => value == self.threshold,
        };
    }
};
pub const Result = struct { status: Status, tick: u64, failure: ?u16 = null };
pub fn Challenge(comptime metrics: u16, comptime goals: u16, comptime hazards: u16) type {
    if (metrics == 0 or goals == 0) @compileError("provide metrics and a goal");
    return struct {
        const Self = @This();
        conditions: [goals]Rule,
        failures: [hazards]Rule,
        deadline: ?u64 = null,
        last: Result = .{ .status = .ready, .tick = 0 },
        pub fn validate(self: *const Self) !void {
            for (self.conditions) |rule| if (rule.metric >= metrics) return error.UnknownMetric;
            for (self.failures) |rule| if (rule.metric >= metrics) return error.UnknownMetric;
            const state = self.last;
            if (state.failure) |i| {
                if (i >= hazards or state.status != .lost) return error.InvalidOutcome;
            }
            if (state.status == .ready and state.tick != 0) return error.InvalidOutcome;
            if (state.status == .lost and state.failure == null and (self.deadline == null or state.tick < self.deadline.?)) return error.InvalidOutcome;
            if (self.deadline) |end| {
                if ((state.status == .running and state.tick >= end) or (state.status == .won and state.tick > end)) return error.InvalidOutcome;
            }
        }

        /// Call at each simulation boundary. A failure beats success on a
        /// tie. All goals must hold together by the inclusive deadline.
        /// Only the first transition to a terminal state produces a result.
        pub fn observe(self: *Self, tick: u64, values: [metrics]i64) !?Result {
            try self.validate();
            if (tick < self.last.tick) return error.InvalidTick;
            if (self.last.status == .won or self.last.status == .lost) return null;
            self.last = .{ .status = .running, .tick = tick };
            for (self.failures, 0..) |rule, i| {
                if (rule.met(values[rule.metric])) {
                    self.last.status = .lost;
                    self.last.failure = @intCast(i);
                    return self.last;
                }
            }
            const limit = self.deadline orelse std.math.maxInt(u64);
            var complete = tick <= limit;
            for (self.conditions) |rule| complete = complete and rule.met(values[rule.metric]);
            if (complete) self.last.status = .won else if (tick >= limit) self.last.status = .lost else return null;
            return self.last;
        }
    };
}
test "failure precedence, inclusive deadline and one-shot completion" {
    const t = std.testing;
    const spec = Challenge(2, 1, 1){ .conditions = .{.{ .metric = 0, .test_value = .at_least, .threshold = 50 }}, .failures = .{.{ .metric = 1, .test_value = .at_most, .threshold = -1 }}, .deadline = 8 };
    var s = spec;
    try t.expect((try s.observe(3, .{ 10, 2 })) == null);
    try t.expectError(error.InvalidTick, s.observe(2, .{ 1, 0 }));
    var late = s;
    var poor = s;
    try t.expectEqual(Status.won, (try s.observe(8, .{ 50, 0 })).?.status);
    try t.expect((try s.observe(9, .{ 60, -1 })) == null);
    try t.expectEqual(Status.lost, (try late.observe(9, .{ 60, 0 })).?.status);
    try t.expectEqual(0, (try poor.observe(8, .{ 50, -1 })).?.failure.?);
    poor.last.failure = 1;
    try t.expectError(error.InvalidOutcome, poor.validate());
}
