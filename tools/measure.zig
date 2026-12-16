//! Paired comparisons with a trusted reference. See compare-systems.sh.
const std = @import("std");
const geo = @import("geonomos");
const ref = @import("reference");
const traffic = @import("traffic.zig");
const repeats = 7;
const n = 128;

fn hash(acc: u64, value: u64) u64 {
    return (acc ^ value) *% 0x100000001b3;
}

fn compare(io: std.Io, label: []const u8, task: anytype) !void {
    var timings: [2][repeats]u64 = undefined;
    var expected: ?u64 = null;
    for (0..repeats + 1) |round| {
        for (0..2) |shift| {
            const variant = (round + shift) % 2;
            const start = std.Io.Clock.awake.now(io);
            const signature = if (variant == 0) try task.run(false) else try task.run(true);
            std.mem.doNotOptimizeAway(signature);
            const ns = start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
            if (expected) |original| {
                if (signature != original) {
                    std.debug.print("{s} signature changed: {x} != {x}\n", .{ label, signature, original });
                    return error.OutputMismatch;
                }
            } else expected = signature;
            if (round != 0) timings[variant][round - 1] = @intCast(ns);
        }
    }
    for (&timings) |*series| std.mem.sort(u64, series, {}, std.sort.asc(u64));
    std.debug.print("{s}\t{d}\t{d}\t{x}\n", .{ label, timings[0][repeats / 2], timings[1][repeats / 2], expected.? });
}

fn Routes(comptime mode: ref.route.Kind) type {
    return struct {
        old: *ref.map.Map,
        new: *geo.route.Map,
        scratch: ref.route.Scratch = .{},
        output: ref.map.List(i32) = .{},
        search: geo.route.Search,
        pairs: [128]traffic.Pair = undefined,

        fn run(self: *@This(), comptime current: bool) !u64 {
            var signature: u64 = 0;
            for (self.pairs) |p| {
                if (current) {
                    var options = traffic.policy(mode, 12);
                    if (p.from == p.to) options.leave_blocked = true;
                    const path = try self.search.findWith(self.new, p.from, p.to, options);
                    signature = hash(signature, self.search.expanded);
                    if (path) |found| for (found.cells) |cell| {
                        signature = hash(signature, cell);
                    };
                } else {
                    ref.route.find(self.old, &self.scratch, mode, p.from, p.to, 12, &self.output);
                    signature = hash(signature, self.scratch.expanded);
                    for (self.output.buf[0..self.output.len]) |cell| signature = hash(signature, @intCast(cell));
                }
            }
            return signature;
        }
    };
}

fn routes(io: std.Io, a: std.mem.Allocator) !void {
    var old: ref.map.Map = undefined;
    old.init();
    defer old.deinit();
    try traffic.populate(n, &old);
    inline for (traffic.modes) |mode| {
        var map = try geo.route.Map.init(a, n, n);
        defer map.deinit();
        const start = std.Io.Clock.awake.now(io);
        try traffic.sync(&old, &map, mode);
        std.debug.print("# {s} first translation (ns): {d}\n", .{ @tagName(mode), start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds() });
        var task = Routes(mode){ .old = &old, .new = &map, .search = .{ .allocator = a } };
        defer task.scratch.free();
        defer task.output.free();
        defer task.search.deinit();
        for (&task.pairs, 0..) |*p, i| p.* = traffic.pair(n, i);
        try compare(io, "route-" ++ @tagName(mode), &task);
    }
}

const Sample = struct {
    old: ref.terrain.HeightField,
    new: geo.terrain.HeightField,
    fn run(self: *Sample, comptime current: bool) !u64 {
        var signature: u64 = 0;
        const field = if (current) &self.new else &self.old;
        for (0..262144) |i| {
            const x = @as(f64, @floatFromInt((i * 137) % 8192)) / 32;
            const z = @as(f64, @floatFromInt((i * 53) % 8191)) / 32;
            signature = hash(signature, @bitCast(field.heightAt(x, z)));
        }
        return signature;
    }
};

