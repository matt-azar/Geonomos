void main() {
    vec3 world = mat3(axisX, axisY, axisZ) * vertex + origin;
    gl_Position = vec4(sunView * (world - sunCenter), 1.);
}
