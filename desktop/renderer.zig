//! Instanced geometry with static shadows, cached landscape color and
//! depth, and a live pass for animation, water and selection overlays.
const std = @import("std");
const geo = @import("geonomos");
const gl = @import("gl.zig");
const window = @import("window.zig");
const Size = window.Size;
const Vec3 = geo.geometry.Vec3;
const Camera = geo.geometry.Camera;
const Perspective = geo.perspective.Camera;
const Allocator = std.mem.Allocator;

const Target = struct {
    id: u32 = 0,
    color: u32 = 0,
    depth: u32 = 0,

    fn create(api: *const gl.Api, size: Size, samples: i32) !Target {
        var t = Target{};
        errdefer t.deinit(api);
        api.GenFramebuffers(1, &t.id);
        api.BindFramebuffer(gl.framebuffer, t.id);
        defer api.BindFramebuffer(gl.framebuffer, 0);
        inline for (.{ .{ &t.color, 0x8058, 0x8ce0 }, .{ &t.depth, gl.depth24, gl.depth_attachment } }) |slot| {
            api.GenRenderbuffers(1, slot[0]);
            api.BindRenderbuffer(gl.renderbuffer, slot[0].*);
            api.RenderbufferStorageMultisample(gl.renderbuffer, samples, slot[1], size.width, size.height);
            api.FramebufferRenderbuffer(gl.framebuffer, slot[2], gl.renderbuffer, slot[0].*);
        }
        try api.check();
        if (api.CheckFramebufferStatus(gl.framebuffer) != 0x8cd5) return error.IncompleteTarget;
        return t;
    }

    fn deinit(self: *Target, api: *const gl.Api) void {
        api.DeleteRenderbuffers(1, &self.color);
        api.DeleteRenderbuffers(1, &self.depth);
        api.DeleteFramebuffers(1, &self.id);
        self.* = .{};
    }
};

