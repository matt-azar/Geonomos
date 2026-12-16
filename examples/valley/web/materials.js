// The reserve's material tags match models.zig. These shader functions
// belong to the example, while the renderer owns the lighting passes.
const valleyMaterials = {
    vertex: `
        void deform() {
            if (tag == 1 || tag == 3) {
                float breeze = sin(time * 1.55 + surface.z * .88 + surface.x * .47)
                             + .45 * sin(time * 2.9 - surface.z * 1.7 + surface.x * .21);
                surface.x += min(2.5, max(0., vertex.y)) * (tag == 1 ? .013 : .082) * breeze;
                if (tag == 3) face = vec3(0., 1., 0.);
            }
            if (tag == 2) {
                surface.y = 0.;
                face = vec3(0., 1., 0.);
            }
        }
    `,
    fragment: `
        float hash(vec2 p) {
            vec3 p3 = fract(p.xyx * .1031);
            p3 += dot(p3, p3.yzx + 33.33);
            return fract((p3.x + p3.y) * p3.z);
        }
        float noise(vec2 p) {
            vec2 i = floor(p);
            vec2 u = fract(p);
            u = u*u*(3.-2.*u);
            return mix(mix(hash(i), hash(i+vec2(1,0)), u.x),
                       mix(hash(i+vec2(0,1)), hash(i+1.), u.x), u.y);
        }
        vec3 water() {
            float depth = max(0., -local.y);
            float shadow = visibility(light.y);
            vec2 p = surface.xz;
            float flow = time * .64;
            vec2 q = p * vec2(2.6, 15.) - vec2(0., flow * 4.);
            q.y += 1.5 * sin(p.x * 4. + time * 1.5 + sin(p.y * 2.));
            float ripples = noise(q);
            float wave = sin(26.*depth + time * 2.6 + noise(p * 3.) * 3.);
            vec3 coast = vec3(.55, .86, .72);
            vec3 deep = vec3(.048, .57, .64);
            vec3 c = mix(coast, deep, smoothstep(0., .57, depth));
            c += (.071 * (ripples-.5) + .065 * noise(p*2. - vec2(0.,flow))) * vec3(.66,1.,1.);
            float spark = smoothstep(.835, .98, ripples);
            float froth = 1. - smoothstep(.012, .074, depth + .018 * wave - .025 * ripples);
            c = mix(c, vec3(.96,1.,.86), .75 * froth);
            c += .5 * spark + .15 * smoothstep(.93, 1., wave) * (1.-smoothstep(.04, .28, depth));
            return c * mix(vec3(.55,.76,.84), vec3(1.), shadow);
        }
        vec4 shade() {
            if (tag == 2) return vec4(water(), 1.);
            if (tag == 6) return vec4(pigment, .34);
            if (tag == 8) return vec4(pigment, .97);
            if (tag == 4 || tag == 5) {
                vec2 uv = abs(fract(surface.xz) - .5);
                float line = smoothstep(.438, .469, max(uv.x,uv.y));
                return vec4(mix(pigment, vec3(1.), line * .39), .41 + .56 * line);
            }
            vec3 n = gl_FrontFacing ? face : -face;
            vec3 base = pigment;
            if (tag == 3) n = vec3(0., 1., 0.);
            if (tag == 1) {
                n = normalize(n + vec3(0.,.14,0.));
                base *= mix(.85,1.14,smoothstep(.15,2.15,local.y));
            }
            if (tag == 7) {
                float shore = 1. - smoothstep(.08, .32, surface.y);
                float cliff = 1. - smoothstep(.65, .84, n.y);
                float grain = hash(floor(surface.xz * 22.));
                base *= .86 + .18 * noise(surface.xz*.48) + .09 * grain;
                base = mix(base, vec3(.87,.78,.54), shore);
                base = mix(base, vec3(.65,.62,.51), cliff);
                float border = min(min(surface.x,40.-surface.x),min(surface.z,32.-surface.z));
                if (border < .05 && border > -.05) base = vec3(1.,.92,.76);
            }
            vec3 c = diffuse(base, n);
            float distant = smoothstep(8., 38., -dot(view, surface-vec3(20.,1.,16.)));
            c = mix(c, vec3(.72,.88,.85), distant * .48);
            return vec4(c, 1.);
        }
    `,
};
