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
