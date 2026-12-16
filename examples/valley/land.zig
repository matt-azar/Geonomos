//! Compact scenario data shared by the headless simulation and 3D client.
const std = @import("std");
const geo = @import("geonomos");

pub const width = 40;
pub const depth = 32;
pub const count = width * depth;
pub const lodge = cell(10, 19);
pub const max_towers = 8;
pub const seed = 3027;
pub const water_level = 0;
pub const deck_height = 0.49;
pub const Tile = enum(u8) {
    grass,
    tree,
    trail,
    bridge,
    lookout,
    lodge,

    pub fn walkable(self: Tile) bool {
        return switch (self) {
            .grass, .tree => false,
            else => true,
        };
    }
};

pub fn cell(x: u32, z: u32) u32 {
    return z * width + x;
}
pub fn point(i: u32) geo.layout.Point {
    return .{ .x = @intCast(i % width), .z = @intCast(i / width) };
}
pub fn center(i: u32) geo.geometry.Vec3 {
    return geo.motion.center(i, width, 1);
}

pub fn neighbor(i: u32, dir: u32) ?u32 {
    return switch (dir % 4) {
        0 => if (i % width + 1 < width) i + 1 else null,
        1 => if (i >= width) i - width else null,
        2 => if (i % width != 0) i - 1 else null,
        3 => if (i + width < count) i + width else null,
        else => unreachable,
    };
}

// Eighths of a cell. Integer terrain generation keeps the initial save
// identical across targets without relying on a platform's math library.
const bends = [_]i32{
    126, 129, 134, 141, 149, 157, 163, 166, 166, 164, 160,
    154, 147, 141, 136, 133, 132, 133, 135, 139, 145, 151,
    156, 159, 161, 161, 160, 157, 151, 144, 136, 130, 126,
};

fn hill(x: i32, z: i32, cx: i32, cz: i32, radius: i32, height: i32) i32 {
    const dx = x - cx;
    const dz = z - cz;
    const r2 = radius * radius;
    const d = @max(0, r2 - dx * dx - dz * dz);
    return @divTrunc(height * d * d, r2 * r2);
}

pub fn elevation(x: i32, z: i32) f32 {
    const row: usize = @intCast(std.math.clamp(z, 0, depth));
    const id = (@as(u64, @as(u32, @bitCast(z))) << 32) | @as(u32, @bitCast(x));
    var r = geo.rng.at(seed, id, 0, 0);
    const noise = @as(i32, @intCast(r.below(11))) - 5;
    const channel: i32 = @intCast(@abs(x * 8 - bends[row]));
    const bank = channel - 14 - hill(0, z, 0, 24, 6, 8) - hill(0, z, 0, 6, 5, 5);
    const slope = 46 + hill(x, z, 8, 4, 11, 227) + hill(x, z, 29, 5, 12, 295) +
        hill(x, z, 39, 14, 10, 258) + hill(x, z, 1, 21, 10, 197) +
        hill(x, z, 29, 26, 10, 135) + hill(x, z, 11, 31, 10, 89);
    const shore = std.math.clamp(bank * 5 + @divTrunc(noise, 2), -58, 42);
    const cm = shore + @divTrunc(@min(@max(bank - 3, 0), 22) * (slope - 42 + noise), 22);
    return @as(f32, @floatFromInt(cm)) / 100;
}

pub const State = struct {
    corners: [(width + 1) * (depth + 1)]f32,
    tiles: [count]Tile,
    funds: u32 = 480,
    visits: u32 = 0,
    sightings: u32 = 0,

    pub fn field(self: *const State) geo.terrain.HeightField {
        return geo.terrain.HeightField.init(&self.corners, width, depth, 1) catch unreachable;
    }

    pub fn sample(self: *const State, i: u32) geo.terrain.Cell {
        return self.field().sampleCell(i % width, i / width);
    }

    pub fn wet(self: *const State, i: u32) bool {
        return self.sample(i).center < 0.08;
    }

    pub fn floor(self: *const State, i: u32) f32 {
        return if (self.tiles[i] == .bridge) deck_height else self.sample(i).center;
    }

    fn link(self: *State, from: u32, to: u32) void {
        var line = geo.layout.Stroke.init(point(from), point(to));
        while (line.next()) |p| {
            const i: u32 = @intCast(p.index(width));
            self.tiles[i] = if (self.wet(i)) .bridge else .trail;
        }
    }

    pub fn initial() State {
        var s = State{ .corners = undefined, .tiles = @splat(.grass) };
        for (&s.corners, 0..) |*corner, i| {
            corner.* = elevation(@intCast(i % (width + 1)), @intCast(i / (width + 1)));
        }
        for (&s.tiles, 0..) |*tile, index| {
            const i: u32 = @intCast(index);
            if (s.wet(i)) continue;
            const x: i32 = @intCast(i % width);
            const z: i32 = @intCast(i / width);
            var r = geo.rng.at(seed, i, 0, 1);
            const canopy = 7 + hill(x, z, 5, 9, 9, 72) + hill(x, z, 27, 4, 10, 82) +
                hill(x, z, 32, 19, 9, 71) + hill(x, z, 6, 25, 8, 78) +
                hill(x, z, 24, 26, 7, 55) + hill(x, z, 13, 11, 4, 37) +
                hill(x, z, 9, 1, 6, 45) + hill(x, z, 38, 7, 7, 80);
            if (r.below(100) < canopy) tile.* = .tree;
        }
        const route = [_]u32{
            lodge,        cell(10, 17), cell(12, 17), cell(12, 15),
            cell(11, 15), cell(11, 11), cell(13, 11), cell(13, 9),
        };
        const east = [_]u32{
            cell(12, 17), cell(22, 17), cell(22, 16), cell(24, 16), cell(24, 12), cell(25, 12),
        };
        for (route[1..], 0..) |i, j| s.link(route[j], i);
        for (east[1..], 0..) |i, j| s.link(east[j], i);
        s.tiles[lodge] = .lodge;
        s.tiles[route[route.len - 1]] = .lookout;
        s.tiles[east[east.len - 1]] = .lookout;
        // Clear a small yard around the entrance and the first expansion.
        for (18..22) |z| for (8..13) |x| {
            const i = z * width + x;
            if (s.tiles[i] == .tree) s.tiles[i] = .grass;
        };
        for (18..22) |z| for (21..26) |x| {
            const i = z * width + x;
            if (s.tiles[i] == .tree) s.tiles[i] = .grass;
        };
        return s;
    }
};
