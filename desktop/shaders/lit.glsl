uniform vec3 center;
uniform mat3 camera;
uniform float time;
out vec3 surface;
out vec3 face;
out vec3 pigment;
out vec3 local;
out vec3 lightPosition;
flat out int tag;

void deform();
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
