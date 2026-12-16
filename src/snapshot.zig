//! Portable, length-bounded saves. Payloads use little endian integers and
//! declaration order. Never persist native padding, pointers or allocator state.
const std = @import("std");
const Allocator = std.mem.Allocator;
const t = std.testing;

pub const Schema = struct { name: [4]u8, version: u32 };
pub const Limits = struct {
    bytes: usize = 64 * 1024 * 1024,
    slots: u32 = 1_000_000,
    events: u32 = 1_000_000,
    /// Limit memory requested for decoded rows, slot metadata and events.
    storage: usize = 128 * 1024 * 1024,
};
const magic = "GEO1";
const header_len = 20;
const DecodeError = error{ Truncated, InvalidValue };
pub const EncodeError = Allocator.Error || error{ TooLarge, EncoderFinished };

fn checkInt(comptime T: type) void {
    if (T == usize or T == isize or @bitSizeOf(T) % 8 != 0 or @bitSizeOf(T) == 0)
        @compileError("use a fixed width integer with a whole number of bytes in snapshots");
}

pub const Encoder = struct {
    allocator: Allocator,
    buffer: std.ArrayList(u8) = .empty,
    limit: usize,

    pub fn init(allocator: Allocator, schema: Schema, limit: usize) !Encoder {
        if (limit < header_len) return error.TooLarge;
        var self = Encoder{ .allocator = allocator, .limit = limit };
        const header = try self.buffer.addManyAsSlice(allocator, header_len);
        @memcpy(header[0..4], magic);
        @memcpy(header[4..8], &schema.name);
        std.mem.writeInt(u32, header[8..12], schema.version, .little);
        @memset(header[12..], 0);
        return self;
    }

    pub fn deinit(self: *Encoder) void {
        self.buffer.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn write(self: *Encoder, value: anytype) EncodeError!void {
        if (self.buffer.items.len < header_len) return error.EncoderFinished;
        const T = @TypeOf(value);
        switch (@typeInfo(T)) {
            .int => {
                comptime checkInt(T);
                const n = @bitSizeOf(T) / 8;
                if (self.limit - self.buffer.items.len < n) return error.TooLarge;
                const dest = try self.buffer.addManyAsSlice(self.allocator, n);
                std.mem.writeInt(T, dest[0..n], value, .little);
            },
            .bool => try self.write(@as(u8, @intFromBool(value))),
            .float => {
                if (T != f32 and T != f64) @compileError("use f32 or f64 in snapshots");
                const Bits = if (T == f32) u32 else u64;
                try self.write(@as(Bits, @bitCast(value)));
            },
            .@"enum" => try self.write(@backingInt(value)),
            .optional => {
                try self.write(value != null);
                if (value) |item| try self.write(item);
            },
            .array => |a| {
                if (a.sentinel_ptr != null) @compileError("use regular arrays in snapshots");
                if (a.child == u8) {
                    if (self.limit - self.buffer.items.len < value.len) return error.TooLarge;
                    try self.buffer.appendSlice(self.allocator, &value);
                } else for (value) |item| try self.write(item);
            },
            .@"struct" => |info| {
                inline for (info.field_names, info.field_attrs) |name, attrs| {
                    if (attrs.@"comptime") @compileError("use runtime fields in snapshots");
                    try self.write(@field(value, name));
                }
            },
            else => @compileError("unsupported snapshot value: " ++ @typeName(T)),
        }
    }

    /// A length-prefixed binary section. Reserve the prefix and payload
    /// together so allocation failure never writes a partial section.
    pub fn writeBytes(self: *Encoder, bytes: []const u8) EncodeError!void {
        const n = self.buffer.items.len;
        if (n < header_len) return error.EncoderFinished;
        if (bytes.len > std.math.maxInt(u32) or self.limit - n < 4 or bytes.len > self.limit - n - 4) return error.TooLarge;
        const section = try self.buffer.addManyAsSlice(self.allocator, bytes.len + 4);
        std.mem.writeInt(u32, section[0..4], @intCast(bytes.len), .little);
        @memcpy(section[4..], bytes);
    }

    /// Transfers ownership of the complete file to the caller.
    pub fn finish(self: *Encoder) ![]u8 {
        const data = self.buffer.items;
        if (data.len < header_len) return error.EncoderFinished;
        const payload = data[header_len..];
        if (payload.len > std.math.maxInt(u32)) return error.TooLarge;
        std.mem.writeInt(u32, data[12..16], @intCast(payload.len), .little);
        std.mem.writeInt(u32, data[16..20], checksum(data), .little);
        return self.buffer.toOwnedSlice(self.allocator);
    }
};

fn checksum(data: []const u8) u32 {
    var crc = std.hash.Crc32.init();
    crc.update(data[0..16]);
    crc.update(data[header_len..]);
    return crc.final();
}

pub const Decoder = struct {
    rest: []const u8,

    pub fn init(data: []const u8, schema: Schema, limit: usize) !Decoder {
        if (data.len > limit) return error.TooLarge;
        if (data.len < header_len) return error.Truncated;
        if (!std.mem.eql(u8, data[0..4], magic)) return error.BadFormat;
        if (!std.mem.eql(u8, data[4..8], &schema.name)) return error.WrongSchema;
        if (std.mem.readInt(u32, data[8..12], .little) != schema.version) return error.UnsupportedVersion;
        if (std.mem.readInt(u32, data[12..16], .little) != data.len - header_len) return error.BadLength;
        if (std.mem.readInt(u32, data[16..20], .little) != checksum(data)) return error.BadChecksum;
        return .{ .rest = data[header_len..] };
    }

    pub fn read(self: *Decoder, comptime T: type) DecodeError!T {
        switch (@typeInfo(T)) {
            .int => {
                comptime checkInt(T);
                const n = @bitSizeOf(T) / 8;
                if (self.rest.len < n) return error.Truncated;
                const v = std.mem.readInt(T, self.rest[0..n], .little);
                self.rest = self.rest[n..];
                return v;
            },
            .bool => return switch (try self.read(u8)) {
                0 => false,
                1 => true,
                else => error.InvalidValue,
            },
            .float => {
                if (T != f32 and T != f64) @compileError("use f32 or f64 in snapshots");
                return @bitCast(try self.read(if (T == f32) u32 else u64));
            },
            .@"enum" => |e| return std.enums.fromInt(T, try self.read(e.tag_type)) orelse error.InvalidValue,
            .optional => |opt| return if (try self.read(bool)) try self.read(opt.child) else null,
            .array => |a| {
                if (a.sentinel_ptr != null) @compileError("use regular arrays in snapshots");
                var result: T = undefined;
                if (a.child == u8) {
                    if (self.rest.len < a.len) return error.Truncated;
                    @memcpy(&result, self.rest[0..a.len]);
                    self.rest = self.rest[a.len..];
                } else for (&result) |*item| item.* = try self.read(a.child);
                return result;
            },
            .@"struct" => |info| {
                var result: T = undefined;
                inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                    if (attrs.@"comptime") @compileError("use runtime fields in snapshots");
                    @field(result, name) = try self.read(Field);
                }
                return result;
            },
            else => @compileError("unsupported snapshot value: " ++ @typeName(T)),
        }
    }

    /// Borrow a length-prefixed section without allocating. The returned
    /// slice has the lifetime of the input file. Failure consumes no bytes.
    pub fn readBytes(self: *Decoder, limit: usize) ![]const u8 {
        if (self.rest.len < 4) return error.Truncated;
        const size = std.mem.readInt(u32, self.rest[0..4], .little);
        if (size > limit) return error.TooLarge;
        const payload = self.rest[4..];
        if (size > payload.len) return error.Truncated;
        self.rest = payload[size..];
        return payload[0..size];
    }

    pub fn finish(self: Decoder) !void {
        if (self.rest.len != 0) return error.TrailingBytes;
    }
};

