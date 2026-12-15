//!HOOK OUTPUT
//!BIND HOOKED
//!DESC Ambient glow edges

#define PAD_X PAD_X
#define PAD_Y PAD_Y
#define BRIGHTNESS BRIGHTNESS
#define SPREAD SPREAD

vec4 hook() {
vec2 pos = HOOKED_pos;
vec2 pad = vec2(PAD_X, PAD_Y);
vec2 scale = max(vec2(1.0) - 2.0 * pad, vec2(0.001));
vec2 uv = (pos - pad) / scale;

if (uv.x >= 0.0 && uv.x <= 1.0 && uv.y >= 0.0 && uv.y <= 1.0) {
    return HOOKED_tex(uv);
}

// Normalized distance [0, 1] from active picture edge to window border.
float dx = (PAD_X > 0.0005)
    ? ((pos.x < PAD_X) ? (PAD_X - pos.x) / PAD_X : max(0.0, pos.x - (1.0 - PAD_X)) / PAD_X)
    : 0.0;
float dy = (PAD_Y > 0.0005)
    ? ((pos.y < PAD_Y) ? (PAD_Y - pos.y) / PAD_Y : max(0.0, pos.y - (1.0 - PAD_Y)) / PAD_Y)
    : 0.0;
float dist = max(dx, dy);

// Mirror UVs from the adjacent movie edge into the frame.
vec2 m = uv;
if (m.x < 0.0) m.x = -m.x * 0.65;
else if (m.x > 1.0) m.x = 1.0 - (m.x - 1.0) * 0.65;
if (m.y < 0.0) m.y = -m.y * 0.65;
else if (m.y > 1.0) m.y = 1.0 - (m.y - 1.0) * 0.65;
m = clamp(m, vec2(0.02), vec2(0.98));

// Wide 32-tap Vogel-disk Gaussian blur scaled by spread and distance.
vec2 radius = vec2(0.065, 0.115) * (0.45 + 0.85 * dist) * max(0.25, SPREAD);
vec3 sum = vec3(0.0);
float totalW = 0.0;
const int TAPS = 32;
const float GOLDEN = 2.39996323;
for (int i = 0; i < TAPS; ++i) {
    float fi = (float(i) + 0.5) / float(TAPS);
    float r = sqrt(fi);
    float a = float(i) * GOLDEN;
    vec2 off = vec2(cos(a), sin(a)) * r * radius;
    vec2 s = clamp(m + off, vec2(0.01), vec2(0.99));
    float w = exp(-2.2 * fi);
    sum += HOOKED_tex(s).rgb * w;
    totalW += w;
}
vec3 glow = sum / max(totalW, 0.0001);

// Gentle saturation boost so cinema tones glow richly.
float luma = dot(glow, vec3(0.2126, 0.7152, 0.0722));
glow = mix(vec3(luma), glow, 1.18);

// Falloff reach controlled by SPREAD, overall intensity by BRIGHTNESS.
float reach = max(0.20, SPREAD * 0.95);
float fade = exp(-pow(dist / reach, 1.6) * 1.45);
vec3 col = max(glow, vec3(0.0)) * BRIGHTNESS * fade;

// Subtle dither to prevent 8-bit gradient banding.
float noise = fract(sin(dot(pos * HOOKED_size, vec2(12.9898, 78.233))) * 43758.5453) - 0.5;
col = clamp(col + noise / 255.0, 0.0, 1.0);
return vec4(col, 1.0);


}