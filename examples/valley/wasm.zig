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

const inspection = @import("inspection.zig");
export fn pick(x: f32, y: f32) i32 {
    if (instance == null or !has_view) return -1;
    return @intCast(inspection.pick(&game().world.state, camera, x, y) orelse return -1);
}

const Display = @import("display.zig").Display;
const Kind = @import("models.zig").Kind;
var display: ?Display = null;
var selection: ?editor.Command = null;
var allowed = false;
var uploads: [Kind.count]Upload = undefined;

// Keep the browser game's unindexed wire format independent of the native
// draw type. Host pointers, slices and new renderer options stay internal.
const Upload = extern struct {
    vertices: [*]const geo.scene.Vertex,
    vertex_count: usize,
    instances: [*]const geo.scene.Instance,
    instance_count: usize,
    style: geo.scene.Style,
};
comptime {
    if (@sizeOf(Upload) != 20) @compileError("expected five WebAssembly words per draw");
}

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
    var draws: [Kind.count]geo.scene.Draw = undefined;
    d.draws(&draws);
    for (draws, &uploads) |item, *out| {
        if (item.indices.len != 0 or item.albedo != null) return error.UnsupportedWebMesh;
        out.* = .{
            .vertices = item.vertices,
            .vertex_count = item.vertex_count,
            .instances = item.instances,
            .instance_count = item.instance_count,
            .style = item.style,
        };
    }
}

export fn sim_seconds() f32 {
    return inspection.seconds(game());
}

export fn inspect(x: f32, y: f32) i32 {
    unselect();
    if (instance == null or !has_view) return -1;
    const hit = inspection.inspect(game(), camera, x, y) orelse return -1;
    subject = hit.subject;
    return @intCast(hit.cell);
}

export fn observe_next(deer: u32) i32 {
    if (instance == null or deer > 1) return -1;
    const id = inspection.nextActor(game(), subject, deer != 0) orelse return -1;
    selection = null;
    subject = id;
    return @intCast(game().world.entities.get(id).?.walk.cell);
}

// Three f32 position components, then six u32 values. Valid until
// another call. Field order also appears in controls.js.
var info: inspection.Observation = undefined;
export fn observe() ?*const inspection.Observation {
    info = inspection.observe(game(), subject orelse return null) orelse {
        subject = null;
        return null;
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
