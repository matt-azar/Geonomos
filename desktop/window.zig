//! One main-thread window with its own OpenGL core context. Size and pointer
//! input use logical pixels. Rendering uses drawable pixels for HiDPI displays.
const std = @import("std");
const sdl = @import("sdl.zig");

pub const Options = struct {
    title: [:0]const u8,
    width: u16 = 1280,
    height: u16 = 800,
    min_width: u16 = 1,
    min_height: u16 = 1,
    resizable: bool = true,
    hidden: bool = false,
    vsync: bool = true,
};

pub const Size = struct {
    width: i32,
    height: i32,

    pub fn valid(self: Size) bool {
        return self.width > 0 and self.height > 0;
    }

    pub fn aspect(self: Size) f32 {
        return @as(f32, @floatFromInt(self.width)) / @as(f32, @floatFromInt(self.height));
    }
};

// USB HID physical keys. The game decides which action each key triggers.
pub const Key = enum(i32) {
    a = 4,
    b,
    c,
    d,
    e,
    f,
    g,
    h,
    i,
    j,
    k,
    l,
    m,
    n,
    o,
    p,
    q,
    r,
    s,
    t,
    u,
    v,
    w,
    x,
    y,
    z,
    one = 30,
    two,
    three,
    four,
    five,
    six,
    seven,
    eight,
    nine,
    zero,
    enter = 40,
    escape,
    backspace,
    tab,
    space,
    minus,
    equals,
    left_bracket,
    right_bracket,
    comma = 54,
    period,
    slash,
    f1 = 58,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
    home = 74,
    page_up,
    delete,
    end,
    page_down,
    right,
    left,
    down,
    up,
    left_ctrl = 224,
    left_shift,
    left_alt,
    left_meta,
    right_ctrl,
    right_shift,
    right_alt,
    right_meta,
    _,
};

pub const Button = enum(u8) { left = 1, middle, right, back, forward, _ };
pub const Point = struct { x: i32, y: i32 };
pub const Event = union(enum) {
    quit,
    resized,
    focused: bool,
    move: Point,
    button: struct { button: Button, pressed: bool, at: Point },
    wheel: f32,
    key: struct { code: Key, pressed: bool, repeat: bool = false, shortcut: bool = false, shift: bool = false },
    /// The path is borrowed until the next poll or window destruction.
    file: []const u8,
};

