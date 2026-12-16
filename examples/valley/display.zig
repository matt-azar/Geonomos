//! Presentation reads a completed simulation tick. This file works on any
//! target. Native and browser renderers consume the same batches.
const std = @import("std");
const geo = @import("geonomos");
const land = @import("land.zig");
const reserve = @import("reserve.zig");
const models = @import("models.zig");
const editor = @import("editor.zig");
const Game = reserve.Game;
const Kind = models.Kind;
const Batch = geo.scene.Batch;
const Mesh = geo.scene.Mesh;
const Color = geo.scene.Color;
const rgb = Color.rgb;
const Frame = geo.geometry.Transform;
const Vec3 = geo.geometry.Vec3;
const v = Vec3.init;
const Rng = geo.rng.Rng;
const pi = std.math.pi;

fn f(i: anytype) f32 {
    return @floatFromInt(i);
}
fn random(r: *Rng, lo: f32, hi: f32) f32 {
    return @floatCast(r.range(lo, hi));
}

fn surface(field: geo.terrain.HeightField, x: f32, z: f32) f32 {
    return @floatCast(field.heightAt(x, z));
}

pub const Display = struct {
    batches: [Kind.count]Batch,
    version: ?u64 = null,

    pub fn init(a: std.mem.Allocator) !Display {
        var d = Display{ .batches = @splat(.init(a)) };
        errdefer d.deinit();
        for (&d.batches, 0..) |*b, i| try models.make(std.enums.fromInt(Kind, @as(u32, @intCast(i))).?, &b.mesh);
        return d;
    }

    pub fn deinit(self: *Display) void {
        for (&self.batches) |*b| b.deinit();
        self.* = undefined;
    }
    pub fn get(self: *Display, kind: Kind) *Batch {
        return &self.batches[@backingInt(kind)];
    }

    pub fn draws(self: *const Display, out: *[Kind.count]geo.scene.Draw) void {
        for (&self.batches, out, 0..) |*batch, *dest, i| {
            const kind = std.enums.fromInt(Kind, @as(u32, @intCast(i))).?;
            dest.* = .fromBatch(batch, switch (kind) {
                .marker => .{ .moving = true, .changing_mesh = true, .blend = true, .no_shadow = true },
                .shadow => .{ .moving = true, .blend = true, .no_shadow = true },
                .water => .{ .no_shadow = true, .animated = true },
                .grass, .flowers, .rushes => .{ .no_shadow = true, .two_sided = true, .detail = true },
                .trail => .{ .no_shadow = true },
                .tower, .cabin, .sign => .{ .two_sided = true, .cutaway = true },
                .fir, .alder, .rock => .{ .cutaway = true },
                else => .{ .moving = i >= Kind.dynamic },
            });
        }
    }

    fn place(self: *Display, kind: Kind, frame: Frame, tint: Color) !void {
        try self.get(kind).place(frame, tint);
    }

    /// Generate a band of uneditable terrain beyond the park boundary.
    /// Shared corners always come from the live landscape, including edits.
    fn corner(s: *const land.State, x: i32, z: i32) Vec3 {
        if (x >= 0 and z >= 0 and x <= land.width and z <= land.depth)
            return s.field().corner(@intCast(x), @intCast(z));
        return v(f(x), land.elevation(x, z), f(z));
    }

    fn outside(self: *Display, s: *const land.State) !void {
        const margin = 17;
        for (0..land.depth + margin * 2) |row| for (0..land.width + margin * 2) |col| {
            const x = @as(i32, @intCast(col)) - margin;
            const z = @as(i32, @intCast(row)) - margin;
            if (x >= 0 and z >= 0 and x < land.width and z < land.depth) continue;
            const a = corner(s, x, z);
            const b = corner(s, x, z + 1);
            const c = corner(s, x + 1, z + 1);
            const d = corner(s, x + 1, z);
            var r = geo.rng.at(land.seed, col, row, 8);
            const shade = rgb(0x89b16a).scaled(random(&r, 0.88, 1.06));
            try self.get(.land).mesh.quad(a, b, c, d, shade.tagged(@backingInt(models.Material.ground)));
            if (@min(a.y, b.y, c.y, d.y) < 0) {
                try self.get(.water).mesh.quad(a, b, c, d, rgb(0x39b5ba).tagged(@backingInt(models.Material.river)));
            }
            if (a.y + c.y < 0.35 or r.below(100) >= 19) continue;
            const frame = Frame.at(a.plus(c).scale(0.5)).yaw(random(&r, 0, 6)).uniform(random(&r, 0.7, 1.55));
            try self.place(.fir, frame, .rgb(0xb9d5cf));
        };
    }

    pub fn landscape(self: *Display, s: *const land.State, version: u64) !void {
        if (self.version == version) return;
        self.version = null;
        for (self.batches[0..Kind.dynamic]) |*group| group.reset();
        for ([_]Kind{ .land, .water, .trail }) |kind| {
            self.get(kind).mesh.clear();
            try self.place(kind, .identity, .white);
        }
        try self.outside(s);
        const field = s.field();
        for (s.tiles, 0..) |tile, index| {
            const i: u32 = @intCast(index);
            const x = i % land.width;
            const z = i / land.width;
            const sample = s.sample(i);
            const ground = v(f(x) + 0.5, sample.center, f(z) + 0.5);
            var r = geo.rng.at(land.seed, i, 0, 18);
            const shade = random(&r, 0.955, 1.041);
            const green = if (tile == .tree) rgb(0x83ad52) else if (sample.center > 1.6) rgb(0x9dbd65) else rgb(0xa4ca67);
            try self.get(.land).mesh.terrainCell(field, x, z, green.scaled(shade).tagged(@backingInt(models.Material.ground)));
            if (sample.low < 0) {
                try self.get(.water).mesh.terrainCell(field, x, z, rgb(0x3ab9bd).tagged(@backingInt(models.Material.river)));
            }
            if (tile.walkable() and tile != .bridge) try self.trail(s, i, &r);
            switch (tile) {
                .tree => {
                    const p = jitter(field, ground, &r, 0.21);
                    const alder = r.below(100) < 27;
                    var size = random(&r, 0.67, 1.28);
                    // Present a sapling next to a structure so that its
                    // silhouette and entrance stay visible from above.
                    for (0..4) |dir| {
                        const j = land.neighbor(i, @intCast(dir)) orelse continue;
                        if (s.tiles[j] == .lookout) size = @min(size, 0.34);
                        if (s.tiles[j] == .trail) size = @min(size, 0.69);
                    }
                    const frame = Frame.at(p).yaw(random(&r, 0, 6.28)).uniform(size);
                    const tint = if (!alder) switch (r.below(3)) {
                        0 => rgb(0xbee4ed),
                        1 => rgb(0xe8fcce),
                        else => rgb(0xbbe4c7),
                    } else switch (r.below(4)) {
                        0 => rgb(0xff9131),
                        1 => rgb(0xffbb3d),
                        else => rgb(0xb4e9aa),
                    };
                    try self.place(if (alder) .alder else .fir, frame, tint);
                    if (r.below(100) < 30 and size > 0.69) {
                        const small = jitter(field, ground, &r, 0.39);
                        try self.place(.fir, Frame.at(small).uniform(random(&r, 0.3, 0.57)), .rgb(0xdaf4c8));
                    }
                },
                .bridge => try self.place(.bridge, .at(v(ground.x, land.deck_height, ground.z)), .white),
                .lodge => {
                    try self.place(.cabin, .at(ground), .white);
                    try self.place(.sign, .at(ground.plus(v(1.13, 0, 1.12))), .white);
                },
                .lookout => try self.place(.tower, .at(ground), .white),
                .trail => {
                    var exits: usize = 0;
                    for (0..4) |direction| {
                        const j = land.neighbor(i, @intCast(direction)) orelse continue;
                        if (s.tiles[j].walkable()) exits += 1;
                    }
                    if (exits >= 3) try self.place(.sign, Frame.at(ground.plus(v(0.41, 0.03, 0.41))).yaw(0.4), .white);
                },
                .grass => {},
            }
            if (tile == .grass or tile == .tree) try self.undergrowth(field, ground, &r);
        }
        self.version = version;
    }

    fn jitter(field: geo.terrain.HeightField, ground: Vec3, r: *Rng, spread: f32) Vec3 {
        const x = ground.x + random(r, -spread, spread);
        const z = ground.z + random(r, -spread, spread);
        return v(x, surface(field, x, z), z);
    }

    fn undergrowth(self: *Display, field: geo.terrain.HeightField, ground: Vec3, r: *Rng) !void {
        const shore = ground.y < 0.29 and ground.y > -0.22;
        if (r.below(100) < (if (shore) @as(u64, 58) else 6)) {
            const n = r.below(4) + 1;
            for (0..@as(usize, @intCast(n))) |_| {
                const p = jitter(field, ground, r, 0.42);
                const scale = random(r, 0.17, 0.64);
                const frame = Frame.at(p).yaw(random(r, 0, 6)).scaled(v(scale * 1.1, scale * 0.72, scale));
                try self.place(.rock, frame, Color.white.scaled(random(r, 0.66, 1)));
            }
        }
        if (ground.y < -0.12) return;
        const flower = r.below(100) < 17;
        const clusters = 2 + r.below(if (flower) 7 else 4);
        for (0..@as(usize, @intCast(clusters))) |_| {
            const p = jitter(field, ground, r, 0.49);
            if (p.y < -0.13) continue;
            const frame = Frame.at(p).yaw(random(r, 0, 6)).uniform(random(r, 0.57, 1.18));
            const kind: Kind = if (p.y < 0.11) .rushes else if (flower and r.below(3) == 0) .flowers else .grass;
            try self.place(kind, frame, .white);
        }
    }

    fn trail(self: *Display, s: *const land.State, i: u32, r: *Rng) !void {
        const center = land.center(i);
        // A fan with full-width arms at shared edges and rounded caps on
        // open sides. Adjacent trail cells agree exactly at the seam.
        const color = rgb(0xe7bf79).scaled(random(r, 0.955, 1.045));
        const m = &self.get(.trail).mesh;
        const pivot = pathPoint(s, i, center, 0, 0);
        var ring: [12]Vec3 = undefined;
        var n: usize = 0;
        const axes = [_][2]f32{ .{ 1, 0 }, .{ 0, -1 }, .{ -1, 0 }, .{ 0, 1 } };
        for (axes, 0..) |axis, dir| {
            const neighbor = land.neighbor(i, @intCast(dir));
            const connected = if (neighbor) |j| s.tiles[j].walkable() else false;
            const dist: f32 = if (connected) 0.5 else 0.32;
            const span: f32 = if (connected) 0.335 else 0.185;
            for ([_]f32{ -span, 0, span }) |across| {
                const reach = if (!connected and across == 0) dist + 0.041 else dist;
                ring[n] = pathPoint(s, i, center, axis[0] * reach + axis[1] * across, axis[1] * reach - axis[0] * across);
                n += 1;
            }
        }
        for (ring, 0..) |p, j| try m.triangle(pivot, p, ring[(j + 1) % ring.len], color);
        for (0..4) |_| {
            const p = pathPoint(s, i, center, random(r, -0.3, 0.3), random(r, -0.3, 0.3));
            try self.place(.rock, Frame.at(p).yaw(random(r, 0, 6)).scaled(v(0.077, 0.02, 0.055)), rgb(0xffd499));
        }
    }

    fn pathPoint(s: *const land.State, i: u32, center: Vec3, dx: f32, dz: f32) Vec3 {
        const x = center.x + dx;
        const z = center.z + dz;
        const h = @max(0.01, surface(s.field(), x, z));
        if (@abs(dx) == 0.5) {
            const j = land.neighbor(i, if (dx > 0) 0 else 2) orelse return v(x, h + 0.038, z);
            if (s.tiles[j] == .bridge) return v(x, land.deck_height + 0.01, z);
        }
        return v(x, h + 0.038, z);
    }

    /// Picking, the camera target and the model share this interpolated
    /// frame, including the offset when guests pass each other on a path.
    pub fn pose(g: *const Game, a: reserve.Agent, id: u32) Frame {
        const alpha: f32 = @floatCast(g.world.clock.alpha());
        const angle = std.math.atan2(f(a.dx), f(a.dz));
        const base = Frame.at(a.position(&g.world.state, alpha)).yaw(angle);
        if (a.deer) return base;
        return base.translated(v(if (id % 2 == 0) 0.102 else -0.102, 0.044, 0)).uniform(0.88 + f(id % 5) * 0.05);
    }

    pub fn animate(self: *Display, g: *const Game) !void {
        for (self.batches[Kind.dynamic..@backingInt(Kind.marker)]) |*group| group.reset();
        const clock = g.world.clock;
        const alpha: f32 = @floatCast(clock.alpha());
        const seconds = (f(clock.tick % (3600 * reserve.hz)) + alpha) / reserve.hz;
        for (g.world.entities.rows()) |row| {
            const agent = row.value;
            const id = row.id.slot;
            const w = agent.walk;
            const progress = if (w.moving()) (f(w.elapsed) + alpha) / f(w.duration) else 0;
            const moving = @min(1.0, @min(progress, 1 - progress) * 12);
            const base = pose(g, agent, id);
            if (agent.deer) {
                try self.deer(base, g.world.state.field(), id, seconds, progress, moving);
            } else {
                try self.guest(base, id, seconds, progress, moving);
            }
        }
    }

    fn guest(self: *Display, base: Frame, id: u32, time: f32, progress: f32, moving: f32) !void {
        const palette = [_]u24{ 0xff6831, 0xfab435, 0x4ebace, 0x486bbb, 0xeb4867, 0xf8efca, 0x8965be };
        const tint = rgb(palette[id % palette.len]);
        const cycle = @sin(progress * 4 * pi);
        const stride = cycle * 0.55 * moving;
        try self.place(.shadow, base.scaled(v(0.45, 1, 0.34)), .white);
        const hip = base.translated(v(0, 0.244 - 0.016 * cycle * cycle * moving, 0));
        try self.place(.jacket, hip, tint);
        const neck = hip.translated(v(0, 0.251, 0)).yaw(0.21 * @sin(time * 2 + f(id)));
        try self.place(.head, neck, .white);
        for ([_]f32{ -1, 1 }) |side| {
            try self.place(.sleeve, hip.translated(v(side * 0.124, 0.219, 0)).pitch(-side * stride * 0.81), tint);
            try self.place(.boot, hip.translated(v(side * 0.05, 0, 0)).pitch(side * stride), .white);
        }
    }

    fn leg(start: Vec3, end: Vec3, side: Vec3, size: f32, length: f32) Frame {
        const y = start.minus(end).unit();
        const z = side.cross(y).unit();
        return .{ .pos = start, .x = y.cross(z).scale(size), .y = start.minus(end).scale(1 / length), .z = z.scale(size) };
    }

    fn deer(self: *Display, basis: Frame, field: geo.terrain.HeightField, id: u32, time: f32, progress: f32, moving: f32) !void {
        const size = 0.89 + f(id % 4) * 0.077;
        const base = basis.uniform(size);
        const fore = base.point(v(0, 0, 0.23));
        const hind = base.point(v(0, 0, -0.23));
        const slope = surface(field, hind.x, hind.z) - surface(field, fore.x, fore.z);
        const body = base.translated(v(0, 0.38 + 0.014 * moving * @sin(progress * 8 * pi), 0)).pitch(std.math.atan2(slope, 0.46 * size));
        const tint = if (id % 5 == 0) rgb(0xdfcdba) else Color.white;
        try self.place(.shadow, base.translated(v(0, 0.018, 0)).scaled(v(0.54, 1, 0.88)), .white);
        try self.place(.stag, body, tint);
        const grazing = @max(0, @sin(1.48 * time + f(id *% 27))) * (1 - moving);
        const neck = body.translated(v(0, 0.146, 0.208)).pitch(grazing * 1.54 - 0.06).yaw(0.25 * @sin(2.1 * time + f(id)));
        try self.place(.muzzle, neck, tint);
        if (id % 3 == 0) try self.place(.antlers, neck, .white);
        for ([_]f32{ -1, 1 }) |side| for ([_]f32{ -1, 1 }) |pair| {
            const x = side * 0.088;
            const z = pair * 0.19;
            const start = body.point(v(x, 0, z));
            const phase = progress * 2 + (if (side > 0) @as(f32, 0.5) else 0) + (if (pair > 0) @as(f32, 0.32) else 0);
            const foot = try geo.animation.gait(phase, 0.5, 0.108, 0.59);
            var goal = base.point(v(x, 0, z + foot.forward * moving));
            goal.y = surface(field, goal.x, goal.z) + foot.height * moving * size;
            const leg_pose = try geo.animation.twoBone(start, goal, basis.z.scale(pair), 0.194 * size, 0.224 * size);
            try self.place(.thigh, leg(start, leg_pose.joint, basis.x, size, 0.19), tint);
            try self.place(.shin, leg(leg_pose.joint, leg_pose.end, basis.x, size, 0.224), tint);
        };
    }

    fn ink(color: u24) Color {
        return rgb(color).tagged(@backingInt(models.Material.route));
    }

    /// A contrasting edge keeps the dots visible over light trails, grass
    /// and timber. Both rings use the same winding, viewed from above.
    fn halo(m: *Mesh, field: geo.terrain.HeightField, p: Vec3, inner: f32, outer: f32, color: Color, sides: usize) !void {
        var prev = v(1, 0, 0);
        for (1..sides + 1) |i| {
            const theta = 2 * pi * f(i) / f(sides);
            const next = v(@cos(theta), 0, -@sin(theta));
            const a = raised(field, p.plus(prev.scale(outer)));
            const b = raised(field, p.plus(next.scale(outer)));
            if (inner == 0) {
                try m.triangle(p, a, b, color);
            } else try m.quad(a, b, raised(field, p.plus(next.scale(inner))), raised(field, p.plus(prev.scale(inner))), color);
            prev = next;
        }
    }

    fn raised(field: geo.terrain.HeightField, p: Vec3) Vec3 {
        return v(p.x, @max(p.y, surface(field, p.x, p.z) + 0.09), p.z);
    }

    pub fn follow(self: *Display, g: *const Game, id: geo.entity.Id) !void {
        const b = self.get(.marker);
        const m = &b.mesh;
        m.clear();
        b.reset();
        const agent = g.world.entities.get(id) orelse return;
        try b.place(.identity, .white);
        const s = &g.world.state;
        const p = pose(g, agent.*, id.slot).pos.plus(v(0, 0.096, 0));
        const field = s.field();
        const radius: f32 = if (agent.deer) 0.55 else 0.39;
        const cream = ink(0xfff6d7);
        const green = ink(0x005e54);
        try halo(m, field, p, radius - 0.12, radius - 0.08, cream, 32);
        try halo(m, field, p, radius - 0.08, radius, green, 32);
        try halo(m, field, p, radius, radius + 0.035, cream, 32);

        var buffer: [land.count]u32 = undefined;
        const trip = try g.journey(id, &buffer) orelse return;
        for (trip.cells, 0..) |cell, i| {
            const at = land.center(cell).plus(v(0, s.floor(cell) + 0.115, 0));
            if (at.minus(p).length() > radius + 0.14) {
                try halo(m, field, at, 0, 0.082, green, 12);
                try halo(m, field, at, 0.082, 0.119, cream, 12);
            }
            if (i == 0) continue;
            const from = trip.cells[i - 1];
            var mid = land.center(cell).plus(land.center(from)).scale(0.5);
            mid.y = 0.115 + if (s.tiles[from] == .bridge or s.tiles[cell] == .bridge)
                @as(f32, land.deck_height)
            else
                surface(field, mid.x, mid.z);
            if (mid.minus(p).length() > radius + 0.09) try halo(m, field, mid, 0, 0.058, green, 9);
        }
    }

    /// Selection is a separate mesh. Showing or cancelling a preview never
    /// dirties terrain geometry or changes the simulation.
    pub fn mark(self: *Display, g: *const Game, cmd: ?editor.Command, allowed: bool) !void {
        const b = self.get(.marker);
        b.mesh.clear();
        b.reset();
        const selection = cmd orelse return;
        if (selection.start >= land.count or selection.end >= land.count) return;
        try b.place(.identity, .white);
        const s = &g.world.state;
        const color = if (allowed) rgb(0xffe375).tagged(@backingInt(models.Material.cursor)) else rgb(0xff6249).tagged(@backingInt(models.Material.invalid));
        const draft = &g.history.draft;
        if (selection.tool == .bridge and draft.tiles.changes().len > 0) {
            for (draft.tiles.changes()) |change| try markCell(&b.mesh, s, @intCast(change.index), color);
        } else if ((selection.tool == .lower or selection.tool == .raise) and draft.area != null) {
            const area = draft.area.?;
            for (area.z0..area.z1) |z| for (area.x0..area.x1) |x| {
                try markCell(&b.mesh, s, @intCast(z * land.width + x), color);
            };
        } else {
            var stroke = geo.layout.Stroke.init(land.point(selection.start), land.point(selection.end));
            while (stroke.next()) |p| try markCell(&b.mesh, s, @intCast(p.index(land.width)), color);
        }
    }

    fn markCell(m: *Mesh, s: *const land.State, i: u32, color: Color) !void {
        const field = s.field();
        const h: f32 = if (s.tiles[i] == .bridge) land.deck_height else 0;
        for (field.triangles(i % land.width, i / land.width)) |tri| {
            var points = tri;
            for (&points) |*p| p.y = @max(p.y, h) + 0.074;
            try m.triangle(points[0], points[1], points[2], color);
        }
    }
};

