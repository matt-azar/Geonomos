//! Borrowed corner heights, independent of mesh generation and rendering.
const std = @import("std");
pub const HeightField = struct {
    heights: []const f32,
    width: usize,
    depth: usize,
    cell: f64,

    /// Width and depth count cells. Heights contain one extra column and row.
    pub fn init(heights: []const f32, width: usize, depth: usize, cell: f64) !HeightField {
        if (width == 0 or depth == 0 or !std.math.isFinite(cell) or cell <= 0) return error.InvalidSize;
        const corners = try std.math.mul(usize, try std.math.add(usize, width, 1), try std.math.add(usize, depth, 1));
        if (corners != heights.len) return error.InvalidCornerCount;
        return .{ .heights = heights, .width = width, .depth = depth, .cell = cell };
    }

    // Match the original 0.001-cell inset at the far edges.
    fn coord(value: f64, size: usize) f64 {
        return @max(0.0, @min(@as(f64, @floatFromInt(size)) - 0.001, value));
    }

    /// Sample the triangle on either side of the NW-SE diagonal.
    pub fn heightAt(self: *const HeightField, wx: f64, wz: f64) f64 {
        const x = coord(wx / self.cell, self.width);
        const z = coord(wz / self.cell, self.depth);
        const col: usize = @intFromFloat(x);
        const row: usize = @intFromFloat(z);
        const dx = x - @as(f64, @floatFromInt(col));
        const dz = z - @as(f64, @floatFromInt(row));
        const stride = self.width + 1;
        const i = row * stride + col;
        const nw: f64 = self.heights[i];
        const se: f64 = self.heights[i + stride + 1];
        if (dx >= dz) {
            const ne: f64 = self.heights[i + 1];
            return nw + (ne - nw) * dx + (se - ne) * dz;
        }
        const sw: f64 = self.heights[i + stride];
        return nw + (se - sw) * dx + (sw - nw) * dz;
    }
};

test "two triangles, edited corners, and clamped boundaries" {
    var corners = [_]f32{ 0, 4, 0, 8, 2, 0 };
    const field = try HeightField.init(&corners, 2, 1, 2);
    try std.testing.expectEqual(2.5, field.heightAt(1.5, 0.5));
    try std.testing.expectEqual(4.5, field.heightAt(0.5, 1.5));
    try std.testing.expectEqual(1, field.heightAt(1, 1));
    corners[1] = 8;
    try std.testing.expectEqual(8, field.heightAt(2, -1));
    try std.testing.expectApproxEqAbs(0.008, field.heightAt(5, 0), 1e-12);
    try std.testing.expectError(error.InvalidCornerCount, HeightField.init(&corners, 1, 1, 1));
    try std.testing.expectError(error.InvalidSize, HeightField.init(&corners, 2, 1, 0));
}
