#include <metal_stdlib>
#include <metal_raytracing>
using namespace metal;
using namespace raytracing;

// Mirrors the float layout written by MetalRT.java
struct Uniforms {
    float4x4 invViewProj;
    float4x4 viewProj;
    float4x4 prevViewProj;
    float4 camOff;      // xyz camera in mesh space, w frame index
    float4 prevCamOff;  // xyz, w 1 = drop history
    float4 sunDir;      // xyz towards the sun or moon, w 1 = moon
    float4 sunColor;    // rgb, w has sky
    float4 skyColor;    // rgb, w sky strength
    float4 p0;          // bounces, samples, aoRadius, aoStrength
    float4 p1;          // giStrength, shadowMode, softness, shadowStrength
    float4 p2;          // reflections, reflStrength, pbr, bloomStrength
    float4 p3;          // bloomThreshold, exposure, saturation, tonemap
    float4 p4;          // debugView, emissiveStrength, temporal, shadowMapExtent
    float4 p5;          // waterReflections, contrast, vignette, eye in water
    float4 p6;          // world wrap x, world wrap z, seconds, shadowMapExtent
    float4 p7;          // waves, caustics, god rays, leaf translucency
    float4 p8;          // emissive bloom, wave height, shadow rays
    float4 p9;          // water grid: offset from camera, cells moved
    float4 p10;         // water step seconds, sea level ray height, impulse count
    float4 imp[12];     // swimmers: offset from camera, strength, radius
    float4x4 cleanViewProj;      // this frame without the anti-aliasing jitter
    float4x4 prevCleanViewProj;
    float4 info;                 // x 1 = drop anti-aliasing history, y wetness, z glass reflections, w water absorption
};

// Sky, weather and camera effects; mirrors MetalRT.fillCine
struct Cine {
    float4x4 invViewProj;   // camera at the origin
    float4x4 prevViewProj;
    float4 cam;      // x and z in blocks (wrapped every 8192), y altitude, w frame index
    float4 moved;    // since the last frame, w 1 = drop history
    float4 sun;      // direction, also below the horizon
    float4 moon;     // direction, share of the face that is lit
    float4 light;    // direction of whichever lights the world, w strength of cloud shadows
    float4 sky;      // on, haze, sun glow, exposure
    float4 cloud;    // on, cover, base altitude, thickness
    float4 quality;  // cloud steps, cloud light steps, -, last frame's depth is usable
    float4 wind;     // cloud drift x and z, rise, seconds
    float4 weather;  // rain, thunder, lightning
    float4 night;    // star brightness, cos and sin of the star angle, side of the moon that is lit
    float4 fog;      // on, density per block, falloff height, steps
    float4 haze;     // traced shafts, aerial density per block, distance where the world ends, eye in open air
    float4 lens;     // depth of field, focus distance, motion blur, colour fringe
    float4 film;     // grain, flare, highlights, sky lights the world
    float4 grade;    // on, temperature, tint, shadows
};

constant float MOONLIGHT = 0.0012, CLOUD_SHADOW_SPAN = 2048;
constexpr sampler lutSampler(filter::linear, address::clamp_to_edge);
constexpr sampler panorama(filter::linear, s_address::repeat, t_address::clamp_to_edge);

// scene light to linear screen light; each channel saturates on its own, so sunsets keep their colour
static float3 filmic(float3 c) { return 1 - exp(-c); }

// The eye adapts: twilight is thousands of times fainter than noon but must not look black.
static float exposure(constant Cine& k) {
    constexpr float at[7] = {-0.30, -0.20, -0.12, -0.05, 0.02, 0.15, 0.50}, stops[7] = {8.9, 8.8, 8.3, 6.6, 4.9, 3.9, 3.4};
    float s = stops[0];
    for (int i = 0; i < 6; i++) s = mix(s, stops[i + 1], saturate((k.sun.y - at[i]) / (at[i + 1] - at[i])));
    return exp2(s) * k.sky.w;
}

// sky maps: all directions, with more rows near the horizon where the colours are
static float2 skyUv(float3 d) {
    float e = asin(clamp(d.y, -1.0, 1.0)) / M_PI_2_F;
    return float2(atan2(d.z, d.x) / (2 * M_PI_F) + 0.5, 0.5 + 0.5 * sign(e) * sqrt(abs(e)));
}
static float3 skyDirection(float2 uv) {
    float v = uv.y * 2 - 1, e = sign(v) * v * v * M_PI_2_F, a = (uv.x - 0.5) * 2 * M_PI_F;
    return float3(cos(e) * cos(a), sin(e), cos(e) * sin(a));
}
static float3 cineDirection(constant Cine& k, float2 uv) {
    float4 p = k.invViewProj * float4(uv * 2 - 1, 0.5, 1);
    return normalize(p.xyz / p.w);
}

// share of the sunlight that clouds let through to a point given from the camera
static float cloudShade(constant Cine& k, texture2d<float, access::sample> shade, float3 rel) {
    if (k.light.w <= 0) return 1;
    float up = k.cloud.z - (rel.y + k.cam.y);
    if (up <= 0) return 1;
    float2 q = (rel.xz + k.light.xz / max(k.light.y, 0.15) * up) / CLOUD_SHADOW_SPAN;
    float inside = 1 - smoothstep(0.4, 0.5, max(abs(q.x), abs(q.y)));
    return mix(1.0, shade.sample(lutSampler, q + 0.5).r, k.light.w * inside);
}

struct Quad {
    uint albedo;  // rgba8
    uint props;   // roughness, metal, emission, flags (bit0 water, bits1-3 face)
};

struct Scene {
    instance_acceleration_structure accel;
    const device Quad* quads;
};

struct Hit {
    bool hit;
    float t;
    float3 n;
    float3 albedo;
    float rough, metal, emit;
    bool water, leaves, glass, ice;
};

constant float3 FACE_N[6] = {float3(0, -1, 0), float3(0, 1, 0), float3(0, 0, -1),
                             float3(0, 0, 1), float3(-1, 0, 0), float3(1, 0, 0)};

static Hit trace(Scene s, float3 o, float3 d, float maxT, bool skipWater, bool seeGlass = false, uint mask = 0xFF) {
    Hit h = {false, maxT, float3(0, 1, 0), float3(0), 1, 0, 0, false, false, false, false};
    intersector<triangle_data, instancing> it;
    it.assume_geometry_type(geometry_type::triangle);
    it.force_opacity(forced_opacity::opaque);
    float tmin = 0.001;
    for (int i = 0; i < 8; i++) {
        auto r = it.intersect(ray(o, d, tmin, maxT), s.accel, mask);
        if (r.type == intersection_type::none) return h;
        Quad q = s.quads[r.user_instance_id + r.primitive_id / 2];
        float4 m = unpack_unorm4x8_to_float(q.props);
        uint flags = q.props >> 24;
        bool water = (flags & 1) != 0;
        bool glass = (flags & 32) != 0;
        if ((water && skipWater) || (glass && !seeGlass)) {
            tmin = r.distance + 0.01;
            continue;
        }
        h.hit = true;
        h.t = r.distance;
        h.n = FACE_N[(flags >> 1) & 7];
        h.albedo = unpack_unorm4x8_to_float(q.albedo).rgb;
        h.rough = m.x;
        h.metal = m.y;
        h.emit = m.z;
        h.water = water;
        h.glass = glass;
        h.ice = (flags & 64) != 0;
        h.leaves = (flags & 16) != 0;
        return h;
    }
    return h;
}

static uint pcg(thread uint& s) {
    s = s * 747796405u + 2891336453u;
    uint w = ((s >> ((s >> 28u) + 4u)) ^ s) * 277803737u;
    return (w >> 22u) ^ w;
}
static float rnd(thread uint& s) { return float(pcg(s)) / 4294967296.0; }

static uint hash(uint x) {
    x = (x ^ (x >> 16)) * 0x7feb352du;
    x = (x ^ (x >> 15)) * 0x846ca68bu;
    return x ^ (x >> 16);
}

static float3 cosineDir(float3 n, float2 xi) {  // cosine-weighted: a uniform sphere point pushed along the normal
    float z = xi.x * 2 - 1, a = xi.y * 2 * M_PI_F, r = sqrt(max(0.0, 1 - z * z));
    return normalize(n + 0.999 * float3(r * cos(a), r * sin(a), z));
}

static float3 toDisplay(float3 c);

static float3 sky(constant Uniforms& u, constant Cine& k, texture2d<float, access::sample> map, float3 d) {
    if (k.film.w > 0.5) return toDisplay(map.sample(panorama, skyUv(d)).rgb) * u.skyColor.w;
    float up = saturate(d.y * 0.5 + 0.5);
    return u.skyColor.rgb * mix(0.35, 1.0, up) * u.skyColor.w;
}

static float3 shade(constant Uniforms& u, Scene s, float3 p, Hit h, float emitGain) {
    float3 c = h.albedo * h.emit * emitGain * u.p4.y;
    float ndl = dot(h.n, u.sunDir.xyz);
    if (u.sunColor.w > 0.5 && ndl > 0 && !trace(s, p + h.n * 0.01, u.sunDir.xyz, 256, true).hit)
        c += h.albedo * u.sunColor.rgb * ndl;
    return c;
}

// camera-relative world position of a depth texel
static float3 unproject(constant Uniforms& u, float2 uv, float depth) {
    float2 ndc = uv * 2 - 1;  // MetalRender stores the frame bottom-up, so no Y flip
    float4 w = u.invViewProj * float4(ndc, depth, 1);
    return w.xyz / w.w;
}

static bool isSky(float d) { return d <= 0.0 || d >= 1.0; }

// The rendered frame has textures, sky and entities; use it for anything a reflection ray finds that is on screen.
static bool onScreen(constant Uniforms& u, depth2d<float, access::read> depthTex, texture2d<float, access::read> color,
                     float4 point, thread float3& out) {
    float4 clip = u.viewProj * point;  // w = 0 in the point means a direction, i.e. the sky
    if (clip.w <= 0) return false;
    float2 uv = clip.xy / clip.w * 0.5 + 0.5;
    if (any(uv <= 0) || any(uv >= 1)) return false;
    float2 size = float2(depthTex.get_width(), depthTex.get_height());
    uint2 q = uint2(uv * size);
    float d = depthTex.read(q);
    if (point.w == 0) {
        if (!isSky(d)) return false;
    } else {
        if (isSky(d)) return false;
        float want = length(point.xyz);
        if (abs(length(unproject(u, (float2(q) + 0.5) / size, d)) - want) > 0.02 * want + 0.15) return false;
    }
    out = color.read(q).rgb;
    return true;
}

// Sun-aligned basis for the shadow map
static void sunBasis(float3 l, thread float3& x, thread float3& y) {
    x = normalize(cross(l, abs(l.y) > 0.99 ? float3(1, 0, 0) : float3(0, 1, 0)));
    y = cross(x, l);
}

static bool hitsEntity(primitive_acceleration_structure entities, float3 o, float3 d) {
    intersector<triangle_data> it;
    it.assume_geometry_type(geometry_type::triangle);
    it.force_opacity(forced_opacity::opaque);
    it.accept_any_intersection(true);
    return it.intersect(ray(o, d, 0.001, 96), entities).type != intersection_type::none;
}