const Batch = struct {
    vao: u32 = 0,
    mesh: u32 = 0,
    indices: u32 = 0,
    index_count: i32 = 0,
    uv: u32 = 0,
    albedo: u32 = 0,
    instances: u32 = 0,
    count: i32 = 0,
    copies: i32 = 0,
    total: i32 = 0,
    bounds: ?geo.geometry.Bounds = null,
    style: geo.scene.Style = .{},

    fn create(api: *const gl.Api) Batch {
        var b = Batch{};
        api.GenVertexArrays(1, &b.vao);
        api.GenBuffers(1, &b.mesh);
        api.GenBuffers(1, &b.instances);
        api.BindVertexArray(b.vao);
        api.BindBuffer(gl.array, b.mesh);
        const Vertex = geo.scene.Vertex;
        const Instance = geo.scene.Instance;
        api.attribute(0, 3, gl.floats, @sizeOf(Vertex), @offsetOf(Vertex, "position"), 0);
        api.attribute(1, 3, gl.floats, @sizeOf(Vertex), @offsetOf(Vertex, "normal"), 0);
        api.attribute(2, 4, gl.bytes, @sizeOf(Vertex), @offsetOf(Vertex, "color"), 0);
        api.BindBuffer(gl.array, b.instances);
        inline for (0..4) |i| api.attribute(3 + i, 3, gl.floats, @sizeOf(Instance), @sizeOf(Vec3) * i, 1);
        api.attribute(7, 4, gl.bytes, @sizeOf(Instance), @offsetOf(Instance, "tint"), 1);
        api.BindVertexArray(0);
        return b;
    }

    fn deinit(self: *Batch, api: *const gl.Api) void {
        api.DeleteVertexArrays(1, &self.vao);
        api.DeleteBuffers(1, &self.mesh);
        if (self.indices != 0) api.DeleteBuffers(1, &self.indices);
        if (self.uv != 0) api.DeleteBuffers(1, &self.uv);
        if (self.albedo != 0) api.DeleteTextures(1, &self.albedo);
        api.DeleteBuffers(1, &self.instances);
        self.* = undefined;
    }

    fn material(self: *Batch, api: *const gl.Api, data: geo.scene.Draw) !void {
        const texture = data.albedo orelse {
            if (self.albedo != 0) {
                api.DeleteTextures(1, &self.albedo);
                self.albedo = 0;
                api.BindVertexArray(self.vao);
                api.DisableVertexAttribArray(8);
                api.BindVertexArray(0);
            }
            return;
        };
        if (!texture.valid(data.vertex_count)) return error.InvalidTexture;
        if (@max(texture.width, texture.height) > api.integer(0x0d33)) return error.TextureTooLarge;
        if (self.uv == 0) api.GenBuffers(1, &self.uv);
        try api.upload(self.uv, texture.uv, false);
        api.BindVertexArray(self.vao);
        api.attribute(8, 2, gl.floats, @sizeOf([2]f32), 0, 0);
        api.BindVertexArray(0);

        if (self.albedo == 0) api.GenTextures(1, &self.albedo);
        api.ActiveTexture(0x84c1);
        defer api.ActiveTexture(0x84c0);
        api.BindTexture(gl.texture, self.albedo);
        api.TexImage2D(gl.texture, 0, gl.rgba, @intCast(texture.width), @intCast(texture.height), 0, gl.rgba, gl.bytes, texture.pixels.ptr);
        api.textureDefaults();
        if (texture.repeat) {
            api.TexParameteri(gl.texture, 0x2802, 0x2901);
            api.TexParameteri(gl.texture, 0x2803, 0x2901);
        }
        api.TexParameteri(gl.texture, 0x2801, 0x2703);
        api.GenerateMipmap(gl.texture);
    }

    fn update(self: *Batch, api: *const gl.Api, data: geo.scene.Draw, dirty: bool) !void {
        const s = data.style;
        var prior = self.style;
        if (s.moving) prior.two_sided = s.two_sided;
        if (!dirty and (!std.meta.eql(s, prior) or
            (self.albedo != 0) != (data.albedo != null) or
            ((!s.changing_mesh or self.index_count != 0 or self.albedo != 0) and self.count != data.vertex_count) or
            self.index_count != data.indices.len or
            (!s.moving and self.total != data.instance_count))) return error.StaleSceneRevision;
        self.style = s;
        if (dirty) {
            try self.material(api, data);
            self.index_count = std.math.cast(i32, data.indices.len) orelse return error.BufferTooLarge;
            if (self.index_count != 0) {
                if (@rem(self.index_count, 3) != 0) return error.InvalidTopology;
                for (data.indices) |i| if (i >= data.vertex_count) return error.InvalidIndex;
                if (self.indices == 0) api.GenBuffers(1, &self.indices);
                try api.upload(self.indices, data.indices, false);
                api.BindVertexArray(self.vao);
                api.BindBuffer(gl.elements, self.indices);
                api.BindVertexArray(0);
            }
        }
        if (dirty or s.changing_mesh) {
            self.count = std.math.cast(i32, data.vertex_count) orelse return error.BufferTooLarge;
            const vertices = data.vertices[0..data.vertex_count];
            self.bounds = if (!s.moving and !s.changing_mesh and data.instance_count > 1)
                geo.scene.Mesh.boundsOf(vertices)
            else
                null;
            try api.upload(self.mesh, vertices, s.changing_mesh);
        }
        if (dirty or s.moving) {
            self.total = std.math.cast(i32, data.instance_count) orelse return error.BufferTooLarge;
            self.copies = self.total;
            try api.upload(self.instances, data.instances[0..data.instance_count], s.moving);
        }
    }
};

const Uniforms = struct {
    sunCenter: i32,
    sunView: i32,
    center: i32,
    view: i32,
    light: i32,
    time: i32,
    texel: i32,
    camera: i32,
    sunDepth: i32,
    preview: i32,
    focusRadius: i32,
    perspectiveEnabled: i32,
    perspectiveView: i32,
    albedo: i32,
    hasAlbedo: i32,

    fn init(api: *const gl.Api, id: u32) Uniforms {
        var value: Uniforms = undefined;
        inline for (@typeInfo(Uniforms).@"struct".field_names) |name| {
            @field(value, name) = api.GetUniformLocation(id, name);
        }
        return value;
    }
};

