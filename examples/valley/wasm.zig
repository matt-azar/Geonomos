//! Ownership stays in Zig. The host gets short-lived views into linear memory.
//! Reacquire a JS typed array after any call that could grow that memory.
const std = @import("std");
const geo = @import("geonomos");
const land = @import("land.zig");
const editor = @import("editor.zig");
const reserve = @import("reserve.zig");

const a = std.heap.wasm_allocator;
var instance: ?reserve.Game = null;
var last_error: [:0]const u8 = "";
var transfer: [reserve.limits.bytes]u8 = undefined;
var revision: u32 = 0;
var camera: geo.geometry.Camera = undefined;
var has_view = false;

fn fail(e: anyerror) i32 {
    last_error = @errorName(e);
    return -1;
}
fn game() *reserve.Game {
    return &instance.?;
}

export fn message() [*:0]const u8 {
    return last_error.ptr;
}
export fn io_buffer() [*]u8 {
    return &transfer;
}
export fn io_capacity() u32 {
    return transfer.len;
}

fn replace(next: reserve.Game) i32 {
    if (instance) |*current| current.deinit();
    instance = next;
    revision +%= 1;
    return 0;
}

export fn start() i32 {
    return replace(reserve.Game.init(a) catch |e| return fail(e));
}

export fn restore(len: u32) i32 {
    if (len > transfer.len) return fail(error.TooLarge);
    return replace(reserve.Game.load(a, transfer[0..len]) catch |e| return fail(e));
}

export fn checkpoint() i32 {
    if (instance == null) return fail(error.NotStarted);
    const data = game().save(a) catch |e| return fail(e);
    defer a.free(data);
    @memcpy(transfer[0..data.len], data);
    return @intCast(data.len);
}

export fn step() i32 {
    if (instance == null) return fail(error.NotStarted);
    game().step() catch |e| return fail(e);
    return 0;
}

export fn advance(ns: u32) i32 {
    if (instance == null) return fail(error.NotStarted);
    game().update(ns) catch |e| return fail(e);
    return 0;
}

export fn speed(factor: u32) i32 {
    if (instance == null) return fail(error.NotStarted);
    if (factor > 4) return fail(error.InvalidSpeed);
    const clock = &game().world.clock;
    clock.paused = factor == 0;
    if (factor > 0) clock.setSpeed(@intCast(factor * 1000)) catch |e| return fail(e);
    return 0;
}

export fn edit(tool: u32, start_cell: u32, end_cell: u32, commit: u32) i32 {
    if (instance == null) return fail(error.NotStarted);
    if (tool > 255 or commit > 1) return fail(error.InvalidCommand);
    const cmd = editor.Command{
        .tool = std.enums.fromInt(editor.Tool, @as(u8, @intCast(tool))) orelse return fail(error.InvalidCommand),
        .start = start_cell,
        .end = end_cell,
    };
    const price = game().build(cmd, commit != 0) catch |e| return fail(e);
    revision +%= commit;
    return @intCast(price);
}

export fn undo() i32 {
    if (instance == null) return fail(error.NotStarted);
    const price = game().undo() catch |e| return fail(e);
    revision +%= 1;
    return @intCast(price);
}

export fn map_version() u32 {
    return revision;
}
export fn map_width() u32 {
    return land.width;
}
export fn map_depth() u32 {
    return land.depth;
}
export fn funds() u32 {
    return game().world.state.funds;
}
export fn guests() u32 {
    return game().guests();
}
export fn visits() u32 {
    return game().world.state.visits;
}
export fn sightings() u32 {
    return game().world.state.sightings;
}
export fn lookouts() u32 {
    return game().paths.len;
}
export fn ticks() f64 {
    return @floatFromInt(game().world.clock.tick);
}
export fn time_scale() f32 {
    const c = game().world.clock;
    return if (c.paused) 0 else @as(f32, @floatFromInt(c.speed_milli)) / 1000;
}
export fn undos() u32 {
    return game().history.len;
}
export fn tile(cell: u32) i32 {
    if (cell >= land.count) return -1;
    return @backingInt(game().world.state.tiles[cell]);
}
export fn elevation(cell: u32) f32 {
    if (cell >= land.count) return 0;
    return game().world.state.floor(cell);
}
export fn wet(cell: u32) u32 {
    if (cell >= land.count) return 0;
    return @intFromBool(game().world.state.wet(cell));
}
export fn deer_near(cell: u32) u32 {
    if (cell >= land.count) return 0;
    return game().nearby(cell);
}

export fn view(x: f32, y: f32, z: f32, yaw: f32, pitch: f32, span: f32, aspect: f32) ?*const geo.geometry.Camera {
    camera = geo.geometry.Camera.orbit(.init(x, y, z), yaw, pitch, span, aspect) catch return null;
    has_view = true;
    return &camera;
}

export fn pick(x: f32, y: f32) i32 {
    if (instance == null or !has_view or !std.math.isFinite(x) or !std.math.isFinite(y)) return -1;
    const ray = camera.ray(x, y, 100);
    const s = &game().world.state;
    var hit = s.field().pick(ray);
    // Water and deck surfaces can hide the terrain below.
    if (ray.direction.y < 0) {
        for ([_]f32{ land.water_level, land.deck_height }) |h| {
            const t = (h - ray.origin.y) / ray.direction.y;
            if (t < 0 or (hit != null and t > hit.?.t)) continue;
            const p = ray.at(t);
            if (!(p.x >= 0 and p.x < land.width and p.z >= 0 and p.z < land.depth)) continue;
            const u: usize = @intFromFloat(p.x);
            const v: usize = @intFromFloat(p.z);
            if (h == land.deck_height and s.tiles[v * land.width + u] != .bridge) continue;
            hit = .{ .x = u, .z = v, .point = p, .t = t };
        }
    }
    if (hit) |p| return @intCast(p.z * land.width + p.x);
    return -1;
}