// Value noise that repeats every 512 blocks, so the wrapped world position never seams. cells = lattice cells per 512.
static float vnoise(float2 p, int2 cells, float2 drift) {
    float2 q = p * float2(cells) / 512 + drift, f = fract(q);
    int2 i = int2(floor(q));
    float n[4];
    for (int k = 0; k < 4; k++) {
        int2 c = ((i + int2(k & 1, k >> 1)) % cells + cells) % cells;
        uint h = uint(c.x) * 374761393u + uint(c.y) * 668265263u + uint(cells.x) * 2246822519u;
        h = (h ^ (h >> 13)) * 1274126177u;
        n[k] = float((h ^ (h >> 16)) & 0xffffu) / 65535;
    }
    f = f * f * (3 - 2 * f);
    return mix(mix(n[0], n[1], f.x), mix(n[2], n[3], f.x), f.y);
}

// Layers of stretched noise drifting across each other and bent by a slow warp, so no crest repeats in a row.
// Returns about -0.65 to 1.4 blocks; crash is 0..1 where the two big opposing swells pile up. Layers too small
// to see at `dist` fade out instead of shimmering into a grid.
static float waveHeight(float2 p, float t, float dist, int layers, thread float& crash) {
    constexpr int2 cells[5] = {int2(44, 23), int2(27, 49), int2(101, 79), int2(167, 211), int2(389, 331)};
    constexpr float A[5] = {0.36, 0.28, 0.13, 0.06, 0.025};
    constexpr float2 speed[5] = {float2(1.3, 0.5), float2(-0.6, -1.2), float2(-1.4, 0.9), float2(0.8, 1.5),
                                 float2(-1.1, -0.7)};
    p += (float2(vnoise(p, int2(19, 23), t * float2(0.02, 0.01)), vnoise(p, int2(29, 17), t * float2(-0.01, 0.02)))
          - 0.5) * 11;
    float h = 0;
    float big[2] = {0, 0};
    for (int i = 0; i < layers; i++) {
        float w = saturate(512.0 / max(cells[i].x, cells[i].y) / max(dist * 0.012, 0.01) - 0.6);
        if (w <= 0) continue;
        float v = smoothstep(0.18, 0.82, vnoise(p, cells[i], -speed[i] * t * float2(cells[i]) / 512));
        if (i < 2) big[i] = v;
        h += w * A[i] * (2 * v * v - 0.75);  // sharp crests, wide heavy troughs
    }
    crash = smoothstep(0.55, 0.95, big[0]) * smoothstep(0.55, 0.95, big[1]);
    return h + 0.3 * crash;
}

constant float CELL = 0.375;  // blocks per water simulation cell; 512 cells

// simulated surface: x height, y how hard waves pile up (foam). rel is horizontal, from the camera.
static float2 waveAt(texture2d<float, access::sample> field, constant Uniforms& u, float2 rel) {
    constexpr sampler sm(filter::linear, address::clamp_to_edge);
    return field.sample(sm, (rel - u.p9.xy) / (512 * CELL)).rg;
}

static float3 waveNormal(texture2d<float, access::sample> field, constant Uniforms& u, float2 rel, float dist, float strength) {
    float h = waveAt(field, u, rel).x;
    float2 grad = float2(waveAt(field, u, rel + float2(CELL, 0)).x - h, waveAt(field, u, rel + float2(0, CELL)).x - h) / CELL;
    if (dist < 32) {  // wind ripples too fine for the grid
        float2 w = rel + u.camOff.xz + u.p6.xy;
        float2 r = float2(vnoise(w, int2(389, 331), float2(u.p6.z * 0.9, u.p6.z * 0.5)),
                          vnoise(w.yx, int2(331, 389), float2(-u.p6.z * 0.6, u.p6.z))) - 0.5;
        grad += r * 0.2 * (1 - dist / 32);
    }
    grad *= strength * saturate(1 - dist / 96);
    return normalize(float3(-grad.x, 1, -grad.y));
}

// Wave equation on a grid that follows the camera: waves travel, reflect off shores and are pushed by wind,
// swimmers and boats. One step per frame.
kernel void waveKernel(constant Uniforms& u [[buffer(0)]], instance_acceleration_structure accel [[buffer(1)]],
                       const device Quad* quads [[buffer(3)]],
                       texture2d<float, access::read> prev [[texture(0)]],   // height, velocity, wet, valid
                       texture2d<float, access::write> next [[texture(1)]],
                       texture2d<float, access::write> field [[texture(2)]],
                       uint2 id [[thread_position_in_grid]]) {
    Scene sc = {accel, quads};
    int2 p = int2(id) + int2(u.p9.zw);  // the grid moved by whole cells since the last step
    bool inside = all(p >= 0) && all(p < 512) && u.prevCamOff.w < 0.5;
    float4 s = inside ? prev.read(uint2(p)) : float4(0);
    float2 rel = u.p9.xy + (float2(id) + 0.5) * CELL;
    float2 world = rel + u.camOff.xz + u.p6.xy;
    float wet = s.z;
    if (s.w < 0.5 || (id.y + uint(u.camOff.w)) % 32 == 0) {  // is there water at sea level here?
        Hit h = trace(sc, float3(rel.x + u.camOff.x, u.p10.y, rel.y + u.camOff.z), float3(0, -1, 0), 0.8, false);
        wet = !h.hit || h.water ? 1 : 0;
    }
    float height = 0, vel = 0, dt = u.p10.x;
    if (wet > 0.5) {
        height = s.x;
        float sum = 0;
        for (int k = 0; k < 4; k++) {
            int2 q = clamp(p + int2(k < 2 ? k * 2 - 1 : 0, k < 2 ? 0 : k * 2 - 5), 0, 511);
            float4 n = inside ? prev.read(uint2(q)) : float4(0);
            sum += n.z > 0.5 ? n.x : height;  // a shore mirrors the wave back
        }
        float t = u.p6.z;
        float wind = vnoise(world, int2(229, 211), float2(t * 1.1, t * 0.4)) - vnoise(world, int2(173, 193), float2(-t * 0.5, -t * 0.9));
        vel = s.y + (16 * (sum - 4 * height) / (CELL * CELL) + wind * 2.2) * dt;
        for (int i = 0; i < int(u.p10.z); i++) {
            float4 m = u.imp[i];
            vel -= m.z * exp(-length_squared(rel - m.xy) / (m.w * m.w)) * 60 * dt;
        }
        vel *= exp(-0.5 * dt);
        height = mix(height, sum / 4, 0.03) + vel * dt;
        int edge = min(min(int(id.x), 511 - int(id.x)), min(int(id.y), 511 - int(id.y)));
        float fade = saturate(edge / 32.0);  // the border soaks waves up instead of mirroring them
        height = clamp(height * fade * exp(-0.1 * dt), -0.6, 0.6);
        vel *= fade;
    }
    next.write(float4(height, vel, wet, 1), id);
    float crash = 0;
    float swell = waveHeight(world, u.p6.z, 0, 2, crash) * 0.5;  // long ocean swell under the simulated waves
    field.write(float4(swell + height, saturate(crash * 0.5 + max(height - 0.4, 0.0) * 3), 0, 0), id);
}

// Bright web of focused light on whatever lies under water: the borders between drifting cells, about a block wide.
static float caustic(float2 p, float t) {
    p += (vnoise(p, int2(211, 197), float2(t * 0.3, -t * 0.2)) - 0.5) * 0.9;
    float2 q = p * (640.0 / 512), f = fract(q);
    int2 i = int2(floor(q));
    float f1 = 8, f2 = 8;  // squared distances to the two nearest cell centres
    for (int y = -1; y <= 1; y++)
        for (int x = -1; x <= 1; x++) {
            int2 c = ((i + int2(x, y)) % 640 + 640) % 640;
            uint h = uint(c.x) * 374761393u + uint(c.y) * 668265263u;
            h = (h ^ (h >> 13)) * 1274126177u;
            float2 r = float2(h >> 16, h & 0xffffu) / 65535;
            float2 centre = float2(x, y) + 0.5 + 0.38 * sin(t * (0.7 + r) + r.yx * 6.2831);
            float d = length_squared(centre - f);
            if (d < f1) {
                f2 = f1;
                f1 = d;
            } else {
                f2 = min(f2, d);
            }
        }
    return pow(saturate(1 - (sqrt(f2) - sqrt(f1)) * 1.6), 4.0) * 0.8;
}

static float3 finite(float3 v) { return select(v, float3(0), isnan(v) || isinf(v)); }

kernel void shadowMapKernel(constant Uniforms& u [[buffer(0)]], instance_acceleration_structure accel [[buffer(1)]],
                            const device Quad* quads [[buffer(3)]],
                            texture2d<float, access::write> map [[texture(0)]],
                            uint2 id [[thread_position_in_grid]]) {
    Scene s = {accel, quads};
    float3 x, y;
    sunBasis(u.sunDir.xyz, x, y);
    float2 q = ((float2(id) + 0.5) / float2(map.get_width(), map.get_height()) * 2 - 1) * u.p6.w;
    float3 o = u.camOff.xyz + x * q.x + y * q.y + u.sunDir.xyz * 256;
    map.write(float4(trace(s, o, -u.sunDir.xyz, 512, true).t), id);
}

static float shadowFromMap(constant Uniforms& u, texture2d<float, access::read> map, float3 rel, float ndl) {
    float3 x, y;
    sunBasis(u.sunDir.xyz, x, y);
    float2 uv = float2(dot(rel, x), dot(rel, y)) / u.p6.w * 0.5 + 0.5;
    if (any(uv < 0) || any(uv > 1)) return 1;
    float dist = 256 - dot(rel, u.sunDir.xyz);
    float size = map.get_width(), lit = 0;
    // grazing surfaces need more bias, or they shadow themselves
    float bias = 0.05 + (2 * u.p6.w / size) * (1 + min(u.p1.z, 6.0) * 0.5) * 1.5 / max(ndl, 0.2);
    for (int i = -1; i <= 1; i++)
        for (int j = -1; j <= 1; j++) {
            float2 t = uv * size + float2(i, j) * (0.5 + min(u.p1.z, 6.0) * 0.5);
            lit += map.read(uint2(clamp(t, 0.0, size - 1))).r > dist - bias ? 1.0 : 0.0;
        }
    return lit / 9;
}

struct Surface {
    Hit surf;
    float3 p, n, v;
    float dist, eps, rough, metal;
    float3 albedo;
    bool foliage;
};

// true for sky, and past the distance where the composite has faded every effect out
static bool skipPixel(constant Uniforms& u, Scene s, float2 uv, float d) {
    if (isSky(d)) return true;
    if (length(unproject(u, uv, d)) <= 0.95 * u.p4.w) return false;
    // water writes no depth: the floor being out of range says nothing about the surface above it
    float3 look = normalize(unproject(u, uv, d));
    Hit top = {};
    if (u.p5.x > 0.5 && u.p2.x > 0.5 && u.p5.w < 0.5 && look.y < 0)
        top = trace(s, u.camOff.xyz, look, 0.95 * u.p4.w, false);
    return !(top.hit && top.water);
}

