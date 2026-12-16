//! Derived data. Each destination has one shared flow field. Construct at a
//! stable address because the fields borrow the map.
const std = @import("std");
const geo = @import("geonomos");
const land = @import("land.zig");

pub const Paths = struct {
    map: geo.route.Map,
    home: geo.flow.Field,
    towers: [land.max_towers]u32 = undefined,
    fields: [land.max_towers]geo.flow.Field,
    len: usize = 0,

    pub fn create(a: std.mem.Allocator) !*Paths {
        const p = try a.create(Paths);
        errdefer a.destroy(p);
        p.* = .{
            .map = try .init(a, land.width, land.depth),
            .home = .{ .allocator = a },
            .fields = @splat(.{ .allocator = a }),
        };
        return p;
    }
    pub fn destroy(self: *Paths) void {
        const a = self.home.allocator;
        for (&self.fields) |*f| f.deinit();
        self.home.deinit();
        self.map.deinit();
        a.destroy(self);
    }

    pub fn destination(self: *const Paths, goal: u32) ?*const geo.flow.Field {
        if (goal == land.lodge) return &self.home;
        for (self.towers[0..self.len], 0..) |i, j| if (i == goal) return &self.fields[j];
        return null;
    }

    pub fn rebuild(self: *Paths, s: *const land.State) !void {
        if (s.tiles[land.lodge] != .lodge) return error.Entrance;
        var weights: [land.count]u16 = undefined;
        self.len = 0;
        for (s.tiles, 0..) |tile, index| {
            const i: u32 = @intCast(index);
            weights[i] = @intFromBool(tile.walkable());
            if (tile != .grass and s.wet(i) != (tile == .bridge)) return error.Flooded;
            switch (tile) {
                .lodge => if (i != land.lodge) return error.Entrance,
                .bridge => {
                    if (i % land.width == 0 or i % land.width == land.width - 1 or
                        !s.tiles[i - 1].walkable() or !s.tiles[i + 1].walkable()) return error.BrokenBridge;
                },
                .lookout => {
                    if (self.len == self.towers.len) return error.TowerLimit;
                    self.towers[self.len] = i;
                    self.len += 1;
                },
                else => {},
            }
        }
        if (self.len == 0) return error.LastTower;
        try self.map.setWeights(&weights);
        try self.home.rebuild(&self.map, &.{land.lodge}, .{});
        for (self.towers[0..self.len], 0..) |i, j| {
            if (try self.home.step(i) == null) return error.NeedsTrail;
            try self.fields[j].rebuild(&self.map, &.{i}, .{});
        }
    }

    pub fn check(self: *const Paths, s: *const land.State, walker: geo.motion.Walker) !void {
        const a = walker.cell;
        const b = walker.target;
        if (try self.home.step(a) == null or try self.home.step(b) == null) return error.InUse;
        if (a % land.width != b % land.width and a / land.width != b / land.width) {
            const left = a / land.width * land.width + b % land.width;
            const right = b / land.width * land.width + a % land.width;
            if (!s.tiles[left].walkable() or !s.tiles[right].walkable()) return error.InUse;
        }
    }
};
