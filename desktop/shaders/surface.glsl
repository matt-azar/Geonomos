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
#ifdef NATIVE_MODEL
in vec2 uv;
uniform sampler2D albedo;
uniform bool hasAlbedo;
#endif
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

vec4 shade();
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
#ifdef NATIVE_MODEL
    if (hasAlbedo) pixel.rgb *= texture(albedo, uv).rgb;
#endif
}
