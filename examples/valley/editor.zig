//! Park policy for construction. The engine owns the reversible data edits.
const std = @import("std");
const geo = @import("geonomos");
const land = @import("land.zig");

pub const Tool = enum(u8) { inspect, trail, bridge, lookout, tree, raise, lower, clear };
pub const Command = struct { tool: Tool, start: u32, end: u32 };

pub const Edit = struct {
    tiles: geo.layout.Plan(land.Tile),
    corners: geo.terrain.Edit,
    price: u32 = 0,
    area: ?geo.terrain.Dirty = null,

    pub fn init(a: std.mem.Allocator) Edit {
        return .{ .tiles = .init(a), .corners = .init(a) };
    }

    pub fn deinit(self: *Edit) void {
        self.tiles.deinit();
        self.corners.deinit();
        self.* = undefined;
    }

    fn change(self: *Edit, s: *const land.State, i: u32, tool: Tool) !void {
        const old = s.tiles[i];
        const replacement: land.Tile = switch (tool) {
            .trail => blk: {
                if (old.walkable()) return;
                if (s.wet(i)) return error.NeedsBridge;
                break :blk .trail;
            },
            .tree => blk: {
                if (s.wet(i)) return error.OnWater;
                if (old.walkable()) return error.Occupied;
                break :blk .tree;
            },
            .lookout => blk: {
                if (s.wet(i)) return error.OnWater;
                if (old != .grass and old != .trail and old != .tree) return error.Occupied;
                if (s.sample(i).high - s.sample(i).low > 0.66) return error.TooSteep;
                break :blk .lookout;
            },
            .clear => blk: {
                if (old == .lodge) return error.Entrance;
                if (old == .bridge) {
                    var left = i;
                    while (left % land.width != 0 and s.tiles[left - 1] == .bridge) left -= 1;
                    var j = left;
                    while (j < left - left % land.width + land.width and s.tiles[j] == .bridge) : (j += 1) {
                        try self.tiles.set(&s.tiles, j, .grass);
                    }
                    return;
                }
                break :blk .grass;
            },
            else => unreachable,
        };
        try self.tiles.set(&s.tiles, i, replacement);
    }

    /// A single click spans the channel and puts trail on both banks.
    fn bridge(self: *Edit, s: *const land.State, i: u32) !void {
        if (!s.wet(i)) return error.SelectRiver;
        var left = i;
        var right = i;
        while (s.wet(left)) {
            if (left % land.width == 0) return error.NoBank;
            left -= 1;
        }
        while (s.wet(right)) {
            if (right % land.width == land.width - 1) return error.NoBank;
            right += 1;
        }
        if (right - left > 11) return error.TooWide;
        try self.change(s, left, .trail);
        for (left + 1..right) |j| try self.tiles.set(&s.tiles, j, .bridge);
        try self.change(s, right, .trail);
    }

    pub fn stage(self: *Edit, s: *const land.State, cmd: Command) !void {
        self.tiles.clear();
        self.corners.clear();
        self.area = null;
        self.price = 0;
        if (cmd.start >= land.count or cmd.end >= land.count) return error.OutOfBounds;
        switch (cmd.tool) {
            .inspect => return error.NoChange,
            .bridge => try self.bridge(s, cmd.end),
            .lookout => try self.change(s, cmd.end, .lookout),
            .trail, .clear, .tree => {
                var stroke = geo.layout.Stroke.init(land.point(cmd.start), land.point(cmd.end));
                while (stroke.next()) |p| try self.change(s, @intCast(p.index(land.width)), cmd.tool);
            },
            .raise, .lower => {
                const pos = land.center(cmd.end);
                const brush = geo.terrain.Brush{
                    .x = pos.x,
                    .z = pos.z,
                    .radius = 1.89,
                    .operation = .{ .shift = if (cmd.tool == .raise) 0.42 else -0.42 },
                    .min = -1.5,
                    .max = 5,
                };
                const area = try brush.preview(s.field(), &self.corners) orelse return error.NoChange;
                self.area = area;
                for (area.z0..area.z1) |z| for (area.x0..area.x1) |x| {
                    switch (s.tiles[z * land.width + x]) {
                        .lodge, .lookout, .bridge => return error.Foundation,
                        else => {},
                    }
                };
                self.price = 12;
            },
        }
        if (self.tiles.changes().len == 0 and self.corners.changes().len == 0) return error.NoChange;
        for (self.tiles.changes()) |c| {
            const cost: u32 = switch (c.after) {
                .grass => 0,
                .tree => 8,
                .trail => 5,
                .bridge => 18,
                .lookout => 95,
                .lodge => unreachable,
            };
            self.price += cost;
        }
        if (self.price > s.funds) return error.TooExpensive;
    }

    /// Apply to a private candidate so validation can still reject the edit.
    pub fn apply(self: *const Edit, s: *land.State, reverse: bool) !void {
        try self.corners.apply(&s.corners, if (reverse) .reverse else .forward);
        try self.tiles.apply(&s.tiles, if (reverse) .reverse else .forward);
        if (reverse) s.funds +|= self.price else s.funds -= self.price;
    }
};

// Keep bounded undo history. Moving the draft into a slot reuses the
// displaced slot's allocations for the next preview.
pub const History = struct {
    const capacity = 24;
    draft: Edit,
    entries: [capacity]Edit,
    next: usize = 0,
    len: usize = 0,

    pub fn init(a: std.mem.Allocator) History {
        return .{ .draft = .init(a), .entries = @splat(.init(a)) };
    }
    pub fn deinit(self: *History) void {
        for (&self.entries) |*e| e.deinit();
        self.draft.deinit();
    }
    pub fn record(self: *History) void {
        std.mem.swap(Edit, &self.entries[self.next], &self.draft);
        self.len = @min(self.len + 1, capacity);
        self.next = (self.next + 1) % capacity;
    }
    pub fn last(self: *History) !*const Edit {
        if (self.len == 0) return error.EmptyHistory;
        return &self.entries[(self.next + capacity - 1) % capacity];
    }
    pub fn pop(self: *History) void {
        self.next = (self.next + capacity - 1) % capacity;
        self.len -= 1;
    }
};
