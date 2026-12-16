//! Integer travel progress with interpolated positions for presentation.
const std = @import("std");
const Vec3 = @import("geometry.zig").Vec3;
const t = std.testing;

pub const Walker = struct {
    cell: u32,
    target: u32,
    elapsed: u16 = 0,
    duration: u16 = 0,

    pub fn at(cell: u32) Walker {
        return .{ .cell = cell, .target = cell };
    }
    pub fn moving(self: Walker) bool {
        return self.duration != 0;
    }

    /// Start a segment with a host-supplied duration. Check its legality
    /// against the current navigation map before departure.
    pub fn depart(self: *Walker, to: u32, ticks: u16) !void {
        if (self.moving()) return error.AlreadyMoving;
        if (ticks == 0 or to == self.cell) return error.InvalidSegment;
        self.target = to;
        self.duration = ticks;
    }

    /// Returns true precisely once at the end of a segment.
    pub fn advance(self: *Walker) bool {
        if (!self.moving()) return false;
        self.elapsed += 1;
        if (self.elapsed != self.duration) return false;
        self.* = at(self.target);
        return true;
    }

    /// Check a decoded walk before using its cells as indices.
    pub fn valid(self: Walker, width: usize, depth: usize) bool {
        if (width == 0 or depth == 0 or self.cell / width >= depth or self.target / width >= depth) return false;
        if (!self.moving()) return self.cell == self.target and self.elapsed == 0;
        if (self.elapsed >= self.duration or self.cell == self.target) return false;
        const x = self.cell % width;
        const z = self.cell / width;
        const tx = self.target % width;
        const tz = self.target / width;
        return @max(x, tx) - @min(x, tx) <= 1 and @max(z, tz) - @min(z, tz) <= 1;
    }

    /// World-space interpolation from the current tick toward the next.
    /// Feed heightAt the resulting XZ if following uneven terrain.
    pub fn position(self: Walker, width: usize, cell_size: f32, alpha: f32) Vec3 {
        const a = center(self.cell, width, cell_size);
        if (!self.moving()) return a;
        const b = center(self.target, width, cell_size);
        const fraction = (@as(f32, @floatFromInt(self.elapsed)) + std.math.clamp(alpha, 0, 1)) / @as(f32, @floatFromInt(self.duration));
        return a.plus(b.minus(a).scale(fraction));
    }
};

pub fn center(cell: u32, width: usize, cell_size: f32) Vec3 {
    return .{
        .x = (@as(f32, @floatFromInt(cell % width)) + 0.5) * cell_size,
        .y = 0,
        .z = (@as(f32, @floatFromInt(cell / width)) + 0.5) * cell_size,
    };
}

test "segment duration, interpolation, bounds and exact arrival" {
    var walker = Walker.at(0);
    try walker.depart(5, 4);
    try t.expect(walker.valid(4, 2));
    try t.expectError(error.AlreadyMoving, walker.depart(2, 1));
    try t.expect(!walker.advance());
    const mid = walker.position(4, 2, 1);
    try t.expectEqualDeep(Vec3.init(2, 0, 2), mid);
    try t.expect(!walker.advance());
    try t.expect(!walker.advance());
    try t.expect(walker.advance());
    try t.expect(!walker.advance());
    try t.expectEqualDeep(Vec3.init(3, 0, 3), walker.position(4, 2, 0));
    try walker.depart(8, 1);
    try t.expect(!walker.valid(4, 2));
    try t.expect(walker.advance());
    try walker.depart(7, 1);
    try t.expect(!walker.valid(4, 4));
}
