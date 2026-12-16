//! Small SDL 2 runtime boundary. The headless engine never opens this library.
//! Keep platform types and numeric event tags private to the desktop backend.
const std = @import("std");
const builtin = @import("builtin");

const WinLib = struct {
    handle: *anyopaque,
    extern "kernel32" fn LoadLibraryExA([*:0]const u8, ?*anyopaque, u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(*anyopaque, [*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn FreeLibrary(*anyopaque) callconv(.winapi) i32;

    fn lookup(self: *WinLib, comptime T: type, name: [:0]const u8) ?T {
        return @ptrCast(@alignCast(GetProcAddress(self.handle, name.ptr) orelse return null));
    }

    fn close(self: *WinLib) void {
        _ = FreeLibrary(self.handle);
    }
};

pub const Library = if (builtin.os.tag == .windows) WinLib else std.DynLib;

fn open() !Library {
    if (comptime builtin.os.tag == .windows) {
        // Only search beside the executable and in System32.
        return .{ .handle = WinLib.LoadLibraryExA("SDL2.dll", null, 0x200 | 0x800) orelse return error.SdlUnavailable };
    }
    if (comptime builtin.os.tag == .macos) {
        for ([_][]const u8{
            "@executable_path/../Frameworks/SDL2.framework/SDL2",
            "/Library/Frameworks/SDL2.framework/SDL2",
            "/opt/homebrew/lib/libSDL2-2.0.0.dylib",
            "/usr/local/lib/libSDL2-2.0.0.dylib",
            "libSDL2-2.0.0.dylib",
        }) |path| return std.DynLib.open(path) catch continue;
        return error.SdlUnavailable;
    }
    return std.DynLib.open("libSDL2-2.0.so.0") catch error.SdlUnavailable;
}

pub const Handle = *anyopaque;
pub const Name = [*:0]const u8;
pub const Asset = *const anyopaque;
const Version = extern struct { major: u8, minor: u8, patch: u8 };
pub const Key = extern struct { scancode: i32, sym: i32, modifiers: u16, unused: u32 };
const Header = extern struct { kind: u32, stamp: u32 = 0, id: u32 = 0 };
pub const Event = extern union {
    kind: u32,
    window: extern struct { header: Header, change: u8, padding: [3]u8 = @splat(0), a: i32 = 0, b: i32 = 0 },
    key: extern struct { header: Header, state: u8, repeat: u8, padding: u16 = 0, key: Key },
    motion: extern struct { header: Header, which: u32 = 0, state: u32 = 0, x: i32, y: i32, dx: i32 = 0, dy: i32 = 0 },
    button: extern struct { header: Header, which: u32 = 0, button: u8, state: u8, clicks: u8 = 1, padding: u8 = 0, x: i32, y: i32 },
    wheel: extern struct { header: Header, which: u32 = 0, x: i32 = 0, y: i32, direction: u32 = 0, precise_x: f32 = 0, precise_y: f32 = 0 },
    drop: extern struct { kind: u32, stamp: u32, file: ?[*:0]u8, id: u32 },
    padding: [7]u64,
};
pub const AudioSpec = extern struct {
    frequency: c_int,
    format: u16,
    channels: u8,
    silence: u8 = 0,
    samples: u16,
    padding: u16 = 0,
    size: u32 = 0,
    callback: ?*const fn (?*anyopaque, [*]u8, c_int) callconv(.c) void = null,
    userdata: ?*anyopaque = null,
};

pub const Api = struct {
    SetMainReady: *const fn () callconv(.c) void,
    GetVersion: *const fn (*Version) callconv(.c) void,
    Init: *const fn (u32) callconv(.c) c_int,
    Quit: *const fn () callconv(.c) void,
    GetError: *const fn () callconv(.c) Name,
    CreateWindow: *const fn (Name, c_int, c_int, c_int, c_int, u32) callconv(.c) ?Handle,
    DestroyWindow: *const fn (Handle) callconv(.c) void,
    GetWindowSize: *const fn (Handle, *c_int, *c_int) callconv(.c) void,
    SetWindowSize: *const fn (Handle, c_int, c_int) callconv(.c) void,
    SetWindowMinimumSize: *const fn (Handle, c_int, c_int) callconv(.c) void,
    SetWindowFullscreen: *const fn (Handle, u32) callconv(.c) c_int,
    GetWindowFlags: *const fn (Handle) callconv(.c) u32,
    SetWindowTitle: *const fn (Handle, Name) callconv(.c) void,
    PollEvent: *const fn (*Event) callconv(.c) c_int,
    PushEvent: *const fn (*Event) callconv(.c) c_int,
    free: *const fn (?*anyopaque) callconv(.c) void,
    GetPerformanceCounter: *const fn () callconv(.c) u64,
    GetPerformanceFrequency: *const fn () callconv(.c) u64,
    Delay: *const fn (u32) callconv(.c) void,
    GetPrefPath: *const fn (Name, Name) callconv(.c) ?[*:0]u8,
    GL_SetAttribute: *const fn (c_int, c_int) callconv(.c) c_int,
    GL_CreateContext: *const fn (Handle) callconv(.c) ?Handle,
    GL_DeleteContext: *const fn (Handle) callconv(.c) void,
    GL_GetProcAddress: *const fn (Name) callconv(.c) ?*anyopaque,
    GL_GetDrawableSize: *const fn (Handle, *c_int, *c_int) callconv(.c) void,
    GL_SetSwapInterval: *const fn (c_int) callconv(.c) c_int,
    GL_SwapWindow: *const fn (Handle) callconv(.c) void,
    InitSubSystem: *const fn (u32) callconv(.c) c_int,
    QuitSubSystem: *const fn (u32) callconv(.c) void,
    OpenAudioDevice: *const fn (?Name, c_int, *const AudioSpec, ?*AudioSpec, c_int) callconv(.c) u32,
    CloseAudioDevice: *const fn (u32) callconv(.c) void,
    PauseAudioDevice: *const fn (u32, c_int) callconv(.c) void,
    GetQueuedAudioSize: *const fn (u32) callconv(.c) u32,
    QueueAudio: *const fn (u32, Asset, u32) callconv(.c) c_int,
    ClearQueuedAudio: *const fn (u32) callconv(.c) void,

    pub fn failure(self: Api, err: anyerror) anyerror {
        std.log.err("SDL2 {s} ({s})", .{ @errorName(err), self.GetError() });
        return err;
    }
};

pub const Sdl = struct {
    library: Library,
    api: Api,
    precise_wheel: bool,

    pub fn init() !Sdl {
        var lib = try open();
        errdefer lib.close();
        var api: Api = undefined;
        inline for (@typeInfo(Api).@"struct".field_names) |name| {
            @field(api, name) = lib.lookup(@TypeOf(@field(api, name)), "SDL_" ++ name) orelse return error.MissingSdlFunction;
        }
        var v: Version = undefined;
        api.GetVersion(&v);
        if (v.major != 2 or (v.minor == 0 and v.patch < 5)) return error.UnsupportedSdl;
        api.SetMainReady();
        if (api.Init(0x20) != 0) {
            const err = api.failure(error.VideoUnavailable);
            api.Quit();
            return err;
        }
        return .{ .library = lib, .api = api, .precise_wheel = v.minor > 0 or v.patch >= 18 };
    }
    pub fn deinit(self: *Sdl) void {
        self.api.Quit();
        self.library.close();
        self.* = undefined;
    }
};

test "the SDL 2 event ABI keeps room for every event and native pointer alignment" {
    try std.testing.expectEqual(56, @sizeOf(Event));
    try std.testing.expect(@alignOf(Event) >= @alignOf(usize));
    try std.testing.expectEqual(16, @offsetOf(@TypeOf(@as(Event, undefined).key), "key"));
    try std.testing.expectEqual(20, @offsetOf(@TypeOf(@as(Event, undefined).motion), "x"));
    try std.testing.expectEqual(20, @offsetOf(@TypeOf(@as(Event, undefined).button), "x"));
    try std.testing.expectEqual(28, @offsetOf(@TypeOf(@as(Event, undefined).wheel), "precise_x"));
}