static Surface surfaceAt(constant Uniforms& u, Scene s, depth2d<float, access::read> depthTex, int2 c, float d) {
    float2 dsize = float2(depthTex.get_width(), depthTex.get_height());
    float2 px = 1 / dsize;
    float2 cuv = (float2(c) + 0.5) * px;
    float3 rel = unproject(u, cuv, d);

    // normal from the closer neighbour on each axis, so edges stay sharp
    float3 a = unproject(u, cuv + float2(px.x, 0), depthTex.read(uint2(min(c.x + 1, int(dsize.x) - 1), c.y))) - rel;
    float3 b = rel - unproject(u, cuv - float2(px.x, 0), depthTex.read(uint2(max(c.x - 1, 0), c.y)));
    float3 e = unproject(u, cuv + float2(0, px.y), depthTex.read(uint2(c.x, min(c.y + 1, int(dsize.y) - 1)))) - rel;
    float3 f = rel - unproject(u, cuv - float2(0, px.y), depthTex.read(uint2(c.x, max(c.y - 1, 0))));
    float3 dx = length_squared(a) < length_squared(b) ? a : b;
    float3 dy = length_squared(e) < length_squared(f) ? e : f;
    float3 n = cross(dx, dy);
    float dist = length(rel);
    float3 v = rel / dist;
    // flat depth neighbours give a zero cross product; a NaN here gets smeared into black streaks by the filters
    n = length_squared(n) > 1e-20 ? normalize(n) : -v;
    if (dot(n, v) > 0) n = -n;

    float3 p = rel + u.camOff.xyz;
    float eps = 0.01 + dist * 0.0005;
    // Snap to the exact block face with a ray from the eye: normals guessed from depth are wrong on outlines,
    // edges and far blocks, and crawl as you move.
    float slack = 0.01 * dist + 0.08;
    // water and ice don't write depth, so this ray also finds a surface in front of what the depth buffer saw
    bool seeWater = u.p5.x > 0.5 && u.p2.x > 0.5 && u.p5.w < 0.5;
    Hit surf = trace(s, u.camOff.xyz, v, dist + slack, !seeWater);
    if (surf.hit && (surf.water || surf.ice) && surf.t < dist - 0.05) {
        dist = surf.t;
        p = u.camOff.xyz + v * dist;
        n = dot(surf.n, v) > 0 ? -surf.n : surf.n;
    } else if (surf.hit && abs(surf.t - dist) < slack) {
        p = u.camOff.xyz + v * surf.t;
        n = dot(surf.n, v) > 0 ? -surf.n : surf.n;
    } else {  // not in the traced scene at that depth (entities, cut-out leaves)
        surf = trace(s, p + n * (eps + 0.05), -n, eps + 0.2, false);
        if (surf.hit && dot(surf.n, n) > 0.4) {
            p += n * (eps + 0.05 - surf.t);
            n = surf.n;
        }
    }
    float rough = surf.hit ? surf.rough : 1;
    float metal = surf.hit ? surf.metal : 0;
    float3 albedo = surf.hit ? surf.albedo : float3(0.5);
    // plants, leaves and entities: per-pixel normals there are noise, so light them evenly
    bool foliage = !surf.hit || surf.leaves;
    if (foliage) n = float3(0, 1, 0);
    // rain: a film of water smooths what faces the open sky, standing in puddles here and there
    if (u.info.y > 0 && surf.hit && !foliage && !surf.water && metal < 0.5 && n.y > 0.7 && dist < 64) {
        float2 at = p.xz + u.p6.xy;
        float puddle = smoothstep(0.42, 0.62, vnoise(at, int2(97, 103), 0) * 0.65 + vnoise(at, int2(331, 307), 0) * 0.35);
        if (!trace(s, p + n * 0.02, float3(0, 1, 0), 48, true).hit) rough = mix(rough, mix(0.42, 0.06, puddle), u.info.y);
    }
    return {surf, p, n, v, dist, eps, rough, metal, albedo, foliage};
}

kernel void traceKernel(constant Uniforms& u [[buffer(0)]], instance_acceleration_structure accel [[buffer(1)]],
                        const device Quad* quads [[buffer(3)]],
                        depth2d<float, access::read> depthTex [[texture(0)]],
                        texture2d<float, access::read> smap [[texture(1)]],
                        texture2d<float, access::write> outLight [[texture(2)]],  // gi rgb, ao
                        texture2d<float, access::write> outRefl [[texture(3)]],   // refl rgb, sun visibility
                        texture2d<float, access::write> outGeom [[texture(4)]],   // normal, distance
                        texture2d<float, access::write> outMat [[texture(5)]],    // albedo, reflectivity
                        texture2d<float, access::read> color [[texture(6)]],
                        texture2d<float, access::sample> field [[texture(7)]],
                        primitive_acceleration_structure entities [[buffer(4)]],
                        constant Cine& cine [[buffer(8)]], texture2d<float, access::sample> skyMap [[texture(8)]],
                        uint2 id [[thread_position_in_grid]]) {
    Scene s = {accel, quads};
    float2 size = float2(outLight.get_width(), outLight.get_height());
    float2 dsize = float2(depthTex.get_width(), depthTex.get_height());
    float2 uv = (float2(id) + 0.5) / size;
    int2 c = int2(uv * dsize);
    float d = depthTex.read(uint2(c));
    if (skipPixel(u, s, uv, d)) {
        outLight.write(float4(0, 0, 0, 1), id);
        outRefl.write(float4(0, 0, 0, 1), id);
        outGeom.write(float4(0, 0, 0, -1), id);
        outMat.write(float4(0, 0, 0, 1), id);
        return;
    }
    Surface at = surfaceAt(u, s, depthTex, c, d);
    Hit surf = at.surf;
    float3 p = at.p, n = at.n, v = at.v, albedo = at.albedo;
    float dist = at.dist, eps = at.eps, rough = at.rough, metal = at.metal;
    bool foliage = at.foliage;
    bool distant = dist > 256;  // far terrain: sun shadows only, bounce rays would not be seen
    float3 o = p + n * eps;

    // pixel and frame are hashed, so neighbours and successive frames draw unrelated numbers
    uint seed = hash(id.x + hash(id.y + hash(uint(u.camOff.w))));
    // R2 low-discrepancy sequence, shifted per pixel: samples of this and later frames fill the hemisphere evenly
    uint pixel = hash(id.x + hash(id.y));
    float2 shift = float2(pixel & 0xffff, pixel >> 16) / 65536.0;
    int samples = int(u.p0.y), bounces = int(u.p0.x);
    float3 gi = 0;
    float ao = 0;
    bool unlit = foliage || distant || (bounces == 0 && u.p0.w <= 0);  // nothing asked for: no rays
    for (int i = 0; i < (unlit ? 0 : samples); i++) {
        float index = float(uint(u.camOff.w) % 4096 * uint(samples) + uint(i));
        float3 ro = o, rd = cosineDir(n, fract(shift + index * float2(0.7548776662, 0.5698402909))), tp = 1;
        for (int k = 0; k < max(bounces, 1); k++) {
            Hit h = trace(s, ro, rd, 32, true);
            if (k == 0) ao += h.hit ? saturate(1 - h.t / u.p0.z) : 0;
            if (bounces == 0) break;
            if (!h.hit) {
                gi += tp * sky(u, cine, skyMap, rd);
                break;
            }
            float3 hp = ro + rd * h.t;
            gi += min(tp * shade(u, s, hp, h, 4.0), float3(3));  // a tiny bright source must not leave fireflies
            tp *= h.albedo;
            if (max3(tp.x, tp.y, tp.z) < 0.04) break;  // further bounces would add nothing visible
            ro = hp + h.n * 0.01;
            rd = cosineDir(h.n, float2(rnd(seed), rnd(seed)));
        }
    }
    gi /= samples;
    ao = 1 - ao / samples * u.p0.w;
    if ((foliage || distant) && bounces > 0) gi = sky(u, cine, skyMap, n);  // what open ground gets, so plants don't look darker

    float sun = 1;
    int mode = int(u.p1.y);
    if (mode != 0 && u.sunColor.w > 0.5) {
        float3 sd = u.sunDir.xyz;
        float3 from = foliage ? p + sd * 0.9 : o;  // foliage skips its own block
        if (!foliage && dot(n, sd) <= 0) sun = 0;
        else if (mode == 1) sun = shadowFromMap(u, smap, from - u.camOff.xyz, max(dot(n, sd), 0.2));
        else {
            // several rays across the sun's disc: all blocked is umbra, some blocked is penumbra
            float3 side, up;
            sunBasis(sd, side, up);
            // p1.z 1 is the real sun: a disc 0.265 degrees in radius
            float spread = foliage ? 0 : u.p1.z * 0.00463, spin = rnd(seed) * 6.2831853;
            int count = distant || spread == 0 ? 1 : int(u.p8.z);
            float lit = 0;
            for (int i = 0; i < count; i++) {
                int k = (i * (count / 2 + 1)) % count;  // consecutive rays land far apart
                float radius = spread * sqrt((k + rnd(seed)) / count), turn = spin + k * 2.399963;
                float3 d = normalize(sd + (side * cos(turn) + up * sin(turn)) * radius);
                Hit block = trace(s, from, d, distant ? 768 : 256, true);
                // leaves close above only dim foliage: full shadow speckles, none leaves the lower blocks lit
                float v = !block.hit ? 1 : foliage && block.leaves ? mix(0.35, 0.75, saturate(block.t / 12)) : 0;
                // from the surface itself, so feet stay attached to their shadow
                if (v > 0 && hitsEntity(entities, p + n * eps + d * (surf.hit ? 0.0 : 0.15), d)) v = 0;
                lit += v;
                if (i == 1 && count > 2 && (lit == 0 || lit == 2)) {  // fully lit or fully dark: not an edge, stop early
                    count = 2;
                    break;
                }
            }
            sun = lit / count;
        }
        // the shadow map only knows blocks
        if (mode == 1 && sun > 0 && hitsEntity(entities, p + n * eps + sd * (surf.hit ? 0.0 : 0.15), sd)) sun = 0;
    }

    if (surf.hit && surf.emit > 0) {  // light sources are not shaded
        sun = 1;
        ao = 1;
        gi = 0;
    }

    bool water = surf.hit && surf.water && u.p5.x > 0.5 && u.p5.w < 0.5;
    // roughness for the composite; 1 means no reflection
    bool shiny = u.p2.x > 0.5 && (water || (!surf.water && u.p2.z > 0.5 && !foliage));

    if (surf.hit && surf.leaves && sun > 0 && u.sunColor.w > 0.5)  // sunlight shining through leaves
        gi += u.sunColor.rgb * sun * pow(saturate(dot(v, u.sunDir.xyz)), 3.0) * 0.6 * u.p7.w;  // tinted by the leaf texture

    outLight.write(float4(finite(gi), ao), id);
    outRefl.write(float4(0, 0, 0, sun), id);
    // the normal's length tags the material: 1.25 ice, 2 water, 3 metal, 4 glowing
    float tag = water ? 2 : surf.hit && surf.emit > 0 ? 4 : surf.hit && metal > 0.5 && u.p2.x > 0.5 && u.p2.z > 0.5 ? 3 : surf.hit && surf.ice ? 1.25 : 1;
    outGeom.write(float4(n * tag, dist), id);
    outMat.write(float4(albedo, shiny ? rough : 1.0), id);
}

// the game's picture is gamma encoded; reflectance and filtering are only right on linear light
static float3 toLinear(float3 c) { return pow(max(c, 0.0), float3(2.2)); }
static float3 toDisplay(float3 c) { return pow(max(c, 0.0), float3(1 / 2.2)); }

