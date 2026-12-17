//! Compare two independent readers and writers on generated payloads only.
//! The optional reference module exports both resources.zig and pack.zig.
const std = @import("std");
const resources = @import("geonomos").resources;
const game = @import("reference");
const t = std.testing;
const options: resources.Options = .{ .magic = game.resources.magic.* };

test "both resource writers emit identical bytes and both readers see every payload" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "Cedar/wood");
    const suffixes = [_][]const u8{
        "bin", "Gltf", "GLB",  "txt", "csv",   "json", "hits", "Md",
        "png", "WEBP", "jpeg", "Jpg", "frag",  "veRt", "spv",  "ttf",
        "Otf", "WAV",  "OGG",  "Mp3", "Other",
    };
    const n = suffixes.len * 3;
    var names: [n][]const u8 = undefined;
    var keys: [n][64]u8 = undefined;
    var sources: [n]resources.Source = undefined;
    var data: [n][517]u8 = undefined;
    for (&names, &keys, &data, &sources, 0..) |*key, *buf, *payload, *src, i| {
        key.* = try std.fmt.bufPrint(buf, "Cedar/wood/{d}.{s}", .{ (i * 17) % n, suffixes[i % suffixes.len] });
        for (payload, 0..) |*b, j| b.* = @truncate(i * 259 + j * 41);
        src.* = .{ .name = key.*, .data = payload[0 .. 1 + (i * 97) % payload.len] };
        try tmp.dir.writeFile(t.io, .{ .sub_path = src.name, .data = src.data });
    }
    const pack = try game.pack.build(t.allocator, t.io, tmp.dir, &names);
    defer t.allocator.free(pack);
    std.mem.reverse([]const u8, &names);
    var ours = try resources.Store.init(t.allocator, pack, options);
    defer ours.deinit();
    const memory = try resources.build(t.allocator, &sources, options);
    defer t.allocator.free(memory);
    try t.expectEqualSlices(u8, pack, memory);
    var theirs = try game.resources.Store.initOwned(t.allocator, try resources.buildFiles(t.allocator, t.io, tmp.dir, &names, options));
    defer theirs.deinit();
    try t.expectEqualSlices(u8, pack, theirs.bytes);
    for (sources) |item| {
        const a = try ours.lookup(item.name);
        const b = try theirs.lookup(item.name);
        try t.expectEqual(@backingInt(a.kind), @backingInt(b.kind));
        try t.expectEqualSlices(u8, item.data, a.data);
        try t.expectEqualSlices(u8, a.data, b.data);
    }
}

fn checkAcceptance(bytes: []const u8) !void {
    var a: ?resources.Store = resources.Store.init(t.allocator, bytes, options) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => null,
    };
    defer if (a) |*store| store.deinit();
    var b: ?game.resources.Store = game.resources.Store.initOwned(t.allocator, try t.allocator.dupe(u8, bytes)) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => null,
    };
    defer if (b) |*store| store.deinit();
    try t.expectEqual(b != null, a != null);
}

test "resource readers agree after truncation, corruption and checksummed field edits" {
    const Sha256 = std.crypto.hash.sha2.Sha256;
    const bytes = try resources.build(t.allocator, &.{
        .{ .name = "A.obj", .data = "one" },
        .{ .name = "B.obj", .data = "two" },
        .{ .name = "z.obj", .data = "three" },
    }, options);
    defer t.allocator.free(bytes);
    const end = bytes.len - Sha256.digest_length;
    const copy = try t.allocator.dupe(u8, bytes);
    defer t.allocator.free(copy);
    for (0..bytes.len) |i| {
        try checkAcceptance(bytes[0..i]);
        @memcpy(copy, bytes);
        copy[i] ^= 1;
        try checkAcceptance(copy);
    }
    for (0..end) |i| {
        for ([_]u8{ 0, 1, 2, 9, '/', 'a', 'A', 255 }) |value| {
            @memcpy(copy, bytes);
            copy[i] = value;
            Sha256.hash(copy[0..end], copy[end..][0..Sha256.digest_length], .{});
            try checkAcceptance(copy);
        }
    }
}
