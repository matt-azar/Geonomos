// Optional WebGL 2 backend for Geonomos scene batches. Each host provides
// its own material functions. Programs and GPU buffers belong to one context.
class GeoRenderer {
    constructor(canvas, material, light, shadowSize = 2048) {
        const gl = canvas.getContext('webgl2', {
            alpha: false, antialias: false, powerPreference: 'high-performance',
        });
        if (!gl) throw Error('WebGL 2 is unavailable. Enable hardware acceleration or try another browser.');
        this.gl = gl;
        this.batches = [];
        this.light = light;
        this.version = null;
        this.shadowSize = Math.min(shadowSize, gl.getParameter(gl.MAX_TEXTURE_SIZE));
        const layout = `#version 300 es
            precision highp float;
            layout(location=0) in vec3 vertex;
            layout(location=1) in vec3 normal;
            layout(location=2) in vec4 color;
            layout(location=3) in vec3 axisX;
            layout(location=4) in vec3 axisY;
            layout(location=5) in vec3 axisZ;
            layout(location=6) in vec3 origin;
            layout(location=7) in vec4 tint;
            uniform vec3 sunCenter;
            uniform mat3 sunView;
        `;
        this.depth = this.program(layout + `
            void main() {
                vec3 world = mat3(axisX, axisY, axisZ) * vertex + origin;
                gl_Position = vec4(sunView * (world - sunCenter), 1.);
            }
        `, `#version 300 es
            precision highp float;
            void main() {}
        `);
        this.lit = this.program(layout + `
            uniform vec3 center;
            uniform mat3 camera;
            uniform float time;
            out vec3 surface;
            out vec3 face;
            out vec3 pigment;
            out vec3 local;
            out vec3 lightPosition;
            flat out int tag;
        ` + material.vertex + `
            void main() {
                tag = int(round(color.w * 255.));
                local = vertex;
                surface = mat3(axisX, axisY, axisZ) * vertex + origin;
                mat3 cofactor = mat3(cross(axisY, axisZ), cross(axisZ, axisX), cross(axisX, axisY));
                face = normalize(cofactor * normal);
                pigment = color.rgb * tint.rgb;
                deform();
                lightPosition = (sunView * (surface - sunCenter)) * .5 + .5;
                gl_Position = vec4(camera * (surface - center), 1.);
            }
        `, `#version 300 es
            precision highp float;
            precision highp sampler2DShadow;
            uniform sampler2DShadow sunDepth;
            uniform vec3 light;
            uniform vec3 view;
            uniform vec3 center;
            uniform float focusRadius;
            uniform float time;
            uniform float texel;
            uniform bool preview;
            in vec3 surface;
            in vec3 face;
            in vec3 pigment;
            in vec3 local;
            in vec3 lightPosition;
            flat in int tag;
            out vec4 pixel;
            float visibility(float cosine) {
                vec3 p = lightPosition;
                if (any(lessThan(p, vec3(0.))) || any(greaterThan(p, vec3(1.)))) return 1.;
                p.z -= .00013 + .00044 * (1. - max(0., cosine));
                if (preview) return texture(sunDepth, p);
                float f = texel * .73;
                return .25 * (
                    texture(sunDepth, p + vec3(-f, -f, 0.)) +
                    texture(sunDepth, p + vec3( f, -f, 0.)) +
                    texture(sunDepth, p + vec3(-f,  f, 0.)) +
                    texture(sunDepth, p + vec3( f,  f, 0.)));
            }
            vec3 diffuse(vec3 base, vec3 n) {
                float cosine = dot(n, light);
                float sun = max(0., cosine) * visibility(cosine);
                vec3 ambient = mix(vec3(.42,.36,.32), vec3(.62,.73,.83), n.y * .5 + .5);
                return base * (ambient + sun * vec3(.55, .48, .34));
            }
        ` + material.fragment + `
            void main() {
                // Clear only foreground fragments of opt-in scenery. A
                // screen-stable dither softens the edge without sorting
                // transparent surfaces or affecting the shadow map.
                if (focusRadius > 0.) {
                    vec3 offset = surface - center;
                    float depth = dot(offset, view);
                    vec3 plane = offset - depth * view;
                    float r2 = dot(plane, plane) / (focusRadius * focusRadius);
                    if (depth > -.4 && r2 < 1.) {
                        float noise = fract(52.982 * fract(dot(floor(gl_FragCoord.xy), vec2(.06711,.00584))));
                        if (smoothstep(.48, 1., r2) <= noise) discard;
                    }
                }
                pixel = shade();
            }
        `);

        this.texture = gl.createTexture();
        this.fbo = gl.createFramebuffer();
        gl.bindTexture(gl.TEXTURE_2D, this.texture);
        gl.texStorage2D(gl.TEXTURE_2D, 1, gl.DEPTH_COMPONENT24, this.shadowSize, this.shadowSize);
        for (const key of [gl.TEXTURE_MAG_FILTER, gl.TEXTURE_MIN_FILTER]) {
            gl.texParameteri(gl.TEXTURE_2D, key, gl.LINEAR);
        }
        for (const key of [gl.TEXTURE_WRAP_S, gl.TEXTURE_WRAP_T]) {
            gl.texParameteri(gl.TEXTURE_2D, key, gl.CLAMP_TO_EDGE);
        }
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_COMPARE_MODE, gl.COMPARE_REF_TO_TEXTURE);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_COMPARE_FUNC, gl.LEQUAL);
        gl.bindFramebuffer(gl.FRAMEBUFFER, this.fbo);
        gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.DEPTH_ATTACHMENT, gl.TEXTURE_2D, this.texture, 0);
        gl.drawBuffers([gl.NONE]);
        gl.readBuffer(gl.NONE);
        if (gl.checkFramebufferStatus(gl.FRAMEBUFFER) !== gl.FRAMEBUFFER_COMPLETE) {
            throw Error('The graphics driver cannot allocate the shadow map.');
        }
        gl.bindFramebuffer(gl.FRAMEBUFFER, null);
        gl.enable(gl.DEPTH_TEST);
        gl.blendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA);

        const sun = this.matrix(light.camera, light.range);
        for (const p of [this.depth, this.lit]) {
            gl.useProgram(p.id);
            gl.uniform3fv(p.sunCenter, light.camera.subarray(0, 3));
            gl.uniformMatrix3fv(p.sunView, false, sun);
        }
        gl.uniform3fv(this.lit.light, light.camera.subarray(9, 12));
        gl.uniform1f(this.lit.texel, 1 / this.shadowSize);
        gl.uniform1i(this.lit.sunDepth, 0);
    }

    program(vertex, fragment) {
        const gl = this.gl, id = gl.createProgram();
        for (const [kind, src] of [[gl.VERTEX_SHADER, vertex], [gl.FRAGMENT_SHADER, fragment]]) {
            const shader = gl.createShader(kind);
            gl.shaderSource(shader, src);
            gl.compileShader(shader);
            if (!gl.getShaderParameter(shader, gl.COMPILE_STATUS)) throw Error(gl.getShaderInfoLog(shader));
            gl.attachShader(id, shader);
            gl.deleteShader(shader);
        }
        gl.linkProgram(id);
        if (!gl.getProgramParameter(id, gl.LINK_STATUS)) throw Error(gl.getProgramInfoLog(id));
        const p = {id};
        for (let i = 0; i < gl.getProgramParameter(id, gl.ACTIVE_UNIFORMS); ++i) {
            const {name} = gl.getActiveUniform(id, i);
            p[name] = gl.getUniformLocation(id, name);
        }
        return p;
    }

    // Camera is a packed Zig geometry.Camera. Coordinates in front of
    // the focal plane must have smaller depth values than those behind.
    matrix(c, range) {
        return new Float32Array([
            c[3]/c[12], c[6]/c[13], -c[9]/range,
            c[4]/c[12], c[7]/c[13], -c[10]/range,
            c[5]/c[12], c[8]/c[13], -c[11]/range,
        ]);
    }

    batch() {
        const gl = this.gl;
        const b = {vao: gl.createVertexArray(), vertices: gl.createBuffer(), instances: gl.createBuffer()};
        gl.bindVertexArray(b.vao);
        function attribute(index, size, type, stride, offset, divisor) {
            gl.enableVertexAttribArray(index);
            gl.vertexAttribPointer(index, size, type, type === gl.UNSIGNED_BYTE, stride, offset);
            gl.vertexAttribDivisor(index, divisor);
        }
        gl.bindBuffer(gl.ARRAY_BUFFER, b.vertices);
        attribute(0, 3, gl.FLOAT, 28, 0, 0);
        attribute(1, 3, gl.FLOAT, 28, 12, 0);
        attribute(2, 4, gl.UNSIGNED_BYTE, 28, 24, 0);
        gl.bindBuffer(gl.ARRAY_BUFFER, b.instances);
        for (let i = 0; i < 4; ++i) attribute(3 + i, 3, gl.FLOAT, 52, 12 * i, 1);
        attribute(7, 4, gl.UNSIGNED_BYTE, 52, 48, 1);
        gl.bindVertexArray(null);
        return b;
    }

    upload(buffer, address, count, version) {
        const gl = this.gl, dirty = version !== this.version;
        const info = new Uint32Array(buffer, address, count * 5);
        const copy = (handle, offset, length, dynamic) => {
            if (!length) return;
            gl.bindBuffer(gl.ARRAY_BUFFER, handle);
            gl.bufferData(gl.ARRAY_BUFFER, new Uint8Array(buffer, offset, length),
                dynamic ? gl.STREAM_DRAW : gl.STATIC_DRAW);
        };
        for (let i = 0; i < count; ++i) {
            const [vertices, n, instances, copies, flags] = info.subarray(5 * i, 5 * i + 5);
            if (!dirty && !(flags & 3)) continue;
            const b = this.batches[i] ??= this.batch();
            b.count = n;
            b.copies = copies;
            b.flags = flags;
            if (dirty || (flags & 2)) copy(b.vertices, vertices, n * 28, flags & 2);
            if (dirty || (flags & 1)) copy(b.instances, instances, copies * 52, flags & 1);
        }
        if (dirty) {
            // Bake the static light pass only when the landscape changes.
            gl.bindFramebuffer(gl.FRAMEBUFFER, this.fbo);
            gl.viewport(0, 0, this.shadowSize, this.shadowSize);
            gl.clear(gl.DEPTH_BUFFER_BIT);
            gl.useProgram(this.depth.id);
            gl.enable(gl.POLYGON_OFFSET_FILL);
            gl.polygonOffset(1, 1);
            this.pass(0, 1 | 2 | 8);
            gl.disable(gl.POLYGON_OFFSET_FILL);
            gl.bindFramebuffer(gl.FRAMEBUFFER, null);
            this.version = version;
            this.cachedView = null;
        }
    }

    // Replace the static instance lists after the light pass. Each view can
    // hide different objects, including objects that cast visible shadows.
    restrict(buffer, address, count) {
        const gl = this.gl;
        const info = new Uint32Array(buffer, address, count * 5);
        for (let i = 0; i < count; ++i) {
            const b = this.batches[i];
            const offset = info[5*i+2], copies = info[5*i+3];
            b.copies = copies;
            if (copies === 0) continue;
            gl.bindBuffer(gl.ARRAY_BUFFER, b.instances);
            gl.bufferData(gl.ARRAY_BUFFER, new Uint8Array(buffer, offset, copies * 52), gl.STREAM_DRAW);
        }
        this.cachedView = null;
    }

    pass(mask, skip, radius = 0) {
        const gl = this.gl;
        let active = false;
        for (const b of this.batches) {
            if (!b.count || !b.copies || (b.flags & skip) || (b.flags & mask) !== mask) continue;
            const cut = radius > 0 && !!(b.flags & 128);
            if (active !== cut) {
                gl.uniform1f(this.lit.focusRadius, cut ? radius : 0);
                active = cut;
            }
            if (b.flags & 32) gl.disable(gl.CULL_FACE);
            else gl.enable(gl.CULL_FACE);
            gl.bindVertexArray(b.vao);
            gl.drawArraysInstanced(gl.TRIANGLES, 0, b.count, b.copies);
        }
        if (active) gl.uniform1f(this.lit.focusRadius, 0);
        gl.bindVertexArray(null);
    }

    target(width, height, samples) {
        const gl = this.gl;
        const fb = gl.createFramebuffer();
        gl.bindFramebuffer(gl.FRAMEBUFFER, fb);
        const storage = (format, attachment) => {
            const b = gl.createRenderbuffer();
            gl.bindRenderbuffer(gl.RENDERBUFFER, b);
            gl.renderbufferStorageMultisample(gl.RENDERBUFFER, samples, format, width, height);
            gl.framebufferRenderbuffer(gl.FRAMEBUFFER, attachment, gl.RENDERBUFFER, b);
            return b;
        };
        const color = storage(gl.RGBA8, gl.COLOR_ATTACHMENT0);
        const depth = storage(gl.DEPTH_COMPONENT24, gl.DEPTH_ATTACHMENT);
        if (gl.checkFramebufferStatus(gl.FRAMEBUFFER) !== gl.FRAMEBUFFER_COMPLETE) {
            throw Error('Could not create a drawing surface.');
        }
        return {fb, dispose() {
            gl.deleteFramebuffer(fb);
            gl.deleteRenderbuffer(color);
            gl.deleteRenderbuffer(depth);
        }};
    }

    draw(camera, time, preview = false, focusRadius = 0) {
        const gl = this.gl, program = this.lit;
        const width = gl.drawingBufferWidth, height = gl.drawingBufferHeight;
        if (this.width !== width || this.height !== height) {
            this.landscape?.dispose();
            this.front?.dispose();
            this.landscape = this.target(width, height, Math.min(4, gl.getParameter(gl.MAX_SAMPLES)));
            this.front = this.target(width, height, 0);
            this.width = width;
            this.height = height;
            this.cachedView = null;
        }
        // A slow host may request a lighter pass during camera gestures.
        // Draw that view directly into the single-sample target. The full
        // static cache remains valid if the camera returns to its old pose.
        const drawWidth = preview ? Math.max(1, Math.round(width * .5)) : width;
        const drawHeight = preview ? Math.max(1, Math.round(height * .5)) : height;
        gl.viewport(0, 0, drawWidth, drawHeight);
        gl.useProgram(program.id);
        gl.uniform1i(program.preview, +preview);
        gl.uniform3fv(program.center, camera.subarray(0, 3));
        gl.uniformMatrix3fv(program.camera, false, this.matrix(camera, 100));
        gl.uniform3fv(program.view, camera.subarray(9, 12));
        const both = gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT;
        if (preview) {
            gl.bindFramebuffer(gl.FRAMEBUFFER, this.front.fb);
            gl.clearColor(.63, .79, .82, 1);
            gl.clear(both);
            gl.uniform1f(program.time, 0);
            this.pass(0, 1 | 4 | 16 | 64, focusRadius);
        } else if (!this.cachedView || this.cachedRadius !== focusRadius || !camera.every((value,i) => this.cachedView[i] === value)) {
            gl.bindFramebuffer(gl.FRAMEBUFFER, this.landscape.fb);
            gl.clearColor(.63, .79, .82, 1);
            gl.clear(both);
            gl.uniform1f(program.time, 0);
            this.pass(0, 1 | 4 | 16, focusRadius);
            this.cachedView = camera.slice();
            this.cachedRadius = focusRadius;
        }
        // Resolve the cached color AND depth. Moving objects still obey
        // occlusion by all static faces, even when the camera is stationary.
        if (!preview) {
            gl.bindFramebuffer(gl.READ_FRAMEBUFFER, this.landscape.fb);
            gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, this.front.fb);
            gl.blitFramebuffer(0, 0, width, height, 0, 0, width, height, both, gl.NEAREST);
        }
        gl.uniform1f(program.time, time);
        this.pass(16, 4);
        this.pass(1, 4 | 16);
        gl.enable(gl.BLEND);
        gl.depthMask(false);
        this.pass(4, 0);
        gl.depthMask(true);
        gl.disable(gl.BLEND);
        gl.bindFramebuffer(gl.READ_FRAMEBUFFER, this.front.fb);
        gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, null);
        gl.blitFramebuffer(0, 0, drawWidth, drawHeight, 0, 0, width, height, gl.COLOR_BUFFER_BIT, preview ? gl.LINEAR : gl.NEAREST);
        gl.bindFramebuffer(gl.FRAMEBUFFER, null);
    }

    dispose() {
        const gl = this.gl;
        for (const b of this.batches) {
            gl.deleteVertexArray(b.vao);
            gl.deleteBuffer(b.vertices);
            gl.deleteBuffer(b.instances);
        }
        this.landscape?.dispose();
        this.front?.dispose();
        gl.deleteProgram(this.depth.id);
        gl.deleteProgram(this.lit.id);
        gl.deleteTexture(this.texture);
        gl.deleteFramebuffer(this.fbo);
    }
}
