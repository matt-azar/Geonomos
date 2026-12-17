//! Offline resource pack writer and inspector for standalone games.
const std = @import("std");
const resources = @import("geonomos").resources;
const usage =
    \\zig build pack -- create OUTPUT ROOT PATH...
    \\zig build pack -- list PACK
    \\zig build pack -- verify PACK
    \\Use --magic ID before the command to select an eight-byte format ID.
    \\Use paths relative to ROOT. The output must be a new file.
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buf);
    run(init.gpa, init.io, .cwd(), args[1..], &out.interface) catch |err| {
        std.debug.print("pack failed with {s}\n", .{@errorName(err)});
        if (err == error.InvalidArguments) std.debug.print("{s}", .{usage});
        return 1;
    };
    try out.interface.flush();
    return 0;
}

fn run(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, argv: []const []const u8, out: *std.Io.Writer) !void {
    const eq = std.mem.eql;
    if (argv.len == 0 or eq(u8, argv[0], "--help")) return out.writeAll(usage);
    var options = resources.Options{};
    var args = argv;
    if (eq(u8, args[0], "--magic")) {
        if (args.len < 4 or args[1].len != options.magic.len) return error.InvalidArguments;
        @memcpy(&options.magic, args[1]);
        args = args[2..];
    }
    if (args.len < 2) return error.InvalidArguments;
    const path = args[1];
    const list = eq(u8, args[0], "list");
    var store = if (eq(u8, args[0], "create")) blk: {
        if (args.len < 4) return error.InvalidArguments;
        const root = try dir.openDir(io, args[2], .{});
        defer root.close(io);
        const bytes = try resources.buildFiles(a, io, root, args[3..], options);
        var pack = try resources.Store.initOwned(a, bytes, options);
        errdefer pack.deinit();
        var pending = try dir.createFileAtomic(io, path, .{});
        defer pending.deinit(io);
        try pending.file.writeStreamingAll(io, pack.bytes);
        try pending.link(io);
        break :blk pack;
    } else blk: {
        if (args.len != 2 or (!list and !eq(u8, args[0], "verify"))) return error.InvalidArguments;
        break :blk try resources.Store.open(a, io, dir, path, options);
    };
    defer store.deinit();
    if (list) for (store.entries) |entry| {
        try out.print("{s}\t{d}\t{s}\n", .{ @tagName(entry.kind), entry.data.len, entry.name });
    };
    try out.print("{d} assets | {d} bytes | Content SHA-256 {s}\n", .{
        store.entries.len, store.bytes.len, std.fmt.bytesToHex(store.checksum(), .lower),
    });
}

test "pack command atomically creates a new file, lists the selected assets and preserves existing output" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    try dir.createDirPath(t.io, "res");
    try dir.writeFile(t.io, .{ .sub_path = "res/tree.glb", .data = "tree" });
    try dir.writeFile(t.io, .{ .sub_path = "res/river.wav", .data = "water" });
    var buffer: [512]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    const create = &[_][]const u8{ "create", "set.pack", "res", "tree.glb", "river.wav" };
    try run(t.allocator, t.io, dir, create, &out);
    const report = out.buffered();
    try dir.writeFile(t.io, .{ .sub_path = "res/tree.glb", .data = "different" });
    try t.expectError(error.PathAlreadyExists, run(t.allocator, t.io, dir, create, &out));
    try run(t.allocator, t.io, dir, &.{ "verify", "set.pack" }, &out);
    try t.expectEqualStrings(report, out.buffered()[report.len..]);
    try run(t.allocator, t.io, dir, &.{ "list", "set.pack" }, &out);
    try t.expect(std.mem.indexOf(u8, out.buffered(), "audio\t5\triver.wav\nmodel\t4\ttree.glb\n") != null);
    try t.expectError(error.UnknownPackVersion, run(t.allocator, t.io, dir, &.{ "--magic", "OTHERPK1", "verify", "set.pack" }, &out));
    try t.expectError(error.InvalidArguments, run(t.allocator, t.io, dir, &.{ "create", "set.pack", "res" }, &out));
}
