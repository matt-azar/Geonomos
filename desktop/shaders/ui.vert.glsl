layout(location=0) in vec2 pos;
layout(location=1) in vec2 uv;
layout(location=2) in vec4 shape;
layout(location=3) in vec4 color;
uniform vec2 screen;
out vec2 local;
flat out vec4 box;
out vec4 tint;

void main() {
    gl_Position = vec4(pos / screen * vec2(2.,-2.) + vec2(-1.,1.), 0., 1.);
    local = uv;
    box = shape;
    tint = vec4(color.rgb * color.a, color.a);
}