static float luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

// roughness above this has no visible mirror image: reflections fade out towards it
static float reflFade(float rough) { return 1 - smoothstep(0.7, 0.85, rough); }

// GGX visible-normal sampling (spherical caps): a random microfacet normal as seen from v
static float3 ggxNormal(float3 n, float3 v, float alpha, float2 xi) {
    float3 t = normalize(cross(n, abs(n.y) < 0.99 ? float3(0, 1, 0) : float3(1, 0, 0))), b = cross(n, t);
    float3 ve = normalize(float3(alpha * dot(v, t), alpha * dot(v, b), max(dot(v, n), 1e-4)));
    float phi = xi.x * 2 * M_PI_F, z = (1 - xi.y) * (1 + ve.z) - ve.z, r = sqrt(saturate(1 - z * z));
    float3 h = float3(r * cos(phi), r * sin(phi), z) + ve;
    return normalize(t * (alpha * h.x) + b * (alpha * h.y) + n * max(h.z, 0.0));
}

// How much of the surroundings a surface returns, Fresnel and roughness included (Karis' fit to the GGX integral).
static float3 envBRDF(float3 f0, float rough, float nv) {
    float4 r = rough * float4(-1, -0.0275, -0.572, 0.022) + float4(1, 0.0425, 1.04, -0.04);
    float a004 = min(r.x * r.x, exp2(-9.28 * nv)) * r.x + r.y;
    float2 ab = float2(-1.04, 1.04) * a004 + r.zw;
    return f0 * ab.x + ab.y;
}

// linear light arriving at o from direction rd
static float3 reflected(constant Uniforms& u, Scene s, depth2d<float, access::read> depthTex,
                        texture2d<float, access::read> color, constant Cine& k,
                        texture2d<float, access::sample> skyMap, float3 o, float3 rd) {
    Hit h = trace(s, o, rd, 128, true);
    float3 col;
    float3 ro = o - u.camOff.xyz;
    if (h.hit) {
        if (onScreen(u, depthTex, color, float4(ro + rd * h.t, 1), col)) {
            col = toLinear(col);
        } else {
            float3 hp = o + rd * h.t;
            // sky light only where the hit point can see out, or caves reflect as if outdoors
            bool open = u.sunColor.w > 0.5 && !trace(s, hp + h.n * 0.01, normalize(h.n + float3(0, 1.5, 0)), 24, true).hit;
            float3 above = k.sky.x > 0.5 ? toDisplay(skyMap.sample(panorama, float2(0.5, 0.97)).rgb) : u.skyColor.rgb;
            col = toLinear(shade(u, s, hp, h, 0.0) + h.albedo * (open ? above * 0.5 + 0.08 : float3(0.06)));
        }
        // the screen caps a light source at white: its reflection needs what it really emits
        if (h.emit > 0) col = max(col, toLinear(h.albedo) * h.emit * 4 * u.p4.y);
    } else {
        if (onScreen(u, depthTex, color, float4(rd, 0), col)) col = toLinear(col);
        else col = k.sky.x > 0.5 ? skyMap.sample(panorama, skyUv(rd)).rgb : toLinear(u.skyColor.rgb);
    }
    return col;
}

// glass is marked in the geometry buffer by a longer normal
static float roughOf(float3 g) { float l = length(g); return l > 2.5 ? l - 3 : l - 1; }

// One GGX ray per pixel, at twice the lighting resolution. Writes the light seen, without Fresnel.
kernel void reflectKernel(constant Uniforms& u [[buffer(0)]], instance_acceleration_structure accel [[buffer(1)]],
                          const device Quad* quads [[buffer(3)]],
                          depth2d<float, access::read> depthTex [[texture(0)]],
                          texture2d<float, access::read> color [[texture(1)]],
                          texture2d<float, access::sample> field [[texture(2)]],
                          texture2d<float, access::write> outSpec [[texture(3)]],
                          texture2d<float, access::write> outGeom [[texture(4)]],  // normal * (1 + roughness), distance
                          constant Cine& cine [[buffer(8)]], texture2d<float, access::sample> skyMap [[texture(5)]],
                          uint2 id [[thread_position_in_grid]]) {
    Scene s = {accel, quads};
    float2 dsize = float2(depthTex.get_width(), depthTex.get_height());
    float2 uv = (float2(id) + 0.5) / float2(outSpec.get_width(), outSpec.get_height());
    int2 c = int2(uv * dsize);
    float d = depthTex.read(uint2(c));
    outSpec.write(float4(0), id);
    outGeom.write(float4(0, 0, 0, -1), id);
    if (u.p2.x < 0.5) return;
    // glass in front of what the depth buffer holds: a clean mirror over whatever shows through
    if (u.p2.z > 0.5 && u.info.z > 0.5) {
        float3 look = normalize(unproject(u, uv, 0.5));
        float far = isSky(d) ? 64.0 : min(length(unproject(u, uv, d)) + 0.02, 64.0);
        // Only sections holding glass (mask 2) can answer. Most rays miss them all and are done; one that finds
        // glass looks again at everything, since water or a block in front wins.
        Hit pane = trace(s, u.camOff.xyz, look, far, false, true, 2);
        if (pane.hit && pane.glass) pane = trace(s, u.camOff.xyz, look, far, false, true);
        if (pane.hit && pane.glass) {
            float3 gn = dot(pane.n, look) > 0 ? -pane.n : pane.n;
            float3 gp = u.camOff.xyz + look * pane.t + gn * 0.01;
            outSpec.write(float4(min(finite(reflected(u, s, depthTex, color, cine, skyMap, gp, reflect(look, gn))), float3(8)), 1), id);
            outGeom.write(float4(gn * 3.02, pane.t), id);
            return;
        }
    }
    if (skipPixel(u, s, uv, d)) return;
    Surface at = surfaceAt(u, s, depthTex, c, d);
    bool water = at.surf.hit && at.surf.water;
    bool waterOn = water && u.p5.x > 0.5 && u.p5.w < 0.5;
    if (!waterOn && (water || u.p2.z < 0.5 || at.foliage || !at.surf.hit || reflFade(at.rough) <= 0)) return;

    float3 n = at.n, v = at.v;
    // far ripples are smaller than a traced pixel: flatten them, or the mirrored shore breaks into squares
    if (water && n.y > 0.9) n = waveNormal(field, u, at.p.xz - u.camOff.xz, at.dist, u.p7.x * saturate(1 - at.dist / 80));
    uint seed = hash(id.x + hash(id.y + hash(uint(u.camOff.w))));
    // the sampling tail is trimmed: its rare wild directions only show up as sparkles
    float2 xi = float2(rnd(seed), rnd(seed) * 0.9);
    float3 rd = reflect(v, ggxNormal(n, -v, max(at.rough * at.rough, 0.001), xi));
    if (dot(rd, at.n) <= 0.001) rd = reflect(v, at.n);
    if (water && at.n.y > 0.9) rd.y = abs(rd.y);

    float3 o = at.p + at.n * at.eps;
    float3 col = reflected(u, s, depthTex, color, cine, skyMap, o, rd);
    outSpec.write(float4(min(finite(col), float3(8)), 1), id);
    outGeom.write(float4(n * (1 + at.rough), at.dist), id);
}

// Reflection history: kept apart from diffuse light, trusted by roughness, and held near what rays see now.
kernel void reflectTemporalKernel(constant Uniforms& u [[buffer(0)]],
                                  texture2d<float, access::read> spec [[texture(0)]],
                                  texture2d<float, access::read> geom [[texture(1)]],
                                  texture2d<float, access::read> hSpec [[texture(2)]],  // rgb, frames
                                  texture2d<float, access::read> hGeom [[texture(3)]],
                                  texture2d<float, access::write> out [[texture(4)]],
                                  uint2 id [[thread_position_in_grid]]) {
    float4 here = spec.read(id), g = geom.read(id);
    float3 result = here.rgb;
    float count = 1;
    int2 size = int2(spec.get_width(), spec.get_height());
    if (g.w >= 0 && u.prevCamOff.w < 0.5 && u.p4.z > 0) {
        float rough = roughOf(g.xyz);
        float3 n = normalize(g.xyz);
        // shortcut: reprojects the surface, not the mirrored image; the clamp below bounds the ghosting
        float3 p = normalize(unproject(u, (float2(id) + 0.5) / float2(size), 0.5)) * g.w + u.camOff.xyz;
        float3 prel = p - u.prevCamOff.xyz;
        float4 clip = u.prevViewProj * float4(prel, 1);
        float2 uv = clip.xy / clip.w * 0.5 + 0.5;
        if (clip.w > 0 && all(uv > 0) && all(uv < 1)) {
            float2 at = uv * float2(size) - 0.5, f = fract(at);
            float expected = length(prel), ws = 0;
            float4 old = 0;
            for (int i = 0; i < 4; i++) {
                int2 c = int2(i & 1, i >> 1);
                uint2 q = uint2(clamp(int2(floor(at)) + c, int2(0), size - 1));
                float4 pg = hGeom.read(q);
                if (pg.w < 0 || abs(length(pg.xyz) - length(g.xyz)) > 0.1 || dot(normalize(pg.xyz), n) < 0.85 ||
                    abs(pg.w - expected) > 0.03 * expected + 0.1) continue;
                float w = (c.x ? f.x : 1 - f.x) * (c.y ? f.y : 1 - f.y) + 1e-4;
                old += hSpec.read(q) * w;
                ws += w;
            }
            if (ws > 0.01) {
                old /= ws;
                float3 mean = 0, square = 0;
                for (int y = -1; y <= 1; y++)
                    for (int x = -1; x <= 1; x++) {
                        float3 a = spec.read(uint2(clamp(int2(id) + int2(x, y), int2(0), size - 1))).rgb;
                        mean += a;
                        square += a * a;
                    }
                mean /= 9;
                float3 extent = sqrt(max(square / 9 - mean * mean, 0.0)) * mix(1.0, 3.0, saturate(rough * 2)) + 0.02;
                float3 held = clamp(old.rgb, mean - extent, mean + extent);
                // mirrors need little history and ghost with it; rough surfaces need a lot
                count = min(old.a + 1, mix(4.0, 32.0, saturate(rough * 2.5)));
                result = mix(held, here.rgb, 1 / count);
            }
        }
    }
    out.write(float4(result, count), id);
}

// Spatial filter whose reach grows with roughness; mirrors pass through untouched.
kernel void reflectBlurKernel(constant Uniforms& u [[buffer(0)]], constant int& stride [[buffer(2)]],
                              texture2d<float, access::read> spec [[texture(0)]],
                              texture2d<float, access::read> geom [[texture(1)]],
                              texture2d<float, access::write> out [[texture(2)]],
                              uint2 id [[thread_position_in_grid]]) {
    float4 here = spec.read(id), g = geom.read(id);
    float rough = roughOf(g.xyz);
    if (g.w < 0 || rough < (stride == 1 ? 0.15 : 0.35)) {
        out.write(here, id);
        return;
    }
    int2 size = int2(spec.get_width(), spec.get_height());
    float3 n = normalize(g.xyz), sum = here.rgb;
    float ws = 1, reach = saturate(rough * 3);
    float3 p = normalize(unproject(u, (float2(id) + 0.5) / float2(size), 0.5)) * g.w;
    for (int y = -1; y <= 1; y++)
        for (int x = -1; x <= 1; x++) {
            if (x == 0 && y == 0) continue;
            uint2 q = uint2(clamp(int2(id) + int2(x, y) * stride, int2(0), size - 1));
            float4 h = geom.read(q);
            if (h.w < 0 || abs(length(h.xyz) - length(g.xyz)) > 0.1) continue;
            float off = abs(dot(n, normalize(unproject(u, (float2(q) + 0.5) / float2(size), 0.5)) * h.w - p));
            float w = pow(saturate(dot(n, normalize(h.xyz))), 64.0) * exp(-off / (0.004 * g.w + 0.03)) * reach
                    * ((x == 0 || y == 0) ? 1.0 : 0.6);
            sum += spec.read(q).rgb * w;
            ws += w;
        }
    out.write(float4(sum / ws, here.a), id);
}

static float3 viewDir(constant Uniforms& u, float2 uv) { return normalize(unproject(u, uv, 0.5)); }

kernel void temporalKernel(constant Uniforms& u [[buffer(0)]],
                           texture2d<float, access::read> light [[texture(0)]],
                           texture2d<float, access::read> refl [[texture(1)]],
                           texture2d<float, access::read> geom [[texture(2)]],
                           texture2d<float, access::read> hLight [[texture(3)]],
                           texture2d<float, access::read> hRefl [[texture(4)]],
                           texture2d<float, access::read> hGeom [[texture(5)]],
                           texture2d<float, access::write> outLight [[texture(6)]],
                           texture2d<float, access::write> outRefl [[texture(7)]],
                           texture2d<float, access::read> hMoments [[texture(8)]],  // frames, mean, mean square
                           texture2d<float, access::write> outMoments [[texture(9)]],
                           uint2 id [[thread_position_in_grid]]) {
    float4 l = light.read(id), r = refl.read(id), g = geom.read(id);
    float lum = luma(l.rgb) + l.a;
    float count = 0;
    float2 moments = float2(lum, lum * lum);
    if (g.w >= 0 && u.prevCamOff.w < 0.5 && u.p4.z > 0) {
        float2 size = float2(light.get_width(), light.get_height());
        float3 p = viewDir(u, (float2(id) + 0.5) / size) * g.w + u.camOff.xyz;
        float3 prel = p - u.prevCamOff.xyz;
        float4 clip = u.prevViewProj * float4(prel, 1);
        float2 uv = clip.xy / clip.w * 0.5 + 0.5;
        if (clip.w > 0 && all(uv > 0) && all(uv < 1)) {
            // the four history texels around the old position, each checked on its own so surfaces never mix
            float2 at = uv * size - 0.5, f = fract(at);
            float3 n = normalize(g.xyz);
            float expected = length(prel), ws = 0, wsun = 0;
            float4 ol = 0, orf = 0;
            float3 om = 0;
            for (int i = 0; i < 4; i++) {
                int2 c = int2(i & 1, i >> 1);
                uint2 q = uint2(clamp(int2(floor(at)) + c, int2(0), int2(size) - 1));
                float4 pg = hGeom.read(q);
                if (pg.w < 0 || abs(length(pg.xyz) - length(g.xyz)) > 0.5 || dot(normalize(pg.xyz), n) < 0.85 ||
                    abs(pg.w - expected) > 0.03 * expected + 0.1) continue;
                float w = (c.x ? f.x : 1 - f.x) * (c.y ? f.y : 1 - f.y) + 1e-4;
                ol += hLight.read(q) * w;
                orf += hRefl.read(q) * w;
                om += hMoments.read(q).rgb * w;
                ws += w;
            }
            if (ws > 0.01) {
                ol /= ws;
                orf /= ws;
                om /= ws;
                count = min(om.x + 1, 64.0);
                float keep = min(u.p4.z, count / (count + 1));
                l = mix(l, ol, keep);
                moments = mix(moments, om.yz, keep);
                r.rgb = mix(r.rgb, orf.rgb, min(keep, 0.5));
                // sunlight: old values may only lie within what rays nearby see now, so a moving shadow
                // updates at once while a noisy penumbra still averages out
                float lo = r.a, hi = r.a;
                for (int y = -1; y <= 1; y++)
                    for (int x = -1; x <= 1; x++) {
                        float a = refl.read(uint2(clamp(int2(id) + int2(x, y) * 2, int2(0), int2(size) - 1))).a;
                        lo = min(lo, a);
                        hi = max(hi, a);
                    }
                wsun = min(keep, 0.85);
                r.a = mix(r.a, clamp(orf.a, lo, hi), wsun);
            }
        }
    }
    outLight.write(l, id);
    outRefl.write(r, id);
    outMoments.write(float4(count, moments, 0), id);
}

// edge-aware a-trous blur, one iteration; blurs hard where the history says the pixel is still noisy
kernel void denoiseKernel(constant Uniforms& u [[buffer(0)]], constant int& stride [[buffer(2)]],
                          texture2d<float, access::read> light [[texture(0)]],
                          texture2d<float, access::read> refl [[texture(1)]],
                          texture2d<float, access::read> geom [[texture(2)]],
                          texture2d<float, access::write> outLight [[texture(3)]],
                          texture2d<float, access::write> outRefl [[texture(4)]],
                          texture2d<float, access::read> moments [[texture(5)]],
                          uint2 id [[thread_position_in_grid]]) {
    float4 g = geom.read(id);
    float4 l = light.read(id), r = refl.read(id);
    if (g.w >= 0) {
        int2 size = int2(light.get_width(), light.get_height());
        float3 m = moments.read(id).rgb, n = normalize(g.xyz);
        float3 p = viewDir(u, (float2(id) + 0.5) / float2(size)) * g.w;
        // too few frames to know the variance yet: assume noisy
        float variance = m.x < 4 ? 0.25 : max(m.z - m.y * m.y, 0.0);
        float sigma = 2.5 * sqrt(variance) + 0.02, here = luma(l.rgb) + l.a;
        float4 ls = l;
        float ws = 1, sun = r.a, sunW = 1;
        for (int y = -1; y <= 1; y++)
            for (int x = -1; x <= 1; x++) {
                if (x == 0 && y == 0) continue;
                uint2 q = uint2(clamp(int2(id) + int2(x, y) * stride, int2(0), size - 1));
                float4 h = geom.read(q);
                if (h.w < 0 || abs(length(g.xyz) - length(h.xyz)) > 0.5) continue;  // materials never mix
                // distance from this pixel's plane, so floors seen edge-on are still filtered
                float off = abs(dot(n, viewDir(u, (float2(q) + 0.5) / float2(size)) * h.w - p));
                float w = pow(saturate(dot(n, normalize(h.xyz))), 32.0) * exp(-off / (0.004 * g.w + 0.03));
                w *= (x == 0 || y == 0) ? 1.0 : 0.6;
                float4 lq = light.read(q);
                float wl = w * exp(-abs(luma(lq.rgb) + lq.a - here) / sigma);
                ls += lq * wl;
                ws += wl;
                if (stride == 1) {  // sunlight gets one tight pass only, so shadow edges stay
                    sun += refl.read(q).a * w;
                    sunW += w;
                }
            }
        l = ls / ws;
        r.a = sun / sunW;  // reflections are single mirror rays: nothing to denoise in their colour
    }
    outLight.write(l, id);
    outRefl.write(r, id);
}

kernel void brightKernel(constant Uniforms& u [[buffer(0)]],
                         texture2d<float, access::sample> scene [[texture(0)]],
                         texture2d<float, access::sample> refl [[texture(1)]],
                         texture2d<float, access::write> out [[texture(2)]],
                         texture2d<float, access::read> geom [[texture(3)]], constant Cine& k [[buffer(8)]],
                         uint2 id [[thread_position_in_grid]]) {
    constexpr sampler sm(filter::linear, address::clamp_to_edge);
    float2 uv = (float2(id) + 0.5) / float2(out.get_width(), out.get_height());
    float2 px = 1 / float2(scene.get_width(), scene.get_height());
    float3 c = 0;
    for (int i = 0; i < 4; i++)
        c += scene.sample(sm, uv + px * float2(i & 1 ? 1 : -1, i & 2 ? 1 : -1)).rgb;
    c = c / 4;
    float lum = dot(c, float3(0.2126, 0.7152, 0.0722));
    float glow = saturate((lum - u.p3.x) / max(1 - u.p3.x, 0.05));
    float4 g = geom.read(uint2(uv * float2(geom.get_width(), geom.get_height())));
    if (g.w < 0 && k.sky.x > 0.5) glow *= glow * 0.5;  // the sun brings its own glow, and a bright sky is no lamp
    if (g.w >= 0 && length_squared(g.xyz) > 12) glow = max(glow, lum * 1.5 * u.p8.x);  // light sources glow
    out.write(float4(c * glow, 1), id);
}

kernel void blurKernel(constant int& axis [[buffer(2)]],
                       texture2d<float, access::read> src [[texture(0)]],
                       texture2d<float, access::write> out [[texture(1)]],
                       uint2 id [[thread_position_in_grid]]) {
    constexpr float w[5] = {0.227, 0.195, 0.122, 0.054, 0.016};
    int2 size = int2(src.get_width(), src.get_height());
    int2 dir = axis ? int2(0, 2) : int2(2, 0);
    float3 c = src.read(id).rgb * w[0];
    for (int i = 1; i < 5; i++)
        c += (src.read(uint2(clamp(int2(id) + dir * i, int2(0), size - 1))).rgb +
              src.read(uint2(clamp(int2(id) - dir * i, int2(0), size - 1))).rgb) * w[i];
    out.write(float4(c, 1), id);
}

