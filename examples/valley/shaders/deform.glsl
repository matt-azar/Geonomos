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
