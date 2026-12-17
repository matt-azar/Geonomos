//! OpenGL 3.3 core entry points scoped to a single active context.
const std = @import("std");
const builtin = @import("builtin");
const Window = @import("window.zig").Window;
const cc = if (builtin.os.tag == .windows) std.builtin.CallingConvention.winapi else std.builtin.CallingConvention.c;
const Name = [*:0]const u8;
const Gen = *const fn (i32, *u32) callconv(cc) void;
const Delete = *const fn (i32, *const u32) callconv(cc) void;
const Get = *const fn (u32, u32, *i32) callconv(cc) void;
const Log = *const fn (u32, i32, ?*i32, [*]u8) callconv(cc) void;
const Bind = *const fn (u32, u32) callconv(cc) void;
pub const color = 0x4000;
pub const depth = 0x0100;
pub const texture = 0x0de1;
pub const framebuffer = 0x8d40;
pub const renderbuffer = 0x8d41;
pub const depth_attachment = 0x8d00;
pub const depth24 = 0x81a6;
pub const rgba = 0x1908;
pub const bytes = 0x1401;
pub const floats = 0x1406;
pub const linear = 0x2601;
pub const nearest = 0x2600;
pub const compare = 0x884e;
pub const clamp = 0x812f;
pub const depth_test = 0x0b71;
pub const cull = 0x0b44;
pub const blend = 0x0be2;
pub const polygon_offset = 0x8037;
pub const array = 0x8892;
pub const elements = 0x8893;
pub const unsigned_int = 0x1405;
pub const stream_draw = 0x88e0;
pub const static_draw = 0x88e4;
pub const triangles = 4;