/// Write in the destination directory, sync the temporary file, then rename.
/// A failed encode or write cannot truncate a previous save.
pub fn replace(dir: std.Io.Dir, io: std.Io, path: []const u8, bytes: []const u8) !void {
    var file = try dir.createFileAtomic(io, path, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.file.sync(io);
    try file.replace(io);
}

const schema_test: Schema = .{ .name = "TEST".*, .version = 3 };

test "fixed wire format, schema, checksum, trailing bytes, atomic replacement" {
    const Item = struct {
        a: u8,
        b: i32,
        c: [2]u16,
        d: ?f32,
        e: enum(u8) { a, b },
        f: bool,
    };
    const item: Item = .{ .a = 7, .b = -2, .c = .{ 1, 256 }, .d = 1.5, .e = .b, .f = false };
    var encoder = try Encoder.init(t.allocator, schema_test, 128);
    defer encoder.deinit();
    try encoder.write(item);
    const bytes = try encoder.finish();
    defer t.allocator.free(bytes);
    try t.expectEqualSlices(u8, &.{ 7, 254, 255, 255, 255, 1, 0, 0, 1, 1, 0, 0, 192, 63, 1, 0 }, bytes[20..]);
    var decoder = try Decoder.init(bytes, schema_test, 128);
    try t.expectError(error.TrailingBytes, decoder.finish());
    try t.expectEqualDeep(item, try decoder.read(Item));
    try decoder.finish();
    try t.expectError(error.Truncated, decoder.read(u16));
    try t.expectError(error.WrongSchema, Decoder.init(bytes, .{ .name = "GAME".*, .version = 3 }, 128));
    try t.expectError(error.UnsupportedVersion, Decoder.init(bytes, .{ .name = "TEST".*, .version = 2 }, 128));
    try t.expectError(error.BadLength, Decoder.init(bytes[0 .. bytes.len - 1], schema_test, 128));
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try replace(tmp.dir, t.io, "save", "old");
    try replace(tmp.dir, t.io, "save", bytes);
    var copy: [128]u8 = undefined;
    try t.expectEqualSlices(u8, bytes, try tmp.dir.readFile(t.io, "save", &copy));
    bytes[20] ^= 1;
    try t.expectError(error.BadChecksum, Decoder.init(bytes, schema_test, 128));
}

test "malformed primitive values fail safely" {
    var decoder = Decoder{ .rest = &.{ 2, 99 } };
    try t.expectError(error.InvalidValue, decoder.read(bool));
    try t.expectError(error.InvalidValue, decoder.read(enum(u8) { one, two }));
    try t.expectError(error.Truncated, decoder.read([5]u8));
}

test "binary sections are bounded before consuming data or writing a length" {
    const schema = Schema{ .name = "BLOB".*, .version = 1 };
    var writer = try Encoder.init(t.allocator, schema, 31);
    defer writer.deinit();
    try t.expectError(error.TooLarge, writer.writeBytes("too much"));
    try writer.writeBytes("abc");
    try writer.writeBytes("");
    try t.expectError(error.TooLarge, writer.writeBytes(""));
    const data = try writer.finish();
    defer t.allocator.free(data);
    var reader = try Decoder.init(data, schema, 31);
    try t.expectError(error.TooLarge, reader.readBytes(2));
    try t.expectEqualStrings("abc", try reader.readBytes(3));
    try t.expectEqual(0, (try reader.readBytes(0)).len);
    try t.expectError(error.Truncated, reader.readBytes(0));
    try reader.finish();
}
