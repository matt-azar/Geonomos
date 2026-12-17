//! Zoomable north-up minimap. Coordinates are continuous, with the origin
//! at the top left. Rectangles include the lower bound, exclude the upper.
const std = @import("std");
const t = std.testing;
pub const Point = struct { x: f32, y: f32 };
pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    pub fn clip(self: Rect, b: Rect) ?Rect {
        const x = @max(self.x, b.x);
        const y = @max(self.y, b.y);
        const w = @min(self.x + self.w, b.x + b.w) - x;
        const h = @min(self.y + self.h, b.y + b.h) - y;
        if (w <= 0 or h <= 0) return null;
        return .{ .x = x, .y = y, .w = w, .h = h };
    }
};
pub const View = struct {
    screen: Rect,
    width: u16,
    depth: u16,
    scale: f32,
    origin: Point = .{ .x = 0, .y = 0 },

    /// Fit without stretching, centering the shorter dimension.
    pub fn init(bounds: Rect, width: u16, depth: u16) !View {
        if (width == 0 or depth == 0 or !(bounds.w > 0 and bounds.h > 0) or
            !std.math.isFinite(bounds.x + bounds.w) or !std.math.isFinite(bounds.y + bounds.h)) return error.InvalidBounds;
        const scale = @min(bounds.w / f(width), bounds.h / f(depth));
        if (scale < 1e-6 or scale > 1e6) return error.InvalidScale;
        const w = f(width) * scale;
        const h = f(depth) * scale;
        return .{ .screen = .{ .x = bounds.x + (bounds.w - w) / 2, .y = bounds.y + (bounds.h - h) / 2, .w = w, .h = h }, .width = width, .depth = depth, .scale = scale };
    }
    pub fn project(self: View, p: Point) Point {
        return .{ .x = self.screen.x + (p.x - self.origin.x) * self.scale, .y = self.screen.y + (p.y - self.origin.y) * self.scale };
    }
    pub fn unproject(self: View, p: Point) ?Point {
        const r = self.screen;
        if (!(p.x >= r.x and p.y >= r.y and p.x < r.x + r.w and p.y < r.y + r.h)) return null;
        return .{ .x = self.origin.x + (p.x - r.x) / self.scale, .y = self.origin.y + (p.y - r.y) / self.scale };
    }
    pub fn cell(self: View, p: Point) ?usize {
        const w = self.unproject(p) orelse return null;
        return @as(usize, @intFromFloat(@min(w.y, f(self.depth - 1)))) * self.width + @as(usize, @intFromFloat(@min(w.x, f(self.width - 1))));
    }
    pub fn pan(self: *View, dx: f32, dy: f32) void {
        if (!std.math.isFinite(dx) or !std.math.isFinite(dy)) return;
        self.origin.x = std.math.clamp(self.origin.x + dx, 0, @max(0, f(self.width) - self.screen.w / self.scale));
        self.origin.y = std.math.clamp(self.origin.y + dy, 0, @max(0, f(self.depth) - self.screen.h / self.scale));
    }
    /// Absolute zoom from 1x through 32x about a screen-space anchor.
    pub fn zoom(self: *View, factor: f32, anchor: Point) void {
        if (!std.math.isFinite(factor)) return;
        const old = self.unproject(anchor) orelse return;
        self.scale = self.screen.w / f(self.width) * std.math.clamp(factor, 1, 32);
        const after = self.unproject(anchor).?;
        self.pan(old.x - after.x, old.y - after.y);
    }
    pub fn marker(self: View, p: Point, radius: f32) ?Rect {
        const at = self.project(p);
        if (!(radius > 0 and std.math.isFinite(radius) and std.math.isFinite(at.x) and std.math.isFinite(at.y))) return null;
        return self.screen.clip(.{ .x = at.x - radius, .y = at.y - radius, .w = 2 * radius, .h = 2 * radius });
    }
    pub fn tile(self: View, i: usize) ?Rect {
        if (i >= @as(usize, self.width) * self.depth) return null;
        const at = self.project(.{ .x = f(i % self.width), .y = f(i / self.width) });
        return self.screen.clip(.{ .x = at.x, .y = at.y, .w = self.scale, .h = self.scale });
    }
};
fn f(n: anytype) f32 {
    return @floatFromInt(n);
}

/// Accumulate a radial heat kernel, clipped at the grid boundary.
/// A radius of zero adds the whole amount to the origin.
pub fn deposit(grid: []f32, width: u16, index: usize, radius: u8, amount: f32) !void {
    if (width == 0 or grid.len % width != 0 or index >= grid.len or !std.math.isFinite(amount)) return error.InvalidDeposit;
    const cx = index % width;
    const cy = index / width;
    const extent = f(radius) + 1;
    for (cy -| radius..@min(grid.len / width, cy +| radius +| 1)) |y| for (cx -| radius..@min(width, cx + radius + 1)) |x| {
        const dx = f(x) - f(cx);
        const dy = f(y) - f(cy);
        const strength = @max(0, 1 - @sqrt(dx * dx + dy * dy) / extent);
        grid[y * width + x] += strength * amount;
    };
}
test "letterbox, zoom anchor, bounds and marker clipping" {
    var v = try View.init(.{ .x = 0, .y = 0, .w = 200, .h = 200 }, 10, 5);
    try t.expect(v.cell(.{ .x = 0, .y = 49 }) == null);
    const anchor = Point{ .x = 80, .y = 90 };
    v.zoom(2, anchor);
    try t.expectEqual(24, v.cell(anchor).?);
    const marker = v.marker(.{ .x = 2, .y = 1 }, 8).?;
    try t.expectEqual(8, marker.w);
    try t.expectEqual(8, marker.h);
    try t.expect(v.tile(0) == null);
    v.pan(999, 999);
    try t.expectEqual(49, v.cell(.{ .x = 199, .y = 149 }).?);
}
test "heat at left edge cannot wrap around to right" {
    var grid: [12]f32 = @splat(0);
    try deposit(&grid, 4, 4, 1, 2);
    try t.expectEqual(2, grid[4]);
    try t.expectEqual(1, grid[5]);
    try t.expectEqual(0, grid[3]);
}
