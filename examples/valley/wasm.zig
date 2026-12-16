//! Ownership stays in Zig. The host gets short-lived views into linear memory.
//! Reacquire a JS typed array after any call that could grow that memory.
const std = @import("std");
const geo = @import("geonomos");
const land = @import("land.zig");
const editor = @import("editor.zig");
const reserve = @import("reserve.zig");
const recording = @import("recording.zig");

const a = std.heap.wasm_allocator;
var instance: ?recording.Session = null;
var playback: ?recording.Player = null;
var last_error: [:0]const u8 = "";
var transfer: [recording.limits.bytes]u8 = undefined;
var revision: u32 = 0;
var camera: geo.geometry.Camera = undefined;
var has_view = false;
var subject: ?geo.entity.Id = null;

fn unselect() void {
    selection = null;
    subject = null;
}

fn fail(e: anyerror) i32 {
    last_error = @errorName(e);
    return -1;
}
fn game() *reserve.Game {
    if (playback) |*p| return &p.game;
    return &instance.?.game;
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

fn replace(next: recording.Session) i32 {
    if (instance) |*current| current.deinit();
    instance = next;
    unselect();
    revision +%= 1;
    return 0;
}

export fn start() i32 {
    if (playback != null) return fail(error.InReplay);
    const g = reserve.Game.init(a) catch |e| return fail(e);
    return replace(recording.Session.start(a, g) catch |e| return fail(e));
}

export fn restore(len: u32) i32 {
    if (playback != null) return fail(error.InReplay);
    if (len > reserve.limits.bytes) return fail(error.TooLarge);
    const g = reserve.Game.load(a, transfer[0..len]) catch |e| return fail(e);
    return replace(recording.Session.start(a, g) catch |e| return fail(e));
}

export fn checkpoint() i32 {
    if (playback != null and !playback.?.done) return fail(error.UnverifiedReplay);
    if (instance == null) return fail(error.NotStarted);
    const data = game().save(a) catch |e| return fail(e);
    defer a.free(data);
    @memcpy(transfer[0..data.len], data);
    return @intCast(data.len);
}

export fn step() i32 {
    if (instance == null) return fail(error.NotStarted);
    if (playback != null) return play(1);
    game().step() catch |e| return fail(e);
    return 0;
}

export fn advance(ns: u32) i32 {
    if (instance == null) return fail(error.NotStarted);
    if (playback) |*p| {
        const c = &p.game.world.clock;
        if (p.done or c.paused) return 0;
        c.accumulate(ns) catch |e| return fail(e);
        return play(@min(120, c.pending));
    }
    game().update(ns) catch |e| return fail(e);
    return 0;
}

export fn speed(factor: u32) i32 {
    if (instance == null) return fail(error.NotStarted);
    if (playback != null and playback.?.done) return fail(error.InReplay);
    if (factor > 4) return fail(error.InvalidSpeed);
    const clock = &game().world.clock;
    clock.paused = factor == 0;
    if (factor > 0) clock.setSpeed(@intCast(factor * 1000)) catch |e| return fail(e);
    return 0;
}

export fn resume_clock() i32 {
    if (instance == null) return fail(error.NotStarted);
    if (playback != null and playback.?.done) return fail(error.InReplay);
    game().world.clock.paused = false;
    return 0;
}

export fn edit(tool: u32, start_cell: u32, end_cell: u32, commit: u32) i32 {
    if (instance == null) return fail(error.NotStarted);
    if (playback != null) return fail(error.InReplay);
    if (tool > 255 or commit > 1) return fail(error.InvalidCommand);
    const cmd = editor.Command{
        .tool = std.enums.fromInt(editor.Tool, @as(u8, @intCast(tool))) orelse return fail(error.InvalidCommand),
        .start = start_cell,
        .end = end_cell,
    };
    const price = instance.?.build(cmd, commit != 0) catch |e| return fail(e);
    revision +%= commit;
    if (commit != 0) unselect();
    return @intCast(price);
}

export fn undo() i32 {
    if (instance == null) return fail(error.NotStarted);
    if (playback != null) return fail(error.InReplay);
    const price = instance.?.undo() catch |e| return fail(e);
    unselect();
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
    if (playback != null and playback.?.done) return 0;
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

const Display = @import("display.zig").Display;
const Kind = @import("models.zig").Kind;
var display: ?Display = null;
var selection: ?editor.Command = null;
var allowed = false;
var uploads: [Kind.count]Upload = undefined;

// A descriptor borrows both slices until the next mutating call. Flags:
// 1 = dynamic instances, 2 = dynamic mesh, 4 = blend,
// 8 = skip shadow pass, 16 = material changes with time,
// 32 = two-sided, 64 = small detail omitted in preview mode,
// 128 = foreground may be cut away around a followed subject.
const Upload = extern struct {
    vertices: [*]const geo.scene.Vertex,
    vertex_count: usize,
    instances: [*]const geo.scene.Instance,
    instance_count: usize,
    flags: u32,
};

export fn select(tool: u32, from: u32, to: u32) i32 {
    unselect();
    if (from >= land.count or to >= land.count) return 0;
    if (tool > 255) return fail(error.InvalidCommand);
    const kind = std.enums.fromInt(editor.Tool, @as(u8, @intCast(tool))) orelse return fail(error.InvalidCommand);
    const price = if (kind != .inspect) edit(tool, from, to, 0) else 0;
    allowed = price >= 0;
    selection = .{ .tool = kind, .start = from, .end = to };
    return price;
}

export fn batch_count() u32 {
    return Kind.count;
}

export fn frame() ?[*]const Upload {
    if (instance == null) return null;
    if (display == null) display = Display.init(a) catch |e| {
        _ = fail(e);
        return null;
    };
    const d = &display.?;
    draw(d) catch |e| {
        _ = fail(e);
        return null;
    };
    return &uploads;
}

fn draw(d: *Display) !void {
    try d.landscape(&game().world.state, revision);
    try d.animate(game());
    if (subject) |id| {
        try d.follow(game(), id);
    } else try d.mark(game(), selection, allowed);
    for (&d.batches, &uploads, 0..) |*b, *out, i| {
        const kind = std.enums.fromInt(Kind, i).?;
        const vertices = b.mesh.vertices.items;
        const instances = b.instances.items;
        out.* = .{
            .vertices = vertices.ptr,
            .vertex_count = vertices.len,
            .instances = instances.ptr,
            .instance_count = instances.len,
            .flags = switch (kind) {
                .marker => 1 | 2 | 4 | 8,
                .shadow => 1 | 4 | 8,
                .water => 8 | 16,
                .grass, .flowers, .rushes => 8 | 32 | 64,
                .trail => 8,
                .tower, .cabin, .sign => 32 | 128,
                .fir, .alder, .rock => 128,
                else => if (i >= Kind.dynamic) 1 else 0,
            },
        };
    }
}

export fn sim_seconds() f32 {
    const c = &game().world.clock;
    const n: f64 = @floatFromInt(c.tick % (3600 * reserve.hz));
    return @floatCast((n + c.alpha()) / reserve.hz);
}

export fn inspect(x: f32, y: f32) i32 {
    unselect();
    var cell = pick(x, y);
    if (!has_view or instance == null or !std.math.isFinite(x) or !std.math.isFinite(y)) return cell;
    const ray = camera.ray(x, y, 100);
    const s = &game().world.state;
    var nearest: f32 = if (s.field().pick(ray)) |hit| hit.t else std.math.inf(f32);
    for (0..game().paths.len + 1) |j| {
        const i = if (j == 0) land.lodge else game().paths.towers[j - 1];
        const p = land.center(i).plus(.init(0, s.floor(i), 0));
        const half = if (j == 0) geo.geometry.Vec3.init(1.32, 1.95, 0.96) else geo.geometry.Vec3.init(0.62, 2.6, 0.62);
        const box = geo.geometry.Bounds{ .min = p.minus(.init(half.x, 0, half.z)), .max = p.plus(half) };
        const hit = box.intersect(ray) orelse continue;
        if (hit < nearest) {
            nearest = hit;
            cell = @intCast(i);
        }
    }
    for (game().world.entities.rows()) |row| {
        const basis = Display.pose(game(), row.value, row.id.slot);
        const inverse = basis.inverse() orelse continue;
        const bounds: geo.geometry.Bounds = if (row.value.deer)
            .{ .min = .init(-0.24, 0, -0.42), .max = .init(0.24, 0.96, 0.58) }
        else
            .{ .min = .init(-0.23, 0, -0.20), .max = .init(0.23, 0.76, 0.20) };
        const hit = bounds.intersect(inverse.ray(ray)) orelse continue;
        if (hit < nearest) {
            nearest = hit;
            cell = @intCast(row.value.walk.cell);
            subject = row.id;
        }
    }
    return cell;
}

/// Select the next guest or deer in stable slot order. Retain the generation
/// in Zig so a departing guest cannot silently switch the camera to a new one.
export fn observe_next(deer: u32) i32 {
    if (instance == null or deer > 1) return -1;
    const after = if (subject) |id| id.slot + 1 else 0;
    var first: ?geo.entity.Id = null;
    var next: ?geo.entity.Id = null;
    for (game().world.entities.rows()) |row| {
        if (row.value.deer != (deer != 0)) continue;
        if (first == null or row.id.slot < first.?.slot) first = row.id;
        if (row.id.slot >= after and (next == null or row.id.slot < next.?.slot)) next = row.id;
    }
    const id = next orelse first orelse return -1;
    selection = null;
    subject = id;
    return @intCast(game().world.entities.get(id).?.walk.cell);
}

// Three f32 position components, then six u32 values. A transient view,
// valid until another call. Field order also appears in controls.js.
const Observation = extern struct {
    position: geo.geometry.Vec3,
    deer: u32,
    moving: u32,
    cell: u32,
    goal: u32,
    wait: u32,
    remaining: u32,
};
var info: Observation = undefined;

export fn observe() ?*const Observation {
    const id = subject orelse return null;
    const g = game();
    const actor = g.world.entities.get(id) orelse {
        subject = null;
        return null;
    };
    var buffer: [land.count]u32 = undefined;
    const trip = g.journey(id, &buffer) catch unreachable;
    info = .{
        .position = Display.pose(g, actor.*, id.slot).pos,
        .deer = @intFromBool(actor.deer),
        .moving = @intFromBool(actor.walk.moving()),
        .cell = actor.walk.cell,
        .goal = actor.goal,
        .wait = actor.wait,
        .remaining = if (trip) |journey| journey.ticks else 0,
    };
    return &info;
}

// Preserve full instance lists for shadow casters. Only the color pass can
// use screen culling. Reserve the whole scratch space before taking slices.
var visible: std.ArrayList(geo.scene.Instance) = .empty;
var filtered: [Kind.dynamic]Upload = undefined;

export fn cull() ?[*]const Upload {
    if (!has_view or display == null or display.?.version != revision) return null;
    var total: usize = 0;
    for (uploads[0..Kind.dynamic]) |upload| total += upload.instance_count;
    visible.resize(a, total) catch |e| {
        _ = fail(e);
        return null;
    };
    var offset: usize = 0;
    for (display.?.batches[0..Kind.dynamic], &filtered, 0..) |*b, *out, i| {
        out.* = uploads[i];
        if (b.instances.items.len < 2) continue;
        const bounds = b.mesh.bounds() orelse continue;
        const inside = b.visible(camera, bounds, 0.13, visible.items[offset..]) catch unreachable;
        out.instances = inside.ptr;
        out.instance_count = inside.len;
        offset += inside.len;
    }
    return &filtered;
}

export fn static_count() usize {
    return Kind.dynamic;
}

export fn recording_file() i32 {
    if (playback != null or instance == null) return fail(error.Unavailable);
    const bytes = instance.?.exportLog(a) catch |e| return fail(e);
    defer a.free(bytes);
    @memcpy(transfer[0..bytes.len], bytes);
    return @intCast(bytes.len);
}

export fn open_replay(len: u32) i32 {
    if (instance == null or playback != null) return fail(error.Unavailable);
    if (len > transfer.len) return fail(error.TooLarge);
    playback = recording.Player.init(a, transfer[0..len]) catch |e| return fail(e);
    unselect();
    revision +%= 1;
    return play(0);
}

export fn replay_status() u32 {
    if (playback) |*p| return if (p.done) 2 else 1;
    return 0;
}

export fn replay_progress() f32 {
    const p = if (playback) |*value| value else return 0;
    if (p.done) return 1;
    const start_tick = p.recording.log.start;
    const elapsed: f32 = @floatFromInt(p.game.world.clock.tick - start_tick);
    const span: f32 = @floatFromInt(@max(1, p.recording.end.clock.tick - start_tick));
    return elapsed / span;
}

fn play(ticks_to_play: u64) i32 {
    const p = &playback.?;
    const before = p.cursor.index;
    p.advance(ticks_to_play, 32) catch |e| {
        _ = close_replay(0);
        return fail(e);
    };
    if (p.cursor.index != before) revision +%= 1;
    return 0;
}

// Bound both ticks and commands. The host may call again on the next frame.
export fn fast_forward() i32 {
    if (playback == null) return fail(error.Unavailable);
    return play(600);
}

export fn close_replay(adopt: u32) i32 {
    const p = if (playback) |*value| value else return fail(error.Unavailable);
    if (adopt == 1) {
        if (!p.done) return fail(error.UnverifiedReplay);
        _ = replace(p.take());
    } else if (adopt == 0) {
        p.deinit();
        revision +%= 1;
        unselect();
    } else return fail(error.InvalidCommand);
    playback = null;
    return 0;
}