const Method = enum { rows, circle, gather };
fn Near(comptime method: Method) type {
    return struct {
        old: ref.spatial.SpatialIndex = .{},
        new: geo.spatial.Index,
        entries: [8192]geo.spatial.Entry = undefined,

        fn run(self: *@This(), comptime current: bool) !u64 {
            var signature: u64 = 0;
            if (current) {
                try self.new.rebuild(&self.entries);
            } else {
                self.old.begin();
                for (self.entries) |e| self.old.add(e.x, e.z, 0, e.id, 0);
                self.old.build();
            }
            for (self.entries) |e| {
                if (current) {
                    if (method == .gather) {
                        var ids: [8192]u32 = undefined;
                        const hits = try self.new.gather(e.x, e.z, 14, &ids);
                        for (hits) |id| signature = hash(signature, id);
                    } else if (method == .rows) {
                        var rows = try self.new.candidates(e.x, e.z, 14);
                        while (rows.nextRow()) |row| {
                            for (row) |neighbor| {
                                const x = neighbor.x - e.x;
                                const z = neighbor.z - e.z;
                                if (x * x + z * z <= 196) signature = hash(signature, neighbor.id);
                            }
                        }
                    } else {
                        var it = try self.new.near(e.x, e.z, 14);
                        while (it.next()) |neighbor| signature = hash(signature, neighbor.id);
                    }
                } else {
                    var it = self.old.near(e.x, e.z, 14);
                    while (it.next()) |neighbor| {
                        if (it.dist2(neighbor) <= 14 * 14) signature = hash(signature, neighbor.row());
                    }
                }
            }
            return signature;
        }
    };
}

const Memory = struct {
    old: ref.owned.PackedByteArray,
    new: geo.storage.Grid(u8),
    fn run(self: *Memory, comptime current: bool) !u64 {
        var sum: u64 = 0;
        for (0..512) |i| {
            var image = if (current) try self.new.clone(self.new.allocator) else self.old.share();
            defer image.deinit();
            const data = if (current) image.cells else image.itemsMut();
            std.mem.doNotOptimizeAway(data.ptr);
            sum = hash(sum, data[i * 107]);
        }
        return sum;
    }
};

const Work = struct {
    io: std.Io,
    workers: usize,
    values: [8192]u64 = undefined,
    turn: u64 = 0,
    fn update(self: *Work, _: usize, first: usize, last: usize) void {
        for (first..last) |index| {
            var stream = geo.rng.at(827, index, self.turn, 2);
            self.values[index] +%= stream.next();
        }
    }
    fn run(self: *Work, comptime current: bool) !u64 {
        @memset(&self.values, 0);
        for (0..128) |i| {
            self.turn = i;
            if (current) {
                try geo.jobs.each(self.io, self.workers, self.values.len, self, update);
            } else ref.jobs.each(self, self.values.len, update);
        }
        var sum: u64 = 0;
        for (self.values) |v| sum = hash(sum, v);
        return sum;
    }
};

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    const io = init.io;
    std.debug.print("# Median ns, one warm-up and {d} alternating pairs\ncase\treference\tgeonomos\tsignature\n", .{repeats});
    {
        var data: [65536]u8 = undefined;
        for (&data, 0..) |*b, i| b.* = @truncate(i);
        var mem = Memory{ .old = ref.owned.PackedByteArray.fromSlice(&data), .new = try geo.storage.Grid(u8).init(ref.owned.allocator, 256, 256, 0) };
        defer mem.old.deinit();
        defer mem.new.deinit();
        @memcpy(mem.new.cells, &data);
        try compare(io, "clone", &mem);
    }
    {
        var heights: [(n + 1) * (n + 1)]f32 = undefined;
        for (&heights, 0..) |*h, i| h.* = @as(f32, @floatFromInt(i * 173 % 194)) / 12;
        var sampling = Sample{ .old = .{ .n = n, .cell = 2, .heights = &heights }, .new = try geo.terrain.HeightField.init(&heights, n, n, 2) };
        try compare(io, "terrain", &sampling);
    }
    inline for ([_]Method{ .rows, .circle, .gather }) |method| {
        var task = Near(method){ .new = try geo.spatial.Index.init(a, 32, 32, 16) };
        defer task.new.deinit();
        task.old.init();
        defer task.old.deinit();
        task.old.resize(512);
        for (&task.entries, 0..) |*e, i| {
            var random = geo.rng.at(489, i, 4, 2);
            e.* = .{ .x = @floatFromInt(random.below(512)), .z = @floatFromInt(random.below(512)), .id = @intCast(i) };
        }
        try compare(io, "spatial-" ++ @tagName(method), &task);
    }
    inline for (.{ 1, 4 }) |workers| {
        try ref.jobs.start(io, workers);
        defer ref.jobs.halt();
        var task = Work{ .io = io, .workers = workers };
        try compare(io, std.fmt.comptimePrint("jobs-{d}", .{workers}), &task);
    }
    try routes(io, a);
}
