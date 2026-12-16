uniform sampler2D atlas;
in vec2 local;
flat in vec4 box;
in vec4 tint;
out vec4 pixel;

void main() {
    if (box.x < 0.) {
        pixel = texture(atlas, local, -.48) * tint;
    } else if (box.x == 0.) {
        pixel = tint;
    } else {
        vec2 corner = abs(local) - box.xy + box.zz;
        float d = length(max(corner,vec2(0.))) + min(max(corner.x,corner.y),0.) - box.z;
        float spread = max(box.w, .55 * fwidth(d));
        pixel = tint * (1. - smoothstep(-spread, spread, d));
    }
}