kernel void compositeKernel(constant Uniforms& u [[buffer(0)]],
                            texture2d<float, access::read> scene [[texture(0)]],
                            texture2d<float, access::sample> light [[texture(1)]],
                            texture2d<float, access::sample> refl [[texture(2)]],
                            texture2d<float, access::sample> geom [[texture(3)]],
                            texture2d<float, access::sample> mat [[texture(4)]],
                            texture2d<float, access::sample> bloom [[texture(5)]],
                            texture2d<float, access::write> out [[texture(6)]],
                            depth2d<float, access::read> depthTex [[texture(7)]],
                            texture2d<float, access::sample> field [[texture(8)]],
                            texture2d<float, access::read> spec [[texture(9)]],
                            texture2d<float, access::read> specGeom [[texture(10)]],
                            constant Cine& k [[buffer(8)]],
                            texture2d<float, access::sample> fog [[texture(11)]],
                            texture2d<float, access::sample> cloudShadow [[texture(12)]],
                            texture2d<float, access::sample> clouds [[texture(13)]],
                            texture2d<float, access::sample> cloudDist [[texture(14)]],
                            texture2d<float, access::sample> skyView [[texture(15)]],
                            uint2 id [[thread_position_in_grid]]) {
    constexpr sampler sm(filter::linear, address::clamp_to_edge);
    float2 uv = (float2(id) + 0.5) / float2(out.get_width(), out.get_height());
    float4 src = scene.read(id);
    // only take half-resolution samples lying at this pixel's depth, so lighting stays inside object edges
    float d = depthTex.read(id);
    float dist = isSky(d) ? -1 : length(unproject(u, uv, d));
    float2 half_ = float2(light.get_width(), light.get_height());
    float2 at = uv * half_ - 0.5, f = fract(at);
    float4 l = 0, r = 0, g = 0, m = 0;
    float ws = 0;
    bool waterPx = false;
    float best = 0, tag = 1;
    float4 nearGeom = float4(0, 1, 0, 0), nearMat = float4(0, 0, 0, 1);
    // water writes no depth: if a neighbouring sample is water, shade this pixel at the water plane instead
    uint2 waterAt = 0;
    constexpr int near_[16][2] = {{0, 0}, {1, 0}, {0, 1}, {1, 1}, {-1, 0}, {-1, 1}, {2, 0}, {2, 1},
                                  {0, -1}, {1, -1}, {0, 2}, {1, 2}, {-1, -1}, {2, -1}, {-1, 2}, {2, 2}};
    for (int i = 0; i < 16; i++) {
        int2 o = int2(near_[i][0], near_[i][1]);
        uint2 q = uint2(clamp(int2(floor(at)) + o, int2(0), int2(half_) - 1));
        float4 gq = geom.read(q);
        if (gq.w < 0 || gq.y < 1.5 || length_squared(gq.xyz) > 6) continue;
        float planeY = normalize(unproject(u, (float2(q) + 0.5) / half_, 0.5)).y * gq.w;
        float t = planeY / normalize(unproject(u, uv, 0.5)).y;
        if (t > 0 && (dist < 0 || t < dist - 0.05)) {
            dist = t;
            waterPx = true;
            waterAt = q;
        }
        break;
    }
    for (int i = 0; i < 4; i++) {
        int2 o = int2(i & 1, i >> 1);
        uint2 q = uint2(clamp(int2(floor(at)) + o, int2(0), int2(half_) - 1));
        float4 gq = geom.read(q);
        float w = (o.x ? f.x : 1 - f.x) * (o.y ? f.y : 1 - f.y) + 1e-3;
        w *= gq.w < 0 ? 1e-6 : exp(-abs(gq.w - dist) / (0.02 * dist + 0.05)) + 1e-5;
        l += light.read(q) * w;
        r += refl.read(q) * w;
        g += gq * w;
        m += mat.read(q) * w;
        ws += w;
        if (w > best) {
            best = w;
            tag = length(gq.xyz);
            nearGeom = gq;
            nearMat = mat.read(q);
        }
    }
    l /= ws;
    r /= ws;
    g /= ws;
    m /= ws;
    if (waterPx && abs(g.w - dist) > 0.05 * dist + 0.1) {  // none of the four is this water: borrow the one found
        l = light.read(waterAt);
        r = refl.read(waterAt);
        g = geom.read(waterAt);
        m = mat.read(waterAt);
        tag = length(g.xyz);
        nearGeom = g;
        nearMat = m;
    }
    bool surface = dist >= 0 && g.w >= 0;
    // reflections have their own, finer buffer: take the samples lying at this depth
    float3 specLight = 0;
    int2 ssize = int2(spec.get_width(), spec.get_height());
    float2 sat = uv * float2(ssize) - 0.5, sf = fract(sat);
    float sw = 0;
    for (int i = 0; i < 4; i++) {
        int2 o = int2(i & 1, i >> 1);
        uint2 q = uint2(clamp(int2(floor(sat)) + o, int2(0), ssize - 1));
        float4 sg = specGeom.read(q);
        float depthAt = sg.w;
        if (depthAt < 0 || length_squared(sg.xyz) > 6.25) continue;
        float w = ((o.x ? sf.x : 1 - sf.x) * (o.y ? sf.y : 1 - sf.y) + 1e-3)
                * (exp(-abs(depthAt - dist) / (0.02 * dist + 0.05)) + 1e-5);
        specLight += spec.read(q).rgb * w;
        sw += w;
    }
    if (sw > 0) specLight /= sw;
    uint2 paneAt = uint2(clamp(uv * float2(ssize), float2(0), float2(ssize) - 1));
    float4 pane = specGeom.read(paneAt);
    bool glass = pane.w >= 0 && length_squared(pane.xyz) > 6.25;
    float3 c = src.rgb;
    bool air = u.p5.w < 0.5 && k.haze.w > 0.5;
    float cloudy = dist >= 0 && air ? cloudShade(k, cloudShadow, normalize(unproject(u, uv, 0.5)) * dist) : 1;
    r.a *= cloudy;
    // how the sky's light differs in hue from noon's, which is what the raster image was lit with
    float3 hue = 1;
    if (air && k.sky.x > 0.5 && k.film.w > 0.5) {
        float3 l_ = skyView.sample(panorama, float2(0.5, 0.97)).rgb + skyView.sample(panorama, skyUv(normalize(float3(k.sun.x, 0.15, k.sun.z)))).rgb;
        hue = clamp(l_ / max(luma(l_), 1e-5) / float3(0.72, 1.03, 1.45), 0.45, 2.2);
    }
    if (surface) {
        // beyond the traced distance there is nothing to hit, and shading fogged terrain draws ghosts in the sky
        float near = 1 - smoothstep(0.65 * u.p4.w, 0.95 * u.p4.w, dist);
        // under water the picture is already fogged: shading past the fog paints black cutouts onto blue
        if (u.p5.w > 0.5) near *= 1 - smoothstep(8.0, 40.0, dist);
        // the raster image already has vanilla lighting: modulate it instead of relighting
        // Real wave height: march the view ray into the heightfield that sits around the flat water plane
        float height = 0, foam = 0;
        float2 spotAt = 0;  // world position of the wave under this pixel
        float3 wn = float3(0, 1, 0);
        float3 ray_ = normalize(unproject(u, uv, 0.5));
        bool waves = waterPx && u.p5.w < 0.5 && u.p8.y > 0 && ray_.y < -0.02;
        if (waves) {
            float fade = saturate(1 - dist / 160);
            float amp = u.p8.y * saturate(1 - dist / 96), planeY = ray_.y * dist, crash = 0;
            float t = max((planeY + 1.4 * amp) / ray_.y, 0.0), end = (planeY - 0.8 * amp) / ray_.y;
            float2 origin = u.camOff.xz + u.p6.xy;
            float stepT = (end - t) / 12, above = 1.4 * amp;
            for (int i = 0; amp > 0 && i < 12; i++) {
                float3 q = ray_ * (t + stepT);
                float d1 = q.y - planeY - waveAt(field, u, q.xz).x * amp;
                if (d1 < 0) {
                    t += stepT * above / max(above - d1, 1e-4);
                    break;
                }
                above = d1;
                t += stepT;
            }
            float2 at_ = (ray_ * t).xz + origin;
            spotAt = at_;
            float2 wave = waveAt(field, u, (ray_ * t).xz);
            height = wave.x * fade;
            crash = wave.y;
            wn = waveNormal(field, u, (ray_ * t).xz, dist, max(u.p7.x, 0.4) * u.p8.y);
            // broken white water where swells collide, and flecks on tall crests
            float lace = vnoise(at_, int2(787, 733), float2(u.p6.z * 0.7, -u.p6.z * 0.5)) * 0.6
                       + vnoise(at_.yx, int2(1801, 1693), float2(-u.p6.z, u.p6.z * 0.8)) * 0.4;
            float ragged = smoothstep(0.45, 0.8, lace);
            // only close by: froth finer than a pixel is just static
            foam = saturate(crash * ragged) * 0.4 * saturate(1 - dist / 64);
            float2 size = float2(out.get_width(), out.get_height());
            // bend what is seen below and above the surface by its slope
            // close water only: further out it smears hairline seams and shore edges into dotted chains
            float2 bend = wn.xz * 0.06 / (1 + dist * 0.08) * saturate(1 - dist / 48);
            uint2 below = uint2(clamp((uv + bend) * size, float2(0), size - 1));
            if (depthTex.read(below) <= d + 1e-5) c = scene.read(below).rgb;
            float2 ruv = uv + bend * float2(1, -1);
            uint2 moved = uint2(clamp(ruv * float2(ssize), float2(0), float2(ssize) - 1));
            float4 mg = specGeom.read(moved);
            if (dist < 48 && mg.w >= 0 && abs(mg.w - dist) < 0.1 * dist + 0.2) specLight = spec.read(moved).rgb;
        }
        float3 base = c;
        c *= l.a;
        if (waterPx) c = toDisplay(toLinear(c) * hue);
        // water swallows red first: deep floors turn blue-green, shallows stay clear
        if (waterPx && u.info.w > 0 && u.p5.w < 0.5 && !isSky(d)) {
            float under = max(length(unproject(u, uv, d)) - dist, 0.0);
            float3 left = exp(-float3(0.22, 0.055, 0.04) * under * u.info.w);
            float3 glow = float3(0.004, 0.030, 0.040) * (0.25 + 2 * luma(u.sunColor.rgb) * r.a);
            c = toDisplay(toLinear(c) * left + glow * (1 - left));
        }
        if (u.p1.y > 0.5 && u.sunColor.w > 0.5) {
            // p1.w is the direct light's share of the picture at full sun; dimmer lights take less of it
            float strength = 1 - pow(1 - min(u.p1.w, 0.99), max3(u.sunColor.r, u.sunColor.g, u.sunColor.b));
            // that share carries the light's colour (at unchanged luminance) and is lost in shadow
            float3 chroma = u.sunColor.rgb / max(luma(u.sunColor.rgb), 1e-3);
            // no tint where nothing says the sun arrives: shadows off, or a light source (tag 4)
            float tinted = u.p1.y > 0.5 && dot(nearGeom.xyz, nearGeom.xyz) < 12 ? 1 : 0;
            c *= 1 - strength * (1 - r.a * mix(float3(1), chroma, tinted));
        }
        c += base * l.rgb * u.p1.x * saturate(1 - base);  // only into the headroom, so it can't clip
        if (waves) {
            float light_ = saturate(dot(u.sunColor.rgb, float3(0.333))) * r.a;
            float facing = (dot(wn, u.sunDir.xyz) - u.sunDir.y) * saturate(1 - dist / 320);  // faces toward the sun brighten, backs darken
            c *= mix(float3(1), float3(0.7, 0.85, 0.95), saturate(-ray_.y * 4));  // richer where you look into it
            c *= clamp(1 + facing * 0.9 * light_ + height * 0.35 * saturate(1 - dist / 96), 0.75, 1.3);
            c = mix(c, c * float3(0.35, 0.55, 0.7), saturate(-height * 2.2) * 0.35 * saturate(1 - dist / 96));  // troughs
            c += float3(0.02, 0.12, 0.13) * saturate(height * 3.5) * light_;
        }
        bool isWater = waterPx || (tag > 1.5 && tag < 2.5);
        bool isMetal = tag > 2.5 && tag < 3.5;
        float rough = isWater ? 0.03 : nearMat.a;
        float3 normal = waves ? wn : normalize(nearGeom.xyz);
        float nv = saturate(dot(normal, -ray_));
        // Metals reflect their own colour. Texture detail is the pixel against its neighbours, so shading cancels out.
        float around = 0;
        for (int i = 0; i < 4; i++) {
            int2 step = int2(i < 2 ? (i * 2 - 1) * 5 : 0, i < 2 ? 0 : (i * 2 - 5) * 5);
            around += luma(scene.read(uint2(clamp(int2(id) + step, int2(0), int2(out.get_width(), out.get_height()) - 1))).rgb);
        }
        float detail = clamp(luma(src.rgb) / max(around / 4, 0.02), 0.8, 1.2);
        bool isIce = !waterPx && tag > 1.15 && tag < 1.4;
        // ice mirrors more than the real 2% on purpose: bright as it is, a physical reflection barely shows
        float3 f0 = isWater ? float3(0.02) : isMetal ? saturate(toLinear(nearMat.rgb) * detail) : float3(isIce ? 0.25 : 0.04);
        float3 E = envBRDF(f0, rough, nv);
        // the setting scales what is reflected, never past returning all the light, and keeps the hue
        // below 100% a metal's strength is its mix weight alone, or it would be dimmed twice
        float wanted = (isMetal ? max(u.p2.y, 1.0) : u.p2.y) * reflFade(rough);
        float strength = min(wanted, 1 / max(max3(E.x, E.y, E.z), 1e-4));
        E *= glass ? 0 : strength;
        float3 lit = toLinear(c);
        if (isMetal) lit = mix(lit, specLight * E, glass ? 0.0 : 0.92 * saturate(u.p2.y));
        else lit = lit * (1 - E) + specLight * E;
        // the sun's highlight: normalised GGX. Water has its own glitter below.
        if (u.p2.z > 0.5 && u.sunColor.w > 0.5 && rough < 0.8 && !(isWater && waves)) {
            float3 hv = normalize(u.sunDir.xyz - ray_);
            float nl = saturate(dot(normal, u.sunDir.xyz)), nh = saturate(dot(normal, hv));
            float a = max(rough * rough, 0.04), a2 = a * a, dd = nh * nh * (a2 - 1) + 1;
            float vis = 0.25 / max((nl * (1 - a) + a) * (nv * (1 - a) + a), 1e-4);
            float3 F = f0 + (1 - f0) * pow(1 - saturate(dot(hv, u.sunDir.xyz)), 5.0);
            // sunColor already carries the 1/pi of the diffuse term, so D goes without it
            lit += min(a2 / (dd * dd) * vis * F * nl * u.sunColor.rgb, float3(1.5)) * r.a * u.p2.y;
        }
        c = toDisplay(lit);
        // depth under a water pixel is the floor, since water writes none
        if ((waterPx || u.p5.w > 0.5) && d > 0 && !isSky(d) && u.sunColor.w > 0.5) {
            float3 floorAt = unproject(u, uv, d) + u.camOff.xyz;
            float web = caustic(floorAt.xz + u.p6.xy, u.p6.z);
            c += base * u.sunColor.rgb * web * 0.45 * u.p7.y * r.a * saturate(1 - dist / 64);
        }
        if (waves) {
            float light_ = saturate(dot(u.sunColor.rgb, float3(0.333))) * r.a;
            c = mix(c, float3(0.92, 0.96, 1) * (0.35 + 0.65 * light_), foam);
            // glitter of the sun or moon, at full resolution: fine ripples break it into separate spots
            float peak = max(max(u.sunColor.r, u.sunColor.g), u.sunColor.b);
            if (peak > 0.01 && u.sunColor.w > 0.5) {
                float2 wob = float2(vnoise(spotAt, int2(613, 577), float2(u.p6.z * 1.3, u.p6.z * 0.9)),
                                    vnoise(spotAt.yx, int2(569, 631), float2(-u.p6.z, u.p6.z * 1.1))) - 0.5;
                float3 gn = normalize(wn + float3(wob.x, 0, wob.y) * 0.22 * saturate(1 - dist / 128));
                float a = saturate(dot(reflect(ray_, gn), u.sunDir.xyz));
                // wider far away, where a needle-thin spot would only flicker
                float spot = pow(a, mix(900.0, 150.0, saturate(dist / 192))) * 1.6 + pow(a, 40.0) * 0.18;
                bool moon = u.sunDir.w > 0.5;  // moonlight is far dimmer than sunlight, but its glint must still read
                float3 tint = moon ? float3(0.7, 0.8, 1) * 0.8 : u.sunColor.rgb / peak;
                c += tint * spot * r.a * saturate(peak * 8) * min(u.p2.y, 1.0);
            }
        }
        c = mix(base, c, near);
    }
    // past the traced distance the sun still has its colour and clouds still shade the land
    float far = !surface ? 1 : smoothstep(0.65 * u.p4.w, 0.95 * u.p4.w, dist);
    if (dist >= 0) c = mix(c, toDisplay(toLinear(c) * hue), 0.6 * far);  // closer by, bounce light does this
    if (dist >= 0 && air && k.sky.x > 0.5 && u.sunColor.w > 0.5 && u.p1.y > 0.5) {
        float strength = 1 - pow(1 - min(u.p1.w, 0.99), max3(u.sunColor.r, u.sunColor.g, u.sunColor.b));
        c *= 1 - far * strength * (1 - cloudy * u.sunColor.rgb / max(luma(u.sunColor.rgb), 1e-3));
    }
    if (glass) {
        float nv = saturate(dot(normalize(pane.xyz), -normalize(unproject(u, uv, 0.5))));
        float3 E = min(envBRDF(float3(0.04), 0.02, nv) * u.p2.y, 1.0);
        c = toDisplay(toLinear(c) * (1 - E) + spec.read(paneAt).rgb * E);
    }
    if (air && (k.sky.x > 0.5 || k.fog.x > 0.5)) {
        float3 look = normalize(unproject(u, uv, 0.5)), lin = toLinear(c);
        // the sea writes no depth: fade it at the distance of its surface, not of the floor or of nothing at all
        if (look.y < -1e-3 && k.cam.y > 63 && k.cam.y < k.cloud.z) {
            float sea = (62.9 - k.cam.y) / look.y;
            dist = dist < 0 ? sea : min(dist, sea);
        }
        if (k.sky.x > 0.5 && dist >= 0) {
            // clouds lower than the peaks, or below someone flying
            float cd = k.cloud.x > 0.5 ? cloudDist.sample(lutSampler, uv).r : 1e5;
            if (cd < dist) {
                float4 cloud = clouds.sample(lutSampler, uv);
                float in = smoothstep(0.0, 24.0, dist - cd);
                if (cloud.a >= 0) lin = mix(lin, lin * cloud.a + filmic(cloud.rgb), in);
            }
            // air between here and there takes on the sky's colour; the last blocks of the world vanish into it
            float left = exp(-dist * k.haze.y) * (1 - smoothstep(0.72, 0.98, dist / k.haze.z));
            float3 behind = filmic(skyView.sample(panorama, skyUv(look)).rgb);
            lin = mix(behind, lin, left);
        }
        if (k.fog.x > 0.5) {  // quarter size: take the texels lying at this depth
            float2 fsize = float2(fog.get_width(), fog.get_height()), fat = uv * fsize - 0.5, ff = fract(fat);
            float4 sum = 0;
            float fw = 0, mine = dist < 0 ? 192 : min(dist, 192.0);
            for (int i = 0; i < 4; i++) {
                int2 o = int2(i & 1, i >> 1);
                float2 q = (clamp(floor(fat) + float2(o), 0, fsize - 1) + 0.5) / fsize;
                float qd = depthTex.read(uint2(q * float2(out.get_width(), out.get_height())));
                float there = isSky(qd) ? 192 : min(length(unproject(u, q, qd)), 192.0);
                float w = ((o.x ? ff.x : 1 - ff.x) * (o.y ? ff.y : 1 - ff.y) + 1e-3) * (exp(-abs(there - mine) / (0.1 * mine + 0.5)) + 1e-4);
                sum += fog.sample(lutSampler, q) * w;
                fw += w;
            }
            sum /= fw;
            lin = lin * sum.a + sum.rgb;
        }
        c = toDisplay(lin);
    }
    if (u.p2.w > 0) c += bloom.sample(sm, uv).rgb * u.p2.w * (k.sky.x > 0.5 ? saturate(1 - c) : float3(1));
    // light shafts: walk towards the sun and count how much open sky lies on the way
    if (u.p7.z > 0 && u.sunColor.w > 0.5 && u.p5.w < 0.5 && !(k.fog.x > 0.5 && k.haze.x > 0.5)) {  // unless they are traced
        float4 clip = u.viewProj * float4(u.sunDir.xyz, 0);
        if (clip.w > 0) {
            float2 sun = clip.xy / clip.w * 0.5 + 0.5;
            float2 size = float2(out.get_width(), out.get_height());
            float2 span = (sun - uv) / 24;
            float jitter = fract(52.98 * fract(dot(float2(id), float2(0.0671, 0.00584))));
            float open = 0;
            float near = saturate(1 - length((sun - uv) * float2(size.x / size.y, 1)) * 0.9);
            for (int i = 0; near > 0 && i < 24; i++) {
                float2 q = uv + span * (i + jitter);
                if (all(q >= 0) && all(q < 1) && isSky(depthTex.read(uint2(q * size)))) open += 1;
            }
            c += u.sunColor.rgb * (open / 24) * near * near * 0.35 * u.p7.z * saturate(1 - c);
        }
    }
    c *= u.p3.y;
    // the picture is already display-ready: only roll off the highlights, leave midtones alone
    if (u.p3.w > 1.5) {  // ACES, Narkowicz's fit, scaled so mid grey stays where it was
        float3 x = toLinear(c) * 0.62;
        c = toDisplay(saturate(x * (2.51 * x + 0.03) / (x * (2.43 * x + 0.59) + 0.14)));
    } else if (u.p3.w > 0.5) c = select(c, 0.8 + 0.2 * (1 - exp(-(c - 0.8) / 0.2)), c > 0.8);
    c = mix(float3(dot(c, float3(0.2126, 0.7152, 0.0722))), c, u.p3.z);
    c = (c - 0.5) * u.p5.y + 0.5;
    float2 q = uv - 0.5;
    c *= 1 - u.p5.z * dot(q, q) * 1.6;

    int view = int(u.p4.x);
    if (view == 1) c = surface ? float3(l.a) : float3(1);
    if (view == 2) c = l.rgb;
    if (view == 3) c = float3(r.a);
    if (view == 4) c = toDisplay(specLight);
    if (view == 5) c = surface ? normalize(g.xyz) * 0.5 + 0.5 : float3(0);
    if (view == 6) c = surface ? m.rgb : float3(0);
    out.write(float4(saturate(c), src.a), id);
}

