//! Bridge signed kernel row IDs and the CLI's infallible allocation
//! convention to Geonomos. Only used by tools/standalone.py.
const std = @import("std");
const Rows = @import("geonomos").storage.Rows(f64);
const allocator = @import("storage.zig").host.allocator;

pub const Table = struct {
    rows: Rows,
    slots: usize = 0,
    used: usize = 0,

    pub fn init(self: *Table, width: usize) void {
        self.* = .{ .rows = Rows.init(allocator, width, 0) catch @panic("empty row") };
    }
    pub fn deinit(self: *Table) void {
        self.rows.deinit();
    }
    pub fn clear(self: *Table) void {
        self.rows.clear();
        self.slots = 0;
        self.used = 0;
    }
    pub fn add(self: *Table) usize {
        const id = self.rows.add() catch |err| @panic(@errorName(err));
        self.slots = self.rows.capacity();
        self.used = self.rows.used;
        return id;
    }
    pub fn remove(self: *Table, id: usize) void {
        _ = self.rows.remove(id);
        self.used = self.rows.used;
    }
    pub fn row(self: *Table, id: i64) ?[]f64 {
        return self.rows.row(std.math.cast(usize, id) orelse return null);
    }
    pub fn isLive(self: *const Table, id: usize) bool {
        return self.rows.isLive(id);
    }
    pub fn all(self: *Table) []f64 {
        return self.rows.all();
    }
    pub fn taken(self: *const Table) []const u8 {
        return self.rows.taken();
    }
};