test "rendering a populated landscape at several times does not affect a save" {
    const t = std.testing;
    var g = try Game.init(t.allocator);
    defer g.deinit();
    var d = try Display.init(t.allocator);
    defer d.deinit();
    for (0..4) |frame| {
        for (0..16) |_| try g.step();
        const snapshot = try g.save(t.allocator);
        defer t.allocator.free(snapshot);
        try d.landscape(&g.world.state, @intCast(frame / 2));
        try d.animate(&g);
        const cmd = editor.Command{ .tool = .bridge, .start = land.cell(17, 18), .end = land.cell(17, 18) };
        _ = try g.build(cmd, false);
        try d.mark(&g, cmd, true);
        try t.expect(d.get(.marker).mesh.vertices.items.len >= 18);
        const guest_id = g.world.entities.rows()[reserve.deer_count].id;
        try d.follow(&g, guest_id);
        try t.expect(d.get(.marker).mesh.vertices.items.len > 32 * 3 * 6);
        try d.follow(&g, g.world.entities.rows()[0].id);
        try t.expectEqual(32 * 3 * 6, d.get(.marker).mesh.vertices.items.len);
        try d.follow(&g, .{ .slot = guest_id.slot, .generation = 0 });
        try t.expectEqual(0, d.get(.marker).mesh.vertices.items.len);
        try t.expectEqual(reserve.deer_count * 4, d.get(.shin).instances.items.len);
        try t.expectEqual(g.guests(), d.get(.jacket).instances.items.len);
        try t.expectEqual(g.paths.len, d.get(.tower).instances.items.len);
        try t.expect(d.get(.fir).instances.items.len > 150);
        for (&d.batches) |*batch| {
            for (batch.instances.items) |copy| try t.expect(copy.transform.inverse() != null);
        }
        const after = try g.save(t.allocator);
        defer t.allocator.free(after);
        try t.expectEqualSlices(u8, snapshot, after);
    }
}
