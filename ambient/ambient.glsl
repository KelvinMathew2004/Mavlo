//!HOOK MAIN
//!BIND HOOKED
//!SAVE AMBIENT_SMALL
//!WIDTH 128
//!HEIGHT 64
//!DESC Ambient edges: sample the movie at low resolution

vec4 hook() {
    vec4 sum = vec4(0.0);
    for (int y = -1; y <= 1; ++y)
        for (int x = -1; x <= 1; ++x)
            sum += HOOKED_tex(HOOKED_pos + vec2(x,y) / vec2(384.0,192.0));
    return sum / 9.0;
}

//!HOOK MAIN
//!BIND AMBIENT_SMALL
//!SAVE AMBIENT_HORIZONTAL
//!WIDTH 128
//!HEIGHT 64
//!DESC Ambient glow: blur across 70 percent of the picture width

vec4 hook() {
    vec4 sum = vec4(0.0);
    float weight = 0.0;
    for (int x = -44; x <= 44; ++x) {
        float w = exp(-float(x*x) / 512.0);
        vec2 uv = AMBIENT_SMALL_pos + vec2(float(x) / 128.0, 0.0);
        sum += w * AMBIENT_SMALL_tex(clamp(uv, 0.0, 1.0));
        weight += w;
    }
    return sum / weight;
}

//!HOOK MAIN
//!BIND AMBIENT_HORIZONTAL
//!SAVE AMBIENT_BLUR
//!WIDTH 128
//!HEIGHT 64
//!DESC Ambient glow: diffuse the reflected edge vertically

vec4 hook() {
    vec4 sum = vec4(0.0);
    float weight = 0.0;
    for (int y = -20; y <= 20; ++y) {
        float w = exp(-float(y*y) / 98.0);
        vec2 uv = AMBIENT_HORIZONTAL_pos + vec2(0.0, float(y) / 64.0);
        uv.y = 1.0 - abs(1.0 - abs(uv.y));
        sum += w * AMBIENT_HORIZONTAL_tex(uv);
        weight += w;
    }
    return sum / weight;
}

//!HOOK MAIN
//!BIND HOOKED
//!BIND AMBIENT_BLUR
//!HEIGHT MAIN.w OUTPUT.h * OUTPUT.w /
//!DESC Ambient edges: keep the center intact and mirror the margins

vec4 hook() {
    vec2 uv = HOOKED_pos;
    float scale = HOOKED_size.x * target_size.y / target_size.x / HOOKED_size.y;
    uv.y = (uv.y - 0.5) * scale + 0.5;
    if (uv.y >= 0.0 && uv.y <= 1.0)
        return HOOKED_tex(uv);
    float distanceFromEdge = max(-uv.y, uv.y - 1.0);
    float fade = smoothstep(0.0, max(0.001, (scale - 1.0) * 0.5), distanceFromEdge);
    float reflected = min(distanceFromEdge * 0.48, 0.4);
    uv.y = uv.y < 0.0 ? reflected : 1.0 - reflected;
    vec3 color = AMBIENT_BLUR_tex(uv).rgb;
    return vec4(color * mix(0.76, 0.40, fade), 1.0);
}