fn matrix(c: Camera, range: f32) [9]f32 {
    return .{
        c.right.x / c.half_width, c.up.x / c.half_height, -c.back.x / range,
        c.right.y / c.half_width, c.up.y / c.half_height, -c.back.y / range,
        c.right.z / c.half_width, c.up.z / c.half_height, -c.back.z / range,
    };
}

const View = struct { camera: Camera, perspective: ?Perspective, range: f32, focus_radius: f32 };
const Pass = enum { shadow, landscape, live, blend };

pub const Renderer = struct {
    pub const Options = struct {
        /// Light-space camera, pointed at the center of the landscape.
        sun: Camera,
        sun_range: f32 = 100,
        shadow_size: u16 = 2048,
        samples: u8 = 4,
        clear: Vec3 = .init(0.63, 0.79, 0.82),
        /// Optional GLSL functions. Coordinate and lighting variables are
        /// shared with the WebGL backend.
        vertex: []const u8 = "void deform() {}",
        fragment: []const u8 = "vec4 shade() { return vec4(diffuse(pigment, normalize(face)), 1.); }",
        /// Set null to disable CPU culling for custom vertex deformations.
        cull_margin: ?f32 = 0,
        /// Recompute the light pass and receivers every frame, including
        /// moving objects. Leave off to reuse a stationary landscape.
        live_shadows: bool = false,
    };
    pub const Frame = struct {
        camera: Camera,
        perspective: ?Perspective = null,
        /// Change on any static edit or change to the batch layout.
        revision: u64,
        time: f32 = 0,
        range: f32 = 100,
        focus_radius: f32 = 0,
        preview: bool = false,

        /// Both lens depth conventions work. The GPU always uses OpenGL's
        /// negative-one-to-one depth, even for cameras shared with SDL.
        pub fn fromPerspective(c: Perspective, revision: u64) Frame {
            return .{
                .camera = .{ .center = c.eye, .right = c.right, .up = c.up, .back = c.forward.scale(-1), .half_width = 1, .half_height = 1 },
                .perspective = c,
                .revision = revision,
            };
        }
    };
    pub const Stats = struct {
        draw_calls: usize = 0,
        triangles: u64 = 0,
        shadows_baked: bool = false,
        landscape_drawn: bool = false,
        culled: usize = 0,
    };

    allocator: Allocator,
    api: gl.Api,
    lit: u32 = 0,
    shadow: u32 = 0,
    uniform: Uniforms = undefined,
    texture: u32 = 0,
    shadow_fb: u32 = 0,
    shadow_size: i32,
    samples: i32,
    clear: Vec3,
    margin: ?f32,
    live_shadows: bool,
    batches: std.ArrayList(Batch) = .empty,
    scratch: std.ArrayList(geo.scene.Instance) = .empty,
    size: Size = .{ .width = 0, .height = 0 },
    landscape: Target = .{},
    front: Target = .{},
    revision: ?u64 = null,
    cached: ?View = null,
    stats: Stats = .{},

    pub fn init(a: Allocator, win: *const window.Window, opts: Options) !Renderer {
        if (!(opts.sun_range > 0 and std.math.isFinite(opts.sun_range)) or opts.shadow_size == 0) return error.InvalidLight;
        if (opts.cull_margin) |m| if (m < 0 or !std.math.isFinite(m)) return error.InvalidMargin;
        const api = try gl.Api.load(win);
        var r = Renderer{
            .allocator = a,
            .live_shadows = opts.live_shadows,
            .api = api,
            .shadow_size = @min(opts.shadow_size, api.integer(0x0d33)),
            .samples = @min(opts.samples, api.integer(0x8d57)),
            .clear = opts.clear,
            .margin = opts.cull_margin,
        };
        errdefer r.deinit();
        const layout = @embedFile("shaders/layout.glsl");
        r.shadow = try api.program(&.{ layout, @embedFile("shaders/depth.glsl") }, &.{"void main() {}"});
        const native = "#define NATIVE_MODEL\n";
        r.lit = try api.program(&.{ native, layout, @embedFile("shaders/lit.glsl"), opts.vertex }, &.{ native, @embedFile("shaders/surface.glsl"), opts.fragment });
        r.uniform = Uniforms.init(&api, r.lit);

        api.GenTextures(1, &r.texture);
        api.BindTexture(gl.texture, r.texture);
        api.TexImage2D(gl.texture, 0, gl.depth24, r.shadow_size, r.shadow_size, 0, 0x1902, 0x1405, null);
        api.textureDefaults();
        api.TexParameteri(gl.texture, 0x884c, gl.compare);
        api.TexParameteri(gl.texture, 0x884d, 0x0203);
        api.GenFramebuffers(1, &r.shadow_fb);
        api.BindFramebuffer(gl.framebuffer, r.shadow_fb);
        defer api.BindFramebuffer(gl.framebuffer, 0);
        api.FramebufferTexture2D(gl.framebuffer, gl.depth_attachment, gl.texture, r.texture, 0);
        api.DrawBuffer(0);
        api.ReadBuffer(0);
        if (api.CheckFramebufferStatus(gl.framebuffer) != 0x8cd5) return error.IncompleteShadowMap;

        for ([_]u32{ r.shadow, r.lit }) |id| {
            const u = Uniforms.init(&api, id);
            api.UseProgram(id);
            api.Uniform3f(u.sunCenter, opts.sun.center.x, opts.sun.center.y, opts.sun.center.z);
            api.UniformMatrix3fv(u.sunView, 1, 0, &matrix(opts.sun, opts.sun_range));
        }
        const sun = opts.sun.back;
        api.Uniform3f(r.uniform.light, sun.x, sun.y, sun.z);
        api.Uniform1f(r.uniform.texel, 1 / @as(f32, @floatFromInt(r.shadow_size)));
        api.Uniform1i(r.uniform.sunDepth, 0);
        api.Uniform1i(r.uniform.albedo, 1);
        try api.check();
        return r;
    }

    pub fn deinit(self: *Renderer) void {
        const api = &self.api;
        for (self.batches.items) |*b| b.deinit(api);
        self.batches.deinit(self.allocator);
        self.scratch.deinit(self.allocator);
        self.landscape.deinit(api);
        self.front.deinit(api);
        api.DeleteTextures(1, &self.texture);
        api.DeleteFramebuffers(1, &self.shadow_fb);
        api.UseProgram(0);
        api.DeleteProgram(self.lit);
        api.DeleteProgram(self.shadow);
        self.* = undefined;
    }

    pub fn device(self: *const Renderer) []const u8 {
        return std.mem.span(self.api.GetString(0x1f01) orelse return "unknown");
    }

    pub fn software(self: *const Renderer) bool {
        const gpu = self.device();
        for ([_][]const u8{ "llvmpipe", "softpipe", "SwiftShader", "Software Rasterizer" }) |tag| {
            if (std.mem.indexOf(u8, gpu, tag) != null) return true;
        }
        return false;
    }

    fn resize(self: *Renderer, size: Size) !void {
        if (std.meta.eql(self.size, size)) return;
        var landscape = try Target.create(&self.api, size, self.samples);
        errdefer landscape.deinit(&self.api);
        const front = try Target.create(&self.api, size, 0);
        self.landscape.deinit(&self.api);
        self.front.deinit(&self.api);
        self.landscape = landscape;
        self.front = front;
        self.size = size;
        self.cached = null;
    }

    fn submit(self: *Renderer, pass: Pass, radius: f32, preview: bool) void {
        const api = &self.api;
        var cut = false;
        var textured = false;
        if (pass != .shadow) api.Uniform1i(self.uniform.hasAlbedo, 0);
        for (self.batches.items) |b| {
            if (b.count == 0 or b.copies == 0) continue;
            const s = b.style;
            const dynamic = s.moving or s.changing_mesh;
            switch (pass) {
                .shadow => if ((dynamic and !self.live_shadows) or s.no_shadow) continue,
                .landscape => if (dynamic or s.blend or s.animated or (preview and s.detail)) continue,
                .live => if ((!dynamic and !s.animated) or s.blend) continue,
                .blend => if (!s.blend) continue,
            }
            if (radius > 0 and s.cutaway != cut) {
                cut = s.cutaway;
                api.Uniform1f(self.uniform.focusRadius, if (cut) radius else 0);
            }
            if (s.two_sided) api.Disable(gl.cull) else api.Enable(gl.cull);
            if (pass != .shadow and (textured or b.albedo != 0)) {
                textured = b.albedo != 0;
                api.Uniform1i(self.uniform.hasAlbedo, @intFromBool(textured));
                api.ActiveTexture(0x84c1);
                api.BindTexture(gl.texture, b.albedo);
                api.ActiveTexture(0x84c0);
            }
            api.BindVertexArray(b.vao);
            if (b.index_count == 0) {
                api.DrawArraysInstanced(gl.triangles, 0, b.count, b.copies);
            } else {
                api.DrawElementsInstanced(gl.triangles, b.index_count, gl.unsigned_int, null, b.copies);
            }
            self.stats.draw_calls += 1;
            const count = if (b.index_count == 0) b.count else b.index_count;
            self.stats.triangles +|= @as(u64, @intCast(@divTrunc(count, 3))) * @as(u64, @intCast(b.copies));
        }
        if (cut) api.Uniform1f(self.uniform.focusRadius, 0);
        api.BindVertexArray(0);
    }

    fn upload(self: *Renderer, draws: []const geo.scene.Draw, revision: u64) !void {
        const api = &self.api;
        const dirty = self.revision != revision;
        if (!dirty and draws.len != self.batches.items.len) return error.StaleSceneRevision;
        while (self.batches.items.len > draws.len) {
            var batch = self.batches.pop().?;
            batch.deinit(api);
        }
        try self.batches.ensureTotalCapacity(self.allocator, draws.len);
        while (self.batches.items.len < draws.len) self.batches.appendAssumeCapacity(.create(api));
        for (self.batches.items, draws) |*b, data| try b.update(api, data, dirty);
        if (!dirty and !self.live_shadows) return;
        // Restore full lists before baking again. The last view may have
        // culled an offscreen caster that shadows an onscreen receiver.
        if (!dirty) for (self.batches.items, draws) |*b, data| {
            if (b.copies == b.total) continue;
            b.copies = b.total;
            try api.upload(b.instances, data.instances[0..data.instance_count], true);
        };
        api.BindFramebuffer(gl.framebuffer, self.shadow_fb);
        api.Viewport(0, 0, self.shadow_size, self.shadow_size);
        api.Clear(gl.depth);
        api.UseProgram(self.shadow);
        api.Enable(gl.polygon_offset);
        api.PolygonOffset(1, 1);
        self.submit(.shadow, 0, false);
        api.Disable(gl.polygon_offset);
        api.BindFramebuffer(gl.framebuffer, 0);
        self.stats.shadows_baked = true;
        self.revision = revision;
        self.cached = null;
    }

    fn restrict(self: *Renderer, view: View, draws: []const geo.scene.Draw) !void {
        const margin = self.margin orelse return;
        const frustum = if (view.perspective) |lens| lens.frustum() else null;
        for (self.batches.items, draws) |*b, data| {
            const bounds = b.bounds orelse continue;
            try self.scratch.resize(self.allocator, data.instance_count);
            var n: usize = 0;
            for (data.instances[0..data.instance_count]) |item| {
                const inside = if (frustum) |f| f.visible(bounds, item.transform, margin) else bounds.visible(view.camera, item.transform, margin);
                if (inside) {
                    self.scratch.items[n] = item;
                    n += 1;
                }
            }
            self.stats.culled += data.instance_count - n;
            b.copies = @intCast(n);
            try self.api.upload(b.instances, self.scratch.items[0..n], true);
        }
    }

    /// Draw into the window's back buffer. The caller can add a UI or
    /// capture a screenshot before Window.present(). No CPU data is retained.
    pub fn draw(self: *Renderer, size: Size, frame: Frame, draws: []const geo.scene.Draw) !void {
        if (!size.valid()) return error.InvalidSize;
        if (!(frame.range > 0 and std.math.isFinite(frame.range) and frame.focus_radius >= 0 and
            std.math.isFinite(frame.focus_radius) and std.math.isFinite(frame.time))) return error.InvalidFrame;
        errdefer self.revision = null;
        const api = &self.api;
        const u = &self.uniform;
        self.stats = .{};
        try self.resize(size);
        api.ActiveTexture(0x84c0);
        api.BindTexture(gl.texture, self.texture);
        api.Enable(gl.depth_test);
        api.DepthMask(1);
        api.Disable(gl.blend);
        api.BlendFunc(0x0302, 0x0303);
        try self.upload(draws, frame.revision);

        const camera = frame.camera;
        const view: View = .{ .camera = camera, .perspective = frame.perspective, .range = frame.range, .focus_radius = frame.focus_radius };
        const w = if (frame.preview) @max(1, @divTrunc(size.width, 2)) else size.width;
        const h = if (frame.preview) @max(1, @divTrunc(size.height, 2)) else size.height;
        api.Viewport(0, 0, w, h);
        api.UseProgram(self.lit);
        api.Uniform1i(u.preview, @intFromBool(frame.preview));
        api.Uniform3f(u.center, camera.center.x, camera.center.y, camera.center.z);
        api.Uniform3f(u.view, camera.back.x, camera.back.y, camera.back.z);
        api.UniformMatrix3fv(u.camera, 1, 0, &matrix(camera, frame.range));
        api.Uniform1i(u.perspectiveEnabled, @intFromBool(frame.perspective != null));
        if (frame.perspective) |lens| {
            var c = lens;
            c.lens.depth = .negative_one_to_one;
            api.UniformMatrix4fv(u.perspectiveView, 1, 0, &c.matrix());
        }
        const both = gl.color | gl.depth;
        if (frame.preview or self.cached == null or !std.meta.eql(self.cached.?, view)) {
            try self.restrict(view, draws);
            api.BindFramebuffer(gl.framebuffer, if (frame.preview) self.front.id else self.landscape.id);
            api.ClearColor(self.clear.x, self.clear.y, self.clear.z, 1);
            api.Clear(both);
            api.Uniform1f(u.time, 0);
            self.submit(.landscape, frame.focus_radius, frame.preview);
            self.stats.landscape_drawn = true;
            // Instance lists now describe this view. A preview may have
            // discarded animated objects needed by a previously cached view.
            self.cached = if (frame.preview) null else view;
        }
        if (!frame.preview) {
            // Copy the cached depth as well as color. Moving objects behind
            // hills and buildings remain occluded on a stationary camera.
            api.BindFramebuffer(0x8ca8, self.landscape.id);
            api.BindFramebuffer(0x8ca9, self.front.id);
            api.BlitFramebuffer(0, 0, w, h, 0, 0, w, h, both, gl.nearest);
        }
        api.Uniform1f(u.time, frame.time);
        self.submit(.live, frame.focus_radius, false);
        api.Enable(gl.blend);
        api.DepthMask(0);
        self.submit(.blend, 0, false);
        api.DepthMask(1);
        api.Disable(gl.blend);
        api.BindFramebuffer(0x8ca8, self.front.id);
        api.BindFramebuffer(0x8ca9, 0);
        api.BlitFramebuffer(0, 0, w, h, 0, 0, size.width, size.height, gl.color, if (frame.preview) gl.linear else gl.nearest);
        api.BindFramebuffer(gl.framebuffer, 0);
        api.Viewport(0, 0, size.width, size.height);
        try api.check();
    }

    /// Lower-left origin, one RGBA8 pixel per cell. Read before presentation.
    pub fn read(self: *const Renderer, pixels: []u8) !void {
        if (!self.size.valid()) return error.NoFrame;
        const count = @as(u64, @intCast(self.size.width)) * @as(u64, @intCast(self.size.height));
        if (pixels.len != count * 4) return error.InvalidBuffer;
        self.api.ReadPixels(0, 0, self.size.width, self.size.height, gl.rgba, gl.bytes, pixels.ptr);
        try self.api.check();
    }
};

test "OpenGL projection agrees with picking in the simulation" {
    const c = try Camera.orbit(.init(17.25, 1.18, 14.8), 0.48, 0.71, 18.1, 1.67);
    const p = Vec3.init(13, 0.25, 12);
    const m = matrix(c, 100);
    const delta = p.minus(c.center);
    const expected = c.project(p);
    for ([_]f32{ expected.x, expected.y, -expected.z / 100 }, 0..) |coord, i| {
        const actual = m[i] * delta.x + m[3 + i] * delta.y + m[6 + i] * delta.z;
        try std.testing.expectApproxEqAbs(coord, actual, 0.00001);
    }
}