// FXAA over the finished picture: blurs along edges, leaves flat areas alone
kernel void fxaaKernel(texture2d<float, access::sample> src [[texture(0)]],
                       texture2d<float, access::write> out [[texture(1)]],
                       uint2 id [[thread_position_in_grid]]) {
    constexpr sampler sm(filter::linear, address::clamp_to_edge);
    float2 texel = 1.0 / float2(out.get_width(), out.get_height()), uv = (float2(id) + 0.5) * texel;
    float3 luma = float3(0.299, 0.587, 0.114);
    float4 mid = src.sample(sm, uv);
    float m = dot(mid.rgb, luma);
    float nw = dot(src.sample(sm, uv + float2(-1, -1) * texel).rgb, luma);
    float ne = dot(src.sample(sm, uv + float2(1, -1) * texel).rgb, luma);
    float sw = dot(src.sample(sm, uv + float2(-1, 1) * texel).rgb, luma);
    float se = dot(src.sample(sm, uv + float2(1, 1) * texel).rgb, luma);
    float lo = min(m, min(min(nw, ne), min(sw, se))), hi = max(m, max(max(nw, ne), max(sw, se)));
    if (hi - lo < max(0.04, hi * 0.125)) {
        out.write(mid, id);
        return;
    }
    float2 dir = float2((sw + se) - (nw + ne), (nw + sw) - (ne + se));
    float scale = 1 / (min(abs(dir.x), abs(dir.y)) + max((nw + ne + sw + se) * 0.03125, 1.0 / 128));
    dir = clamp(dir * scale, -8.0, 8.0) * texel;
    float3 a = 0.5 * (src.sample(sm, uv - dir / 6).rgb + src.sample(sm, uv + dir / 6).rgb);
    float3 b = 0.5 * a + 0.25 * (src.sample(sm, uv - dir * 0.5).rgb + src.sample(sm, uv + dir * 0.5).rgb);
    float lb = dot(b, luma);
    out.write(float4(lb < lo || lb > hi ? a : b, mid.a), id);
}

