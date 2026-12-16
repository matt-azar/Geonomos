//! Time complete neighborhood lists and counting on a shared index.
//! Exclude rebuilds of the source, include output and job dispatch.
const std = @import("std");
const geo = @import("geonomos");
const spatial = geo.spatial;
const agents = 8192;
const samples = 9;
const Method = enum { iterator, count, collect, single, parallel };
const methods = [_]Method{ .iterator, .count, .collect, .single, .parallel };

const Survey = struct {
    index: *const spatial.Index,
    queries: []const spatial.Circle,
    one: spatial.Neighborhoods,
    four: spatial.Neighborhoods,
    scratch: [agents]u32 = undefined,

    fn run(self: *Survey, io: std.Io, method: Method) !usize {
        var total: usize = 0;
        switch (method) {
            .iterator => for (self.queries) |q| {
                var it = try self.index.near(q.x, q.z, q.radius);
                while (it.next()) |e| total += @intFromBool(q.filter.accepts(e));
            },
            .count => for (self.queries) |q| {
                total += try self.index.count(q);
            },
            .collect => for (self.queries) |q| {
                const hits = try self.index.collect(q, &self.scratch);
                std.mem.doNotOptimizeAway(hits.ptr);
                total += hits.len;
            },
            .single, .parallel => {
                const lists = if (method == .single) &self.one else &self.four;
                try lists.rebuild(io, if (method == .single) 1 else 4, self.index, self.queries, 1_000_000);
                total = lists.matches();
            },
        }
        return total;
    }

    fn verify(self: *Survey) !u64 {
        var signature: u64 = 0;
        for (self.queries, 0..) |q, i| {
            const a = try self.one.get(i);
            const b = try self.four.get(i);
            const c = try self.index.collect(q, &self.scratch);
            if (!std.mem.eql(u32, a, b) or !std.mem.eql(u32, a, c)) return error.OrderChanged;
            if (try self.index.count(q) != a.len) return error.CountChanged;
            var it = try self.index.near(q.x, q.z, q.radius);
            var seen: usize = 0;
            signature = signature *% 31 +% a.len;
            while (it.next()) |e| {
                if (!q.filter.accepts(e)) continue;
                if (seen == a.len or a[seen] != e.id) return error.UnknownAgent;
                signature = signature *% 31 +% e.id;
                seen += 1;
            }
            if (seen != a.len) return error.MissingAgent;
        }
        return signature;
    }
};

pub fn main(init: std.process.Init) !void {
    var entries: [agents]spatial.Entry = undefined;
    var queries: [agents]spatial.Circle = undefined;
    for (&entries, &queries, 0..) |*e, *q, i| {
        var r = geo.rng.at(489, i, 4, 2);
        e.* = .{ .x = @floatCast(r.range(0, 512)), .z = @floatCast(r.range(0, 512)), .id = @intCast(i), .flags = @truncate(r.next()) };
        q.* = .{
            .x = e.x,
            .z = e.z,
            .radius = 14,
            .filter = .{ .exclude = e.id, .rejected = 4 },
        };
    }
    var index = try spatial.Index.init(init.gpa, 32, 32, 16);
    defer index.deinit();
    try index.rebuild(&entries);
    var survey: Survey = .{
        .index = &index,
        .queries = &queries,
        .one = .{ .allocator = init.gpa },
        .four = .{ .allocator = init.gpa },
    };
    defer survey.one.deinit();
    defer survey.four.deinit();
    const io = init.io;
    var timings: [methods.len][samples]i96 = undefined;
    const expected = try survey.run(io, .iterator);
    for (methods) |method| {
        if (try survey.run(io, method) != expected) return error.Mismatch;
    }
    const signature = try survey.verify();
    if (expected != 77_920 or signature != 0x6267e7215bdd5128) return error.ChangedWorkload;
    for (0..samples) |i| for (0..methods.len) |j| {
        const k = (i + j) % methods.len;
        const before = std.Io.Clock.awake.now(io);
        const matched = try survey.run(io, methods[k]);
        timings[k][i] = before.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
        if (matched != expected) return error.Mismatch;
    };
    if (signature != try survey.verify()) return error.UnstableResult;
    std.debug.print("{d} queries, {d} matching IDs, checksum 0x{x}\n", .{ agents, expected, signature });
    for (methods, &timings) |method, *series| {
        std.mem.sort(i96, series, {}, std.sort.asc(i96));
        std.debug.print("{s} median {d} ns\n", .{ @tagName(method), series[samples / 2] });
    }
}