pub const Window = struct {
    backend: sdl.Sdl,
    handle: sdl.Handle,
    context: sdl.Handle,
    frequency: u64,
    dropped: ?[*:0]u8 = null,
    vsync: bool,

    pub fn open(options: Options) !Window {
        if (options.width < options.min_width or options.height < options.min_height or
            options.min_width == 0 or options.min_height == 0) return error.InvalidSize;
        var backend = try sdl.Sdl.init();
        errdefer backend.deinit();
        const api = &backend.api;
        // GL 3.3 core (or newer) with a forward-compatible context. The
        // renderer owns its multisampled target so the window stays simple.
        const attributes = [_][2]c_int{ .{ 17, 3 }, .{ 18, 3 }, .{ 21, 1 }, .{ 20, 2 }, .{ 5, 1 }, .{ 6, 24 } };
        for (attributes) |pair| {
            if (api.GL_SetAttribute(pair[0], pair[1]) != 0) return api.failure(error.ContextConfiguration);
        }
        var flags: u32 = 0x2 | 0x2000; // OPENGL | ALLOW_HIGHDPI
        if (options.hidden) flags |= 0x8;
        if (options.resizable) flags |= 0x20;
        const centered = 0x2fff0000;
        const handle = api.CreateWindow(options.title, centered, centered, options.width, options.height, flags) orelse
            return api.failure(error.WindowUnavailable);
        errdefer api.DestroyWindow(handle);
        api.SetWindowMinimumSize(handle, options.min_width, options.min_height);
        const context = api.GL_CreateContext(handle) orelse return api.failure(error.ContextUnavailable);
        errdefer api.GL_DeleteContext(context);
        const sync = api.GL_SetSwapInterval(@intFromBool(options.vsync)) == 0 and options.vsync;
        const freq = api.GetPerformanceFrequency();
        if (freq == 0) return error.TimerUnavailable;
        return .{ .backend = backend, .handle = handle, .context = context, .frequency = freq, .vsync = sync };
    }

    pub fn deinit(self: *Window) void {
        self.releasePath();
        self.backend.api.GL_DeleteContext(self.context);
        self.backend.api.DestroyWindow(self.handle);
        self.backend.deinit();
        self.* = undefined;
    }

    fn releasePath(self: *Window) void {
        if (self.dropped) |path| self.backend.api.free(path);
        self.dropped = null;
    }

    /// System-specific per-user directory, with trailing separator. Caller
    /// owns the returned path. Use stable developer and game names.
    pub fn dataPath(self: *const Window, a: std.mem.Allocator, org: [:0]const u8, app: [:0]const u8) ![]u8 {
        const path = self.backend.api.GetPrefPath(org, app) orelse return error.NoDataDirectory;
        defer self.backend.api.free(path);
        return a.dupe(u8, std.mem.span(path));
    }

    pub fn size(self: *const Window) Size {
        var result: Size = undefined;
        self.backend.api.GetWindowSize(self.handle, &result.width, &result.height);
        return result;
    }

    pub fn drawable(self: *const Window) Size {
        var result: Size = undefined;
        self.backend.api.GL_GetDrawableSize(self.handle, &result.width, &result.height);
        return result;
    }

    pub fn resize(self: *const Window, width: u16, height: u16) !void {
        if (width == 0 or height == 0) return error.InvalidSize;
        self.backend.api.SetWindowSize(self.handle, width, height);
    }

    pub fn title(self: *const Window, text: [:0]const u8) void {
        self.backend.api.SetWindowTitle(self.handle, text);
    }

    pub fn minimized(self: *const Window) bool {
        return self.backend.api.GetWindowFlags(self.handle) & 0x40 != 0;
    }

    pub fn toggleFullscreen(self: *const Window) !void {
        const flags: u32 = if (self.backend.api.GetWindowFlags(self.handle) & 1 == 0) 0x1001 else 0;
        if (self.backend.api.SetWindowFullscreen(self.handle, flags) != 0) return error.FullscreenUnavailable;
    }

    pub fn ticks(self: *const Window) u64 {
        return self.backend.api.GetPerformanceCounter();
    }

    pub fn elapsedNs(self: *const Window, start: u64, end: u64) u64 {
        const duration = @as(u128, end -| start) * std.time.ns_per_s / self.frequency;
        return @intCast(@min(duration, std.math.maxInt(u64)));
    }

    pub fn delay(self: *const Window, ms: u32) void {
        self.backend.api.Delay(ms);
    }

    pub fn present(self: *const Window) void {
        self.backend.api.GL_SwapWindow(self.handle);
    }

    pub fn poll(self: *Window) ?Event {
        self.releasePath();
        var ev: sdl.Event = undefined;
        while (self.backend.api.PollEvent(&ev) != 0) switch (ev.kind) {
            0x100 => return .quit,
            0x200 => switch (ev.window.change) {
                5, 6, 9 => return .resized,
                12, 13 => return .{ .focused = ev.window.change == 12 },
                14 => return .quit,
                else => {},
            },
            0x300, 0x301 => return .{ .key = .{
                .code = @fromBackingInt(@intCast(ev.key.key.scancode)),
                .pressed = ev.kind == 0x300,
                .repeat = ev.key.repeat != 0,
                .shortcut = ev.key.key.modifiers & 0x0cc0 != 0,
                .shift = ev.key.key.modifiers & 3 != 0,
            } },
            0x400 => return .{ .move = .{ .x = ev.motion.x, .y = ev.motion.y } },
            0x401, 0x402 => return .{ .button = .{
                .button = @fromBackingInt(@intCast(ev.button.button)),
                .pressed = ev.kind == 0x401,
                .at = .{ .x = ev.button.x, .y = ev.button.y },
            } },
            0x403 => {
                const y: f32 = if (self.backend.precise_wheel and ev.wheel.precise_y != 0) ev.wheel.precise_y else @floatFromInt(ev.wheel.y);
                return .{ .wheel = if (ev.wheel.direction == 1) -y else y };
            },
            0x1000 => {
                self.dropped = ev.drop.file orelse continue;
                return .{ .file = std.mem.span(self.dropped.?) };
            },
            0x1001 => if (ev.drop.file) |path| self.backend.api.free(path),
            else => {},
        };
        return null;
    }

    /// Post synthetic input through the same platform queue as real events.
    /// File drops are intentionally restricted to system-owned strings.
    pub fn post(self: *const Window, event: Event) !void {
        var ev = std.mem.zeroes(sdl.Event);
        switch (event) {
            .quit => ev.kind = 0x100,
            .resized => ev.window = .{ .header = .{ .kind = 0x200 }, .change = 6 },
            .focused => |yes| ev.window = .{ .header = .{ .kind = 0x200 }, .change = if (yes) 12 else 13 },
            .move => |p| ev.motion = .{ .header = .{ .kind = 0x400 }, .x = p.x, .y = p.y },
            .button => |b| ev.button = .{
                .header = .{ .kind = if (b.pressed) 0x401 else 0x402 },
                .button = @backingInt(b.button),
                .state = @intFromBool(b.pressed),
                .x = b.at.x,
                .y = b.at.y,
            },
            .wheel => |y| {
                if (!std.math.isFinite(y)) return error.InvalidWheel;
                ev.wheel = .{ .header = .{ .kind = 0x403 }, .y = @intFromFloat(std.math.clamp(y, -32768, 32767)), .precise_y = y };
            },
            .key => |k| ev.key = .{
                .header = .{ .kind = if (k.pressed) 0x300 else 0x301 },
                .state = @intFromBool(k.pressed),
                .repeat = @intFromBool(k.repeat),
                .key = .{
                    .scancode = @backingInt(k.code),
                    .sym = 0,
                    .modifiers = @as(u16, if (k.shortcut) 0x40 else 0) | @intFromBool(k.shift),
                    .unused = 0,
                },
            },
            .file => return error.UnsupportedEvent,
        }
        if (self.backend.api.PushEvent(&ev) != 1) return error.QueueUnavailable;
    }
};