// Where each pixel was last frame. x,y: movement in uv. z: distance it should have had from the previous camera
// (-1 unknown). w: distance now. Entities use last frame's posed vertices, so limbs move correctly too.
kernel void motionKernel(constant Uniforms& u [[buffer(0)]],
                         primitive_acceleration_structure entities [[buffer(4)]],
                         const device packed_float3* before [[buffer(5)]],
                         depth2d<float, access::read> depthTex [[texture(0)]],
                         texture2d<float, access::read> geom [[texture(1)]],
                         texture2d<float, access::write> out [[texture(2)]],
                         uint2 id [[thread_position_in_grid]]) {
    float2 size = float2(out.get_width(), out.get_height()), uv = (float2(id) + 0.5) / size;
    float d = depthTex.read(id);
    float3 ray_ = viewDir(u, uv);
    float dist = isSky(d) ? 1e5 : length(unproject(u, uv, d));
    // water writes no depth: its motion is that of the surface, not of the floor behind it
    uint2 gq = uint2(uv * float2(geom.get_width(), geom.get_height()));
    float4 g = geom.read(gq);
    if (g.w >= 0 && abs(length(g.xyz) - 2) < 0.3) {
        float t = viewDir(u, (float2(gq) + 0.5) / float2(geom.get_width(), geom.get_height())).y * g.w / ray_.y;
        if (t > 0 && t < dist - 0.05) dist = t;
    }
    bool sky_ = dist >= 1e5;
    float3 rel = ray_ * (sky_ ? 1.0 : dist);
    float3 was = sky_ ? rel : rel + u.camOff.xyz - u.prevCamOff.xyz;
    bool known = true;
    if (!sky_) {
        intersector<triangle_data> it;
        it.assume_geometry_type(geometry_type::triangle);
        it.force_opacity(forced_opacity::opaque);
        auto h = it.intersect(ray(u.camOff.xyz, ray_, 0.05, dist + 0.1), entities);
        if (h.type != intersection_type::none && abs(h.distance - dist) < 0.02 * dist + 0.05) {
            uint first = h.primitive_id / 2 * 4, second = (h.primitive_id & 1) ? 2 : 1;
            float2 b = h.triangle_barycentric_coord;
            float3 p = float3(before[first]) * (1 - b.x - b.y) + float3(before[first + second]) * b.x
                     + float3(before[first + second + 1]) * b.y;
            if (all(isfinite(p))) was = p - u.prevCamOff.xyz;
            else known = false;  // just appeared
        }
    }
    float w = sky_ ? 0 : 1;
    float4 now = u.cleanViewProj * float4(rel, w), then = u.prevCleanViewProj * float4(was, w);
    float2 motion = 0;
    if (now.w > 0 && then.w > 0) motion = (now.xy / now.w - then.xy / then.w) * 0.5;
    else known = false;
    out.write(float4(motion, !known ? -1 : sky_ ? 1e5 : length(was), dist), id);
}

static bool sameDepth(float a, float b) { return abs(a - b) < 0.05 * b + 0.2; }

static float3 toYCoCg(float3 c) {
    return float3(dot(c, float3(0.25, 0.5, 0.25)), dot(c, float3(0.5, 0, -0.5)), dot(c, float3(-0.25, 0.5, -0.25)));
}
static float3 fromYCoCg(float3 c) { return float3(c.x + c.y - c.z, c.x + c.z, c.x - c.y - c.z); }

// Catmull-Rom from five bilinear taps: resampled history stays sharp instead of blurring a little every frame
static float3 sharpSample(texture2d<float, access::sample> t, float2 uv) {
    constexpr sampler sm(filter::linear, address::clamp_to_edge);
    float2 size = float2(t.get_width(), t.get_height()), at = uv * size, c = floor(at - 0.5) + 0.5, f = at - c;
    float2 w0 = f * (-0.5 + f * (1 - 0.5 * f)), w1 = 1 + f * f * (-2.5 + 1.5 * f);
    float2 w2 = f * (0.5 + f * (2 - 1.5 * f)), w3 = f * f * (-0.5 + 0.5 * f), w12 = w1 + w2;
    float2 p0 = (c - 1) / size, p3 = (c + 2) / size, p12 = (c + w2 / w12) / size;
    float4 sum = float4(t.sample(sm, float2(p12.x, p0.y)).rgb, 1) * w12.x * w0.y
               + float4(t.sample(sm, float2(p0.x, p12.y)).rgb, 1) * w0.x * w12.y
               + float4(t.sample(sm, p12).rgb, 1) * w12.x * w12.y
               + float4(t.sample(sm, float2(p3.x, p12.y)).rgb, 1) * w3.x * w12.y
               + float4(t.sample(sm, float2(p12.x, p3.y)).rgb, 1) * w12.x * w3.y;
    return max(sum.rgb / sum.a, 0.0);
}

kernel void taaKernel(constant Uniforms& u [[buffer(0)]],
                      texture2d<float, access::read> src [[texture(0)]],
                      texture2d<float, access::sample> history [[texture(1)]],
                      texture2d<float, access::read> motion [[texture(2)]],
                      texture2d<float, access::read> before [[texture(3)]],
                      texture2d<float, access::write> keep [[texture(4)]],
                      texture2d<float, access::write> out [[texture(5)]],
                      uint2 id [[thread_position_in_grid]]) {
    int2 size = int2(src.get_width(), src.get_height());
    float4 here = src.read(id), m = motion.read(id), closest = m;
    float3 mean = 0, square = 0;
    for (int y = -1; y <= 1; y++)
        for (int x = -1; x <= 1; x++) {
            uint2 q = uint2(clamp(int2(id) + int2(x, y), int2(0), size - 1));
            float3 c = toYCoCg(src.read(q).rgb);
            mean += c;
            square += c * c;
            float4 mq = motion.read(q);
            if (mq.w < closest.w) closest = mq;  // edges follow the object in front
        }
    mean /= 9;
    float3 sigma = sqrt(max(square / 9 - mean * mean, 0.0));
    float2 uv = (float2(id) + 0.5) / float2(size), was = uv - closest.xy;
    float3 result = here.rgb;
    if (u.info.x < 0.5 && closest.z > 0 && all(was > 0) && all(was < 1)) {
        // was the same surface there last frame? if not, it has just been uncovered
        bool seen = false;
        for (int k = 0; k < 5 && !seen; k++) {
            int2 o = int2(k == 1 ? 2 : k == 2 ? -2 : 0, k == 3 ? 2 : k == 4 ? -2 : 0);
            seen = sameDepth(before.read(uint2(clamp(int2(was * float2(size)) + o, int2(0), size - 1))).w, closest.z);
        }
        if (seen) {
            float3 old = toYCoCg(sharpSample(history, was));
            float3 extent = 1.25 * sigma + 0.004, off = old - mean;
            float3 over = abs(off) / extent;
            old = mean + off / max(1.0, max3(over.x, over.y, over.z));  // clip towards what is there now
            float speed = length(closest.xy * float2(size));
            result = mix(fromYCoCg(old), here.rgb, mix(0.1, 0.25, saturate(speed / 16)));
        }
    }
    keep.write(float4(result, here.a), id);
    out.write(float4(saturate(result), here.a), id);
}

// The frame half way between the previous and the current one: each pixel follows the motion both ways.
kernel void interpKernel(texture2d<float, access::read> final_ [[texture(0)]],   // what was about to be shown
                         texture2d<float, access::read> world [[texture(1)]],    // current, before hand and GUI
                         texture2d<float, access::sample> previous [[texture(2)]],
                         texture2d<float, access::read> motion [[texture(3)]],
                         texture2d<float, access::read> before [[texture(4)]],
                         texture2d<float, access::write> out [[texture(5)]],
                         uint2 id [[thread_position_in_grid]]) {
    constexpr sampler sm(filter::linear, address::clamp_to_edge);
    float4 shown = final_.read(id);
    // hand, crosshair and HUD differ from the world image: show those as they are, never moved
    if (any(abs(shown.rgb - world.read(id).rgb) > 1.5 / 255)) {
        out.write(shown, id);
        return;
    }
    int2 size = int2(world.get_width(), world.get_height());
    float2 p = float2(id) + 0.5, fsize = float2(size);
    auto at = [&](float2 q) { return motion.read(uint2(clamp(int2(q), int2(0), size - 1))); };
    constexpr float2 seeds[5] = {float2(0, 0), float2(24, 0), float2(-24, 0), float2(0, 24), float2(0, -24)};
    float2 best = p, bestMotion = 0, far = p;
    float nearest = 1e9, farthest = -1, expected = -1;
    for (int k = 0; k < 5; k++) {
        float4 m = at(p + seeds[k]);
        float2 q = p;
        for (int i = 0; i < 3; i++) {
            q = p + m.xy * fsize * 0.5;
            m = at(q);
        }
        if (length(p + m.xy * fsize * 0.5 - q) < 1.5 && m.w < nearest) {  // lands here, and is in front
            nearest = m.w;
            best = q;
            bestMotion = m.xy;
            expected = m.z;
        }
        float4 s = at(p + seeds[k]);
        if (s.w > farthest) {
            farthest = s.w;
            far = s.xy;
        }
    }
    if (nearest > 1e8) {  // a hole: take the background's movement
        bestMotion = far;
        best = p + far * fsize * 0.5;
        expected = at(best).z;
    }
    float2 cur = best / fsize, old = cur - bestMotion;
    bool curOk = all(cur > 0) && all(cur < 1);
    bool oldOk = all(old > 0) && all(old < 1) && expected > 0 && sameDepth(before.read(uint2(clamp(int2(old * fsize), int2(0), size - 1))).w, expected);
    float3 b = previous.sample(sm, old).rgb;
    // the current image is sampled bilinearly by hand, matching the previous one
    float2 c = best - 0.5, f = fract(c);
    int2 i = int2(floor(c));
    auto px = [&](int2 o) { return world.read(uint2(clamp(i + o, int2(0), size - 1))).rgb; };
    float3 a = mix(mix(px(int2(0, 0)), px(int2(1, 0)), f.x), mix(px(int2(0, 1)), px(int2(1, 1)), f.x), f.y);
    float3 result = curOk && oldOk ? (a + b) * 0.5 : curOk ? a : oldOk ? b : shown.rgb;
    out.write(float4(result, shown.a), id);
}
