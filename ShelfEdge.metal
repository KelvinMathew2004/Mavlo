#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

// Sample only the shelf. Transparent gaps reveal the unmodified backdrop.
[[ stitchable ]] half4 shelfEdge(float2 p, SwiftUI::Layer layer, float4 bounds, float width) {
    float distance = min(p.x - bounds.x, bounds.x + bounds.z - p.x);
    half4 center = layer.sample(p);
    if (distance >= width) return center;
    float visibility = smoothstep(1.0f, width, distance);
    float radius = 10.0f * (1.0f - visibility);
    half4 sum = center * 4.0h;
    for (int i = 0; i < 24; ++i) {
        float angle = float(i) * 2.39996323f;
        float2 offset = float2(cos(angle), sin(angle)) * radius * sqrt((float(i) + 0.5f) / 24.0f);
        sum += layer.sample(p + offset);
    }
    return sum / 28.0h;
}

// A soft radial wave turns each card into fine drifting grains in its own bounds.
static float dustHash(float2 p) {
    float3 v = fract(p.xyx * float3(0.1031f, 0.1030f, 0.0973f));
    v += dot(v, v.yzx + 33.33f);
    return fract((v.x + v.y) * v.z);
}

[[ stitchable ]] half4 cardDust(float2 p, SwiftUI::Layer layer, float4 bounds, float t) {
    float2 uv = (p - bounds.xy) / max(bounds.zw, float2(1));
    if (any(uv < 0) || any(uv > 1)) return half4(0);
    float2 radial = uv * 2 - 1;
    float front = length(radial) * 0.29f + 0.035f * sin(p.x * 0.12f + sin(p.y * 0.17f));
    float age = smoothstep(front, front + 0.53f, t);
    float2 drift = float2(radial.x * 13, radial.y * 10 - 10);
    float2 q = p - age * drift;
    float seed = dustHash(floor(q * 0.85f + 0.35f * sin(q.yx)));
    float2 scatter = float2(seed, dustHash(floor(q * 1.15f))) * 2 - 1;
    float alpha = 1 - smoothstep(seed * 0.77f, seed * 0.77f + 0.23f, age);
    return layer.sample(q - scatter * (11 * age)) * half(alpha);
}
