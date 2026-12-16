//! Pine Grove. Click a plot to plant or remove a tree. Space pauses growth.
//! This entire game imports just two public modules from a Geonomos package.
const std = @import("std");
const geo = @import("geonomos");
const desktop = @import("desktop");
const Transform = geo.geometry.Transform;
const side = 9;
const mature = 32;

const Grove = struct {
    plots: [side * side]u8 = @splat(0),
    clock: geo.Clock = .{ .hz = 4 },
    revision: u64 = 0,
    ground: geo.scene.Batch,
    trees: geo.scene.Batch,
    renderer: desktop.Renderer,
    window: *desktop.Window,
    check: bool,

    fn camera(size: desktop.Size) !geo.geometry.Camera {
        return .orbit(.init(0, 0, 0), 0.64, 0.69, @max(10, 13 / size.aspect()), size.aspect());
    }

    fn plant(self: *Grove, p: desktop.Point) !void {
        const size = self.window.size();
        if (!size.valid()) return;
        const at = desktop.Orbit.ndc(.from(p), size);
        const ray = (try camera(size)).ray(at.x, at.y, 100);
        const hit = ray.at(-ray.origin.y / ray.direction.y);
        const x = hit.x + 4.5;
        const z = hit.z + 4.5;
        if (x < 0 or z < 0 or x >= side or z >= side) return;
        const i = @as(usize, @intFromFloat(z)) * side + @as(usize, @intFromFloat(x));
        self.plots[i] = if (self.plots[i] == 0) 1 else 0;
        self.revision += 1;
    }

    pub fn event(self: *Grove, _: *desktop.Window, input: desktop.Event) !bool {
        switch (input) {
            .quit => return false,
            .button => |b| if (b.pressed and b.button == .left) try self.plant(b.at),
            .key => |k| if (k.pressed and !k.repeat) {
                if (k.code == .escape) return false;
                if (k.code == .space) self.clock.paused = !self.clock.paused;
            },
            else => {},
        }
        return true;
    }

    pub fn update(self: *Grove, ns: u64) !void {
        try self.clock.accumulate(ns);
        while (self.clock.take()) |_| {
            for (&self.plots) |*age| {
                if (age.* == 0 or age.* == mature) continue;
                age.* += 1;
                self.revision += 1;
            }
        }
    }

    pub fn draw(self: *Grove, size: desktop.Size, drawable: desktop.Size) !void {
        self.trees.reset();
        for (self.plots, self.ground.instances.items, 0..) |age, tile, id| {
            if (age == 0) continue;
            var color = geo.rng.at(73, id, 0, 1);
            const scale = (0.2 + f(age) / 40) * @as(f32, @floatCast(color.range(0.76, 1.12)));
            const tree = tile.transform.yaw(@floatCast(color.range(0, 6))).uniform(scale);
            try self.trees.place(tree, .rgb(if (color.below(4) == 0) 0xf9dc72 else 0xdbffff));
        }
        try self.renderer.draw(drawable, .{ .revision = self.revision, .camera = try camera(size) }, &.{
            .fromBatch(&self.ground, .{}),
            .fromBatch(&self.trees, .{}),
        });
        if (self.check) try self.window.post(.quit);
    }
};

fn f(n: anytype) f32 {
    return @floatFromInt(n);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const check = args.len == 2 and std.mem.eql(u8, args[1], "--check");
    var win = try desktop.Window.open(.{
        .title = "Pine Grove   /   Click a plot to plant or clear   /   Space to pause",
        .width = 960,
        .height = 720,
        .hidden = check,
    });
    defer win.deinit();
    var game = Grove{
        .window = &win,
        .check = check,
        .renderer = try .init(init.gpa, &win, .{
            .sun = try .orbit(.init(0, 0, 0), -0.8, 0.9, 16, 1),
            .clear = .init(0.76, 0.88, 0.85),
        }),
        .ground = .init(init.gpa),
        .trees = .init(init.gpa),
    };
    defer game.renderer.deinit();
    defer game.ground.deinit();
    defer game.trees.deinit();

    // Create two meshes once, then place as many copies as needed.
    try game.ground.mesh.box(Transform.at(.init(0, -0.33, 0)).scaled(.init(0.99, 0.42, 0.99)), .rgb(0x99623f));
    try game.ground.mesh.box(Transform.at(.init(0, -0.06, 0)).scaled(.init(0.99, 0.12, 0.99)), .rgb(0xa8c96a));
    try game.trees.mesh.box(Transform.at(.init(0, 0.35, 0)).scaled(.init(0.16, 0.7, 0.16)), .rgb(0x774938));
    for ([_]u24{ 0x247758, 0x439b61, 0x75b758 }, 0..) |green, i| {
        const layer = Transform.at(.init(0, 0.4 + 0.36 * f(i), 0)).uniform(1 - 0.14 * f(i));
        try game.trees.mesh.revolve(layer, 8, &.{ .{ .y = 0, .radius = 0.51 }, .{ .y = 1, .radius = 0 } }, .rgb(green));
    }
    for (&game.plots, 0..) |*age, i| {
        const pos = Transform.at(.init(f(i % side) - 4, 0, f(i / side) - 4));
        try game.ground.place(pos, .rgb(if (i % 2 == 0) 0xffffff else 0xe8f2de));
        var seeds = geo.rng.at(73, i, 0, 0);
        if (i != 40 and seeds.below(3) == 0) age.* = @intCast(seeds.below(mature) + 1);
    }

    if (check) try win.post(.{ .button = .{ .button = .left, .pressed = true, .at = .{ .x = 480, .y = 360 } } });
    var loop = desktop.Loop{ .suspend_on_blur = !check };
    try loop.run(&win, &game);
    if (check) {
        if (game.plots[40] != 1 or game.renderer.stats.draw_calls == 0) return error.StarterCheckFailed;
        std.debug.print("Pine Grove | planted center plot | {d} instances | {d} draws\n", .{
            game.trees.instances.items.len, game.renderer.stats.draw_calls,
        });
    }
}