pub const Api = struct {
    GetString: *const fn (u32) callconv(cc) ?Name,
    GetIntegerv: *const fn (u32, *i32) callconv(cc) void,
    GetError: *const fn () callconv(cc) u32,
    Clear: *const fn (u32) callconv(cc) void,
    ClearColor: *const fn (f32, f32, f32, f32) callconv(cc) void,
    Viewport: *const fn (i32, i32, i32, i32) callconv(cc) void,
    Enable: *const fn (u32) callconv(cc) void,
    Disable: *const fn (u32) callconv(cc) void,
    BlendFunc: Bind,
    PolygonOffset: *const fn (f32, f32) callconv(cc) void,
    DepthMask: *const fn (u8) callconv(cc) void,
    ReadPixels: *const fn (i32, i32, i32, i32, u32, u32, *anyopaque) callconv(cc) void,
    CreateProgram: *const fn () callconv(cc) u32,
    CreateShader: *const fn (u32) callconv(cc) u32,
    ShaderSource: *const fn (u32, i32, [*]const [*]const u8, [*]const i32) callconv(cc) void,
    CompileShader: *const fn (u32) callconv(cc) void,
    AttachShader: Bind,
    GetShaderiv: Get,
    GetShaderInfoLog: Log,
    LinkProgram: *const fn (u32) callconv(cc) void,
    GetProgramiv: Get,
    GetProgramInfoLog: Log,
    UseProgram: *const fn (u32) callconv(cc) void,
    DeleteShader: *const fn (u32) callconv(cc) void,
    DeleteProgram: *const fn (u32) callconv(cc) void,
    GetUniformLocation: *const fn (u32, Name) callconv(cc) i32,
    Uniform1i: *const fn (i32, i32) callconv(cc) void,
    Uniform1f: *const fn (i32, f32) callconv(cc) void,
    Uniform2f: *const fn (i32, f32, f32) callconv(cc) void,
    Uniform3f: *const fn (i32, f32, f32, f32) callconv(cc) void,
    UniformMatrix3fv: *const fn (i32, i32, u8, [*]const f32) callconv(cc) void,
    UniformMatrix4fv: *const fn (i32, i32, u8, [*]const f32) callconv(cc) void,
    GenBuffers: Gen,
    DeleteBuffers: Delete,
    BindBuffer: Bind,
    BufferData: *const fn (u32, isize, ?*const anyopaque, u32) callconv(cc) void,
    GenVertexArrays: Gen,
    DeleteVertexArrays: Delete,
    BindVertexArray: *const fn (u32) callconv(cc) void,
    EnableVertexAttribArray: *const fn (u32) callconv(cc) void,
    DisableVertexAttribArray: *const fn (u32) callconv(cc) void,
    VertexAttribPointer: *const fn (u32, i32, u32, u8, i32, ?*const anyopaque) callconv(cc) void,
    VertexAttribDivisor: Bind,
    DrawArraysInstanced: *const fn (u32, i32, i32, i32) callconv(cc) void,
    DrawElementsInstanced: *const fn (u32, i32, u32, ?*const anyopaque, i32) callconv(cc) void,
    DrawArrays: *const fn (u32, i32, i32) callconv(cc) void,
    GenTextures: Gen,
    DeleteTextures: Delete,
    BindTexture: Bind,
    ActiveTexture: *const fn (u32) callconv(cc) void,
    GenerateMipmap: *const fn (u32) callconv(cc) void,
    TexParameteri: *const fn (u32, u32, i32) callconv(cc) void,
    TexImage2D: *const fn (u32, i32, i32, i32, i32, i32, u32, u32, ?*const anyopaque) callconv(cc) void,
    GenFramebuffers: Gen,
    DeleteFramebuffers: Delete,
    BindFramebuffer: Bind,
    FramebufferTexture2D: *const fn (u32, u32, u32, u32, i32) callconv(cc) void,
    DrawBuffer: *const fn (u32) callconv(cc) void,
    ReadBuffer: *const fn (u32) callconv(cc) void,
    CheckFramebufferStatus: *const fn (u32) callconv(cc) u32,
    GenRenderbuffers: Gen,
    DeleteRenderbuffers: Delete,
    BindRenderbuffer: Bind,
    RenderbufferStorageMultisample: *const fn (u32, i32, u32, i32, i32) callconv(cc) void,
    FramebufferRenderbuffer: *const fn (u32, u32, u32, u32) callconv(cc) void,
    BlitFramebuffer: *const fn (i32, i32, i32, i32, i32, i32, i32, i32, u32, u32) callconv(cc) void,

    pub fn load(win: *const Window) !Api {
        var api: Api = undefined;
        inline for (@typeInfo(Api).@"struct".field_names) |name| {
            @field(api, name) = @ptrCast(@alignCast(win.backend.api.GL_GetProcAddress("gl" ++ name) orelse {
                std.log.err("OpenGL function gl{s} is unavailable", .{name});
                return error.OpenGlUnavailable;
            }));
        }
        return api;
    }

    pub fn check(self: *const Api) !void {
        const code = self.GetError();
        if (code == 0) return;
        std.log.err("OpenGL error 0x{x}", .{code});
        return error.GraphicsFailure;
    }

    pub fn integer(self: *const Api, tag: u32) i32 {
        var value: i32 = 0;
        self.GetIntegerv(tag, &value);
        return value;
    }

    pub fn upload(self: *const Api, buffer: u32, items: anytype, dynamic: bool) !void {
        if (items.len == 0) return;
        const data = std.mem.sliceAsBytes(items);
        if (data.len > std.math.maxInt(isize)) return error.BufferTooLarge;
        self.BindBuffer(array, buffer);
        self.BufferData(array, @intCast(data.len), data.ptr, if (dynamic) stream_draw else static_draw);
    }

    pub fn attribute(self: *const Api, index: u32, count: i32, kind: u32, stride: i32, offset: usize, divisor: u32) void {
        self.EnableVertexAttribArray(index);
        self.VertexAttribPointer(index, count, kind, @intFromBool(kind == bytes), stride, @ptrFromInt(offset));
        self.VertexAttribDivisor(index, divisor);
    }

    pub fn textureDefaults(self: *const Api) void {
        self.TexParameteri(texture, 0x2800, linear);
        self.TexParameteri(texture, 0x2801, linear);
        self.TexParameteri(texture, 0x2802, clamp);
        self.TexParameteri(texture, 0x2803, clamp);
    }

    fn verify(self: *const Api, object: u32, comptime link: bool) !void {
        var success: i32 = 0;
        const get = if (link) self.GetProgramiv else self.GetShaderiv;
        get(object, if (link) 0x8b82 else 0x8b81, &success);
        if (success != 0) return;
        const log = if (link) self.GetProgramInfoLog else self.GetShaderInfoLog;
        var message: [4096]u8 = undefined;
        var length: i32 = 0;
        log(object, message.len, &length, &message);
        std.log.err("Shader {s}", .{message[0..@intCast(length)]});
        return if (link) error.LinkFailed else error.CompileFailed;
    }

    fn attach(self: *const Api, id: u32, shader_type: u32, sources: []const []const u8) !void {
        const handle = self.CreateShader(shader_type);
        if (handle == 0) return error.ShaderAllocationFailed;
        defer self.DeleteShader(handle);
        const header = "#version 330 core\n";
        var strings: [8][*]const u8 = undefined;
        var lengths: [8]i32 = undefined;
        if (sources.len >= strings.len) return error.TooManyShaderParts;
        strings[0] = header;
        lengths[0] = header.len;
        for (sources, 1..) |source, i| {
            strings[i] = source.ptr;
            lengths[i] = std.math.cast(i32, source.len) orelse return error.ShaderTooLarge;
        }
        self.ShaderSource(handle, @intCast(sources.len + 1), &strings, &lengths);
        self.CompileShader(handle);
        try self.verify(handle, false);
        self.AttachShader(id, handle);
    }

    pub fn program(self: *const Api, vertex: []const []const u8, fragment: []const []const u8) !u32 {
        const id = self.CreateProgram();
        if (id == 0) return error.ProgramAllocationFailed;
        errdefer self.DeleteProgram(id);
        try self.attach(id, 0x8b31, vertex);
        try self.attach(id, 0x8b30, fragment);
        self.LinkProgram(id);
        try self.verify(id, true);
        return id;
    }
};
