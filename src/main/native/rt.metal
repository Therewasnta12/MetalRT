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
    float4 p8;          // emissive bloom, wave height, shadow rays, scene has glass
    float4 p9;          // water grid: offset from camera, cells moved
    float4 p10;         // water step seconds, sea level ray height, impulse count
    float4 imp[12];     // swimmers: offset from camera, strength, radius
    float4x4 cleanViewProj;      // this frame without the anti-aliasing jitter
    float4x4 prevCleanViewProj;
    float4 info;                 // x 1 = drop anti-aliasing history, yzw scene origin in the world (x and z mod 1024)
    float4 p11;         // light count, light samples per pixel, distance up to which every source is in the list, 1 = last frame's picture is ungraded
    float4 skyLight;    // vanilla's light map: what full sky light adds; w 1 = reflections were upscaled by MetalFX
    float4 blockLight;  // the same for full block light
    float4 ambient;
    float4 p12;         // share of frames settled light rests, glass reflections, water absorption, reflections are averaged over frames
    float4 p13;         // x 1 = MetalFX denoises bounce and lamp light, y 1 = exclusive lighting
};

// Sky, weather and camera effects; mirrors MetalRT.fillCine
struct Cine {
    float4x4 invViewProj;   // camera at the origin
    float4x4 prevViewProj;
    float4 cam;      // x and z in blocks (wrapped every 8192), y altitude, w frame index
    float4 moved;    // since the last frame, w 1 = drop history
    float4 sun;      // direction, also below the horizon, w 1 = sun and moon are shown
    float4 moon;     // direction, share of the face that is lit
    float4 light;    // direction of whichever lights the world, w strength of cloud shadows
    float4 sky;      // on, haze, sun glow, exposure
    float4 cloud;    // on, cover, base altitude, thickness
    float4 quality;  // cloud steps, cloud light steps, stars, last frame's depth is usable
    float4 wind;     // cloud drift x and z, rise, seconds
    float4 weather;  // how overcast, storm, lightning
    float4 night;    // darkness, cos and sin of the star angle, side of the moon that is lit
    float4 fog;      // on, density per block, falloff height, steps
    float4 haze;     // traced shafts, aerial density per block, distance where the world ends, eye in open air
    float4 lens;     // depth of field, focus distance, motion blur, colour fringe
    float4 film;     // grain, flare, highlights, sky lights the world
    float4 grade;    // on, temperature, tint, shadows
    float4 surf;     // wet ground, settled snow, what falls everywhere (0 by climate, 1 rain, 2 snow), 1 = snow lies everywhere
    float4 fall;     // rain, snow, layers of drops
    float4 rainAt;   // camera among the falling drops, which stand still in their own frame (wrapped every 256)
    float4 snowAt;
    float4 gust;     // wind x and z, fall speed of rain and of snow, blocks per second
    float4 bolt;     // where lightning struck, from the camera; w its strength now
    float4 air;      // camera within the climate grid, in blocks
    uint4 kinds[4];  // climate grid: 16 x 16 columns of 16 blocks, two bits each, 0 dry, 1 rain, 2 snow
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

// share of rain (x) and snow (y) in the climate of a point given from the camera, blended across borders
static float2 climate(constant Cine& k, float3 rel) {
    float2 at = clamp((k.air.xy + rel.xz) / 16 - 0.5, 0.0, 14.99), f = smoothstep(0.1, 0.9, fract(at)), sum = 0;
    for (int i = 0; i < 4; i++) {
        int2 o = int2(i & 1, i >> 1), q = int2(at) + o;
        uint kind = k.kinds[q.y >> 2][q.y & 3] >> (q.x * 2) & 3;
        sum += (o.x ? f.x : 1 - f.x) * (o.y ? f.y : 1 - f.y) * float2(kind == 1, kind == 2);
    }
    return sum;
}

// how wet (x) and how snowed over (y) open ground is there
static float2 groundAt(constant Cine& k, float3 rel) {
    if (k.surf.x <= 0 && k.surf.y <= 0) return 0;
    float2 c = climate(k, rel);
    return k.surf.xy * float2(k.surf.z == 1 || k.surf.w > 0.5 ? 1 : c.x, k.surf.w > 0.5 ? 1 : c.y);
}

struct Quad {
    uint albedo;  // rgb8, then vanilla's light in front of the face: block in the low four bits, sky in the high
    uint props;   // roughness, metal (below 0.5: reflectance F0), emission,
                  // flags (bit0 water, bits1-3 face, 4 leaves, 5 glass, 6 see-through ice, 7 in the light list)
};

struct Lamp {
    float4 pos;  // xyz in mesh space, w range
    float4 col;  // rgb times strength, w 1 if carried by an entity
};

// One block face of the world: the light that arrives there. Rays that land on it read this instead of tracing on.
struct Cell {
    atomic_uint key;      // 0 = free
    atomic_uint n;        // samples added since the last resolve
    atomic_uint sum[4];   // fixed point: indirect rgb, sun visibility
    packed_half4 light;   // resolved average of the same
    float count;          // samples behind it
    uint seen;            // frame of the last sample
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
    bool water, leaves, glass, ice, listed, plant;
    uint face, lightmap;
};

constant float3 FACE_N[6] = {float3(0, -1, 0), float3(0, 1, 0), float3(0, 0, -1),
                             float3(0, 0, 1), float3(-1, 0, 0), float3(1, 0, 0)};

// Quads are sorted into structures by kind, so a ray skips water or glass without ever touching it.
constant uint SOLID = 1, GLASS = 2, WATER = 4;

static Hit trace(Scene s, float3 o, float3 d, float maxT, uint mask) {
    Hit h = {};
    h.t = maxT;
    intersector<triangle_data, instancing> it;
    it.assume_geometry_type(geometry_type::triangle);
    it.force_opacity(forced_opacity::opaque);
    auto r = it.intersect(ray(o, d, 0.001, maxT), s.accel, mask);
    if (r.type == intersection_type::none) return h;
    Quad q = s.quads[r.user_instance_id + r.primitive_id / 2];
    float4 m = unpack_unorm4x8_to_float(q.props);
    uint flags = q.props >> 24;
    h.hit = true;
    h.t = r.distance;
    h.face = (flags >> 1) & 7;
    h.plant = h.face == 6;
    if (h.plant) h.face = 1;
    h.n = FACE_N[h.face];
    h.albedo = unpack_unorm4x8_to_float(q.albedo).rgb;
    h.lightmap = q.albedo >> 24;
    h.rough = m.x;
    h.metal = m.y;
    h.emit = m.z;
    h.water = (flags & 1) != 0;
    h.leaves = (flags & 16) != 0;
    h.glass = (flags & 32) != 0;
    h.ice = (flags & 64) != 0;
    h.listed = (flags & 128) != 0;
    if (h.water) {  // the mesher stores the slope where other blocks have these two
        float2 slope = (m.xy * 255 - 127) / 127;
        h.rough = 0.03;
        h.metal = 0.02;
        if (h.face == 1) h.n = normalize(float3(-slope.x, 1, -slope.y));
    }
    return h;
}

// for ambient and leaf shading, where grass and flowers must not count as blocks; clearPath still sees their shadows
static Hit tracePastPlants(Scene s, float3 o, float3 d, float maxT) {
    Hit h = trace(s, o, d, maxT, SOLID);
    for (int i = 0; i < 4 && h.hit && h.plant; i++) {
        float past = h.t + 0.002;
        h = trace(s, o + d * past, d, max(maxT - past, 0.002), SOLID);
        h.t += past;
    }
    if (h.plant) h.hit = false;
    return h;
}

// nothing solid in the way
static bool clearPath(Scene s, float3 o, float3 d, float maxT) {
    intersector<triangle_data, instancing> it;
    it.assume_geometry_type(geometry_type::triangle);
    it.force_opacity(forced_opacity::opaque);
    it.accept_any_intersection(true);
    return it.intersect(ray(o, d, 0.001, maxT), s.accel, SOLID).type == intersection_type::none;
}

// what rain and snow do to a surface that a ray found; it must see straight up
static void weathered(constant Cine& k, float3 rel, thread Hit& h) {
    if ((k.surf.x <= 0 && k.surf.y <= 0) || h.lightmap >> 4 < 15 || h.water || h.emit > 0) return;
    float2 g = groundAt(k, rel);
    if (h.face != 1) g.y = 0;
    if (h.metal < 0.5) h.albedo *= 1 - 0.3 * g.x * (1 - g.y);
    h.albedo = mix(h.albedo, float3(0.84, 0.87, 0.92), g.y);
}

// how far a point in mesh space is above the highest block of its column; the map follows the camera
static float aboveRoof(constant Uniforms& u, texture2d<float, access::read> roof, float3 p) {
    float2 d = abs(p.xz - u.camOff.xz);
    if (max(d.x, d.y) > 61) return 0;
    return p.y + u.info.z - roof.read(uint2((int2(floor(p.xz)) + int2(u.info.yw)) & 127)).r;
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

static bool hitsEntity(primitive_acceleration_structure entities, float3 o, float3 d, float maxT = 96) {
    intersector<triangle_data> it;
    it.assume_geometry_type(geometry_type::triangle);
    it.force_opacity(forced_opacity::opaque);
    it.accept_any_intersection(true);
    return it.intersect(ray(o, d, 0.001, maxT), entities).type != intersection_type::none;
}

constant uint CELLS = 1 << 18;  // matches the 512 x 512 threads resolveKernel runs with

static uint cellKey(constant Uniforms& u, float3 p, Hit h) {
    float3 q = p - h.n * 0.02;
    int3 c = int3(floor(q)) + int3(u.info.yzw);  // the block behind the face
    // the lower tread of a stair is lit differently from the upper: it takes the one spare face code
    bool halfway = (h.face == 1 && fract(q.y) < 0.5) || (h.face == 0 && fract(q.y) >= 0.5);
    return uint(c.x & 1023) | uint(c.z & 1023) << 10 | uint(c.y & 511) << 20 | (halfway ? 7u : h.face + 1) << 29;
}

static int findCell(device Cell* cells, uint key, bool add) {
    uint at = hash(key);
    int empty = -1;
    for (uint i = 0; i < 4; i++) {
        uint c = (at + i) & (CELLS - 1), k = atomic_load_explicit(&cells[c].key, memory_order_relaxed);
        if (k == key) return c;
        if (k == 0 && empty < 0) empty = c;
    }
    if (!add || empty < 0) return -1;
    uint found = 0;
    if (atomic_compare_exchange_weak_explicit(&cells[empty].key, &found, key, memory_order_relaxed, memory_order_relaxed)
        || found == key) return empty;
    return -1;
}

struct Bound {  // everything lighting needs, handed down as one
    constant Uniforms& u;
    Scene s;
    primitive_acceleration_structure entities;
    device Cell* cells;
    const device Lamp* lamps;
    constant Cine& cine;
    texture2d<float, access::sample> skyMap;
};

static bool sunUp(constant Uniforms& u) { return u.sunColor.w > 0.5; }

static float sunAt(Bound b, float3 p, float3 n) {
    return sunUp(b.u) && dot(n, b.u.sunDir.xyz) > 0 && clearPath(b.s, p, b.u.sunDir.xyz, 256) ? 1 : 0;
}

// Direct light from the list. Each sample picks one source in proportion to what it would give here (weighted
// reservoir), then checks it with one shadow ray, so the cost stays the same for 1 source or 256.
// flat_: foliage and entities, lit from any side.
static float3 lampLight(Bound b, float3 p, float3 n, bool flat_, int samples, thread uint& seed) {
    int count = int(b.u.p11.x);
    samples = min(samples, 4);
    int pick[4] = {-1, -1, -1, -1};
    float3 light[4];
    float total = 0, weight[4];
    for (int i = 0; i < count; i++) {
        float4 at = b.lamps[i].pos;
        float3 to = at.xyz - p;
        float d2 = length_squared(to), range2 = at.w * at.w;
        if (d2 >= range2) continue;
        float window = 1 - d2 * d2 / (range2 * range2);
        float facing = flat_ ? 0.7 : saturate((dot(n, to) / sqrt(max(d2, 1e-4)) + 0.15) / 1.15);
        float3 c = b.lamps[i].col.rgb * (facing * window * window * 1.6 / (1 + d2 * 0.1));
        float w = max3(c.x, c.y, c.z);
        if (w < 0.004) continue;
        total += w;
        for (int k = 0; k < samples; k++)
            if (rnd(seed) * total <= w) {
                pick[k] = i;
                light[k] = c;
                weight[k] = w;
            }
    }
    float3 sum = 0;
    for (int k = 0; k < samples; k++) {
        if (pick[k] < 0) continue;
        Lamp l = b.lamps[pick[k]];
        // a random point of the flame, not its centre: shadows get a soft edge that widens with distance
        float3 to = l.pos.xyz + (float3(rnd(seed), rnd(seed), rnd(seed)) - 0.5) * 0.35 - p;
        float d = length(to);
        float3 dir = to / max(d, 1e-4);
        Hit h = trace(b.s, p, dir, d, SOLID);
        if (h.hit && !(h.emit > 0 && d - h.t < 4)) continue;  // a source cluster does not block itself (cells are 4 wide)
        // carried lights sit inside their carrier, so only blocks shadow them
        if (l.col.w < 0.5 && d > 0.8 && hitsEntity(b.entities, p, dir, d - 0.6)) continue;
        sum += light[k] * (total / weight[k]);
    }
    return sum / samples * b.u.p4.y;
}

// Light leaving a surface that a ray found, given what arrives there.
static float3 leaving(Bound b, float3 p, Hit h, float4 arriving) {
    // a listed source is already counted by lampLight, except past the distance where the list was cut off
    bool counted = h.listed && b.u.p11.x > 0 && distance(p, b.u.camOff.xyz) < b.u.p11.z;
    float sun = arriving.a * max(dot(h.n, b.u.sunDir.xyz), 0.0);
    return h.albedo * ((counted ? 0 : h.emit * 4 * b.u.p4.y) + arriving.rgb + b.u.sunColor.rgb * sun);
}

// One new sample of the light arriving at a face: sun, one listed light, and one ray onwards. That ray reads the
// face it lands on, so light keeps bouncing from frame to frame at the price of one bounce.
static float4 gather(Bound b, float3 p, float3 n, thread uint& seed) {
    float4 got = float4(lampLight(b, p, n, false, 1, seed), sunAt(b, p, n));
    if (b.u.p0.x > 1) {
        float3 rd = cosineDir(n, float2(rnd(seed), rnd(seed)));
        Hit h = trace(b.s, p, rd, 32, SOLID);
        if (!h.hit) got.rgb += sky(b.u, b.cine, b.skyMap, rd);
        else {
            float3 q = p + rd * h.t;
            weathered(b.cine, q - b.u.camOff.xyz, h);
            int at = findCell(b.cells, cellKey(b.u, q, h), false);
            float4 there = at >= 0 && b.cells[at].count >= 4 ? float4(half4(b.cells[at].light))
                                                             : float4(0, 0, 0, sunAt(b, q + h.n * 0.01, h.n));
            got.rgb += leaving(b, q, h, there);
        }
    }
    got.rgb *= min(1.0, 3 / max(max3(got.r, got.g, got.b), 1e-4));  // no fireflies, and the hue stays
    return got;
}

// The light arriving at a face a ray found: remembered if known, measured if not. A share of lookups measures
// anyway, which keeps the memory current when blocks, lamps or the sun change.
static float4 arrivingAt(Bound b, float3 p, Hit h, bool2 measure, thread uint& seed) {
    int at = findCell(b.cells, cellKey(b.u, p, h), true);
    float count = at >= 0 ? b.cells[at].count : 0;
    float4 known = count >= 4 ? float4(half4(b.cells[at].light)) : float4(0);
    if (count >= 4 && !(count < 32 ? measure.x : measure.y)) return known;
    float4 fresh = gather(b, p + h.n * 0.01, h.n, seed);
    if (at >= 0 && all(isfinite(fresh))) {
        device Cell& c = b.cells[at];
        for (int i = 0; i < 4; i++) atomic_fetch_add_explicit(&c.sum[i], uint(fresh[i] * 1024 + 0.5), memory_order_relaxed);
        atomic_fetch_add_explicit(&c.n, 1, memory_order_relaxed);
    }
    return count >= 4 ? known : fresh;
}

// more pixels meet the same faces more often: keep the number of measurements a frame about the same
static float refreshShare(uint pixels) { return clamp(12000.0 / pixels, 0.02, 0.125); }

// Whether to measure faces seen for a short (x) and for a long time (y). Whole 8x8 groups decide as one: the GPU runs them
// in step, so a single pixel that measures makes all the others wait.
static bool2 measuring(constant Uniforms& u, uint2 id, float share, uint salt) {
    uint seed = hash(id.x / 8 + hash(id.y / 8 + hash(uint(u.camOff.w) + salt)));
    return rnd(seed) < float2(0.5, share);
}

// Folds this frame's samples into each face's average and frees faces no ray has met for a while.
kernel void resolveKernel(constant Uniforms& u [[buffer(0)]], device Cell* cells [[buffer(6)]],
                          uint2 id [[thread_position_in_grid]]) {
    device Cell& c = cells[id.y * 512 + id.x];
    uint frame = uint(u.camOff.w), n = atomic_load_explicit(&c.n, memory_order_relaxed);
    bool drop = u.prevCamOff.w > 0.5;
    if (!drop && atomic_load_explicit(&c.key, memory_order_relaxed) == 0) return;
    if (!drop && n == 0 && ((frame - c.seen) & 0xffff) < 300) return;
    if (drop || n == 0) {
        atomic_store_explicit(&c.key, 0, memory_order_relaxed);
        c.count = 0;
        c.light = packed_half4(half4(0));
    } else {
        float4 mean;
        for (int i = 0; i < 4; i++) mean[i] = float(atomic_load_explicit(&c.sum[i], memory_order_relaxed)) / 1024 / n;
        float total = min(c.count + n, 64.0);  // short enough that a placed torch shows within a second or two
        c.light = packed_half4(half4(mix(float4(half4(c.light)), mean, min(n / total, 1.0))));
        c.count = total;
        c.seen = frame;
    }
    for (int i = 0; i < 4; i++) atomic_store_explicit(&c.sum[i], 0, memory_order_relaxed);
    atomic_store_explicit(&c.n, 0, memory_order_relaxed);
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

// One thing that hit a fluid. Everything it causes is a function of its age, so nothing is simulated or stored.
struct FluidEvent {
    float4 pos;   // surface point in mesh space, cavity radius
    float4 a;     // age, splash height, kind (0 water, 1 lava, 2 steam), seed
    float4 b;     // horizontal direction, slant, sky light
    float4 c;     // droplets, droplet radius, ring height, lifetime
    float4 d;     // ring speed, ring length, breakup, block light
};
// Mirrors Fluids.send
struct Fluids {
    float4 info;  // events, bubble sizes, heat haze, lava deformation
    float4 more;  // ripples, splash style (0 droplets, 1 ring, 2 both), water splash on, lava splash on
    FluidEvent ev[16];
};

// Rings of every water impact at a point of the surface, added up: x height, yz slope, w froth.
static float4 ripples(constant Fluids& f, float3 p) {
    float4 sum = 0;
    for (int i = 0; i < int(f.info.x); i++) {
        constant FluidEvent& e = f.ev[i];
        if (e.a.z == 1 || abs(p.y - e.pos.y) > 0.7) continue;
        float2 d = p.xz - e.pos.xz;
        float t = e.a.x, R = e.pos.w, len = e.d.y;
        d -= e.b.xy * dot(d, e.b.xy) * e.b.z * 0.45;  // a skimming hit leaves an oval
        float r = length(d), front = R + e.d.x * t;
        float fade = saturate(1 - t / e.c.w);
        // most impacts are too far off or too old to show at this pixel
        bool ring = f.more.x > 0.5 && e.c.z * fade * fade > 0.002 && r < front + len && r > front - 8 * len;
        bool bowlHere = r < 4 * R + 0.1 && t < 6;
        if (!ring && !bowlHere) continue;
        float2 out = d / max(r, 1e-3);
        if (ring) {
            float env = smoothstep(front + len, front - 0.5 * len, r) * exp(-max(front - r, 0.0) / (2.5 * len));
            float amp = e.c.z * fade * fade * env / sqrt(1 + r / max(R, 0.1)) * smoothstep(0.0, 0.2, t);
            float k = 2 * M_PI_F / len, phase = k * (r - front);
            sum.x += amp * cos(phase);
            sum.yz -= out * amp * k * sin(phase);
        }
        if (!bowlHere) continue;
        // the cavity falls shut, overshoots and rings out
        float w = sqrt(9.81 / max(R, 0.15)), q = R * R + 1e-3;
        float bowl = -0.3 * min(R, 1.2) * exp(-r * r / q) * cos(w * t) * exp(-t * w * 0.45);
        sum.x += bowl;
        sum.yz -= out * bowl * 2 * r / q;
        sum.w += e.d.z * exp(-r * r / (q * (1.8 + 1.5 * t))) * exp(-t / (0.3 + 0.6 * R)) * saturate(R * 2);
    }
    return sum;
}

static float hash1(float2 c, float k) { return fract(sin(dot(c, float2(12.9898, 78.233)) + k * 37.719) * 43758.547); }

// Lava at a point of its surface: x height, yz slope, w how much fresh melt shows. Thick: it sags, bulges and creeps back.
static float4 lavaShape(constant Fluids& f, float3 p, float2 world, float time, float dist) {
    float4 sum = 0;
    for (int i = 0; i < int(f.info.x); i++) {
        constant FluidEvent& e = f.ev[i];
        if (e.a.z == 0 || abs(p.y - e.pos.y) > 0.8) continue;
        float2 d = p.xz - e.pos.xz;
        d -= e.b.xy * dot(d, e.b.xy) * e.b.z * 0.45;
        float t = e.a.x, R = e.pos.w, r = length(d);
        if (r > 4 * R + 2) continue;
        float2 out = d / max(r, 1e-3);
        float hold = (1 - exp(-t / 0.18)) * exp(-t / 2.2) * saturate((e.c.w - t) * 0.5);
        if (e.a.z == 2) {  // quenched by water: a dark skin that heals
            sum.w -= 1.5 * exp(-r * r / 0.8) * exp(-t / 1.5);
            continue;
        }
        float q = R * R * 0.8 + 1e-3, dip = -0.55 * R * hold * exp(-r * r / q);
        float at = 1.35 * R + 0.35 * t, wide = 0.45 * R + 0.12 * t + 0.02, x = (r - at) / wide;
        float rim = 0.3 * R * hold * exp(-x * x);  // one heavy wave, creeping outwards
        sum.x += dip + rim;
        sum.yz += out * (-dip * 2 * r / q - rim * 2 * x / wide);
        sum.w += 1.3 * hold * exp(-r * r / (3 * q)) * saturate(R * 3) + rim * 0.8;
    }
    for (int s = 0; s < int(f.info.y) && dist < 48; s++) {
        float size = s ? 0.7 : 1.9;
        float2 g = world / size, c0 = floor(g - 0.5);  // no bubble reaches past the nearest four cells
        for (int k = 0; k < 4; k++) {
            float2 c = c0 + float2(k & 1, k >> 1);
            float period = mix(3.0, 11.0, hash1(c, 1)), clock = time / period + hash1(c, 2), turn = floor(clock);
            float2 id = c + fmod(turn, 61.0) * 7.0;  // another place and size each time
            if (hash1(id, 3) > (s ? 0.55 : 0.4)) continue;  // quiet patches
            float R = size * mix(0.1, 0.27, hash1(id, 4));
            float2 d = world - (c + 0.3 + 0.4 * float2(hash1(id, 5), hash1(id, 6))) * size;
            float r = length(d), age = fract(clock) * period, grow = mix(0.8, 1.8, hash1(id, 7));
            if (r > 1.8 * R || age > grow + 1.4) continue;
            float2 out = d / max(r, 1e-3);
            if (age < grow) {  // a dome swells, faster and faster
                float up = age / grow, now = R * (0.35 + 0.65 * up), in = saturate(1 - r * r / (now * now));
                sum.x += now * 0.7 * up * sqrt(in);
                if (in > 0) sum.yz -= out * r / now * 0.8 * up / sqrt(in + 0.12);
                sum.w += in > 0 ? 0.45 * up * up * (1 - in) : 0.0;  // thin and bright at its foot
            } else {  // and tears: a glowing hole that closes slowly
                float after = age - grow, close = exp(-after / 0.4), x = (r - R * (1 + 0.6 * after)) / (0.3 * R);
                float lip = 0.25 * R * close * exp(-x * x);
                sum.x += lip;
                sum.yz -= out * lip * 2 * x / (0.3 * R);
                sum.w += 1.6 * close * smoothstep(1.1 * R, 0.4 * R, r);
            }
        }
    }
    sum.xyz *= f.info.w;
    return sum;
}

// glow of melt from cold crust (0) to fresh (1), display-ready
static float3 molten(float heat) {
    heat = saturate(heat);
    return mix(mix(float3(0.10, 0.025, 0.02), float3(0.85, 0.16, 0.02), smoothstep(0.0, 0.45, heat)),
               float3(1.0, 0.80, 0.32), smoothstep(0.4, 1.0, heat));
}

static bool lavaColor(float3 albedo) { return all(abs(albedo - float3(1, 0.345, 0.031)) < 0.02); }  // from Materials
static bool isLava(float4 geom, float4 mat) { return geom.w >= 0 && length_squared(geom.xyz) > 12 && lavaColor(mat.rgb); }

constant float CELL = 0.5;  // blocks per water simulation cell; 512 cells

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
    grad *= strength * saturate(1 - dist / 128);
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
        Hit h = trace(sc, float3(rel.x + u.camOff.x, u.p10.y, rel.y + u.camOff.z), float3(0, -1, 0), 0.8, SOLID | WATER);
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
    map.write(float4(trace(s, o, -u.sunDir.xyz, 512, SOLID).t), id);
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

// where water stands on level ground, 0 to 1
static float puddleAt(constant Uniforms& u, float3 p, float wet) {
    float2 at = p.xz + u.p6.xy;
    float n = vnoise(at, int2(97, 103), 0) * 0.65 + vnoise(at, int2(331, 307), 0) * 0.35;
    return smoothstep(0.0, 0.14, n - mix(0.85, 0.46, wet));
}

// Rings that drops leave on standing water: slope in xy, crest in z.
static float3 rings(float2 p, float seconds, float amount) {
    float3 sum = 0;
    for (int i = 0; i < 2; i++) {
        float2 q = p * (i ? 1.9 : 1.4) + i * 7.3, c = floor(q);
        uint h = hash(uint(int(c.x) + 4096) + hash(uint(int(c.y) + 4096) + i));
        float age = seconds * 1.6 + float(h & 255) / 256;
        h = hash(h + uint(age));  // another spot every time
        age = fract(age);
        if (float(h & 255) / 255 > amount) continue;
        float2 d = q - c - 0.5 - (float2(h >> 8 & 255, h >> 16 & 255) / 255 - 0.5) * 0.4;
        float r = length(d), off = r - age * 0.32, wave = sin(off * 45) * exp(-abs(off) * 22) * (1 - age);
        sum += float3(d / max(r, 1e-3) * wave, max(wave, 0.0));
    }
    return sum;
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
    // ground distance: height alone must not switch the effects off
    if (length(unproject(u, uv, d).xz) <= 0.97 * u.p4.w) return false;
    // water writes no depth: the floor being out of range says nothing about the surface above it
    float3 look = normalize(unproject(u, uv, d));
    Hit top = {};
    if (u.p5.x > 0.5 && u.p2.x > 0.5 && u.p5.w < 0.5 && look.y < 0)
        top = trace(s, u.camOff.xyz, look, 0.97 * u.p4.w / max(length(look.xz), 0.1), SOLID | WATER);
    return !(top.hit && top.water);
}

static Surface surfaceAt(constant Uniforms& u, Scene s, constant Cine& k, texture2d<float, access::read> roof, depth2d<float, access::read> depthTex, int2 c, float d) {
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
    Hit surf = trace(s, u.camOff.xyz, v, dist + slack, seeWater ? SOLID | WATER : SOLID);
    // the raster drew past this block: a hole in leaves, a fence or a trapdoor. Look through it too.
    for (int i = 0; i < 4 && surf.hit && !surf.water && !surf.ice && !(surf.emit > 0 && lavaColor(surf.albedo)) && surf.t < dist - slack; i++) {
        float past = surf.t + 0.002;
        surf = trace(s, u.camOff.xyz + v * past, v, max(dist + slack - past, 0.002), seeWater ? SOLID | WATER : SOLID);
        surf.t += past;
    }
    if (surf.hit && (surf.water || surf.ice || (surf.emit > 0 && lavaColor(surf.albedo))) && surf.t < dist - 0.05) {
        dist = surf.t;
        p = u.camOff.xyz + v * dist;
        n = dot(surf.n, v) > 0 ? -surf.n : surf.n;
    } else if (surf.hit && abs(surf.t - dist) < slack) {
        p = u.camOff.xyz + v * surf.t;
        n = dot(surf.n, v) > 0 ? -surf.n : surf.n;
    } else {  // not in the traced scene at that depth (entities, cut-out leaves)
        surf = trace(s, p + n * (eps + 0.05), -n, eps + 0.2, SOLID | WATER);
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
    // rain: a film of water smooths what faces the open sky, standing in puddles here and there; snow is dull
    if ((k.surf.x > 0 || k.surf.y > 0) && surf.hit && !foliage && !surf.water && metal < 0.5) {
        float2 g = groundAt(k, p - u.camOff.xyz);
        if (n.y > 0.7 && aboveRoof(u, roof, p) > -0.06) {
            bool soaks = surf.albedo.g > 1.15 * max(surf.albedo.r, surf.albedo.b);  // shortcut: green means grass, which soaks up all but its puddles; needs a material flag for other green blocks
            rough = mix(rough, min(rough, mix(soaks ? 0.75 : 0.45, 0.05, puddleAt(u, p, g.x))), saturate(g.x * 1.5));
            rough = mix(rough, 0.95, g.y);
        } else if (abs(n.y) < 0.3 && aboveRoof(u, roof, p + n * 0.3) > 0) rough = mix(rough, min(rough, 0.6), g.x);
    }
    return {surf, p, n, v, dist, eps, rough, metal, albedo, foliage};
}

// How much of the sun's disc is seen: several rays across it, all blocked is umbra, some blocked is penumbra.
// steady: the same rays every frame and pixel, for a pass that has no noise filter behind it.
static float sunSeen(constant Uniforms& u, Scene s, primitive_acceleration_structure entities, float3 from, float3 base,
                     bool onBlock, bool foliage, bool distant, bool steady, thread uint& seed) {
    float3 sd = u.sunDir.xyz, side, up;
    sunBasis(sd, side, up);
    // p1.z 1 is the real sun: a disc 0.265 degrees in radius
    float spread = foliage ? 0 : u.p1.z * 0.00463, spin = steady ? 0 : rnd(seed) * 6.2831853;
    int count = distant || spread == 0 ? 1 : int(u.p8.z);
    float lit = 0;
    for (int i = 0; i < count; i++) {
        int k = (i * (count / 2 + 1)) % count;  // consecutive rays land far apart
        float radius = spread * sqrt((k + (steady ? 0.5 : rnd(seed))) / count), turn = spin + k * 2.399963;
        float3 d = normalize(sd + (side * cos(turn) + up * sin(turn)) * radius);
        float v;
        if (foliage) {
            // leaves close above only dim foliage: full shadow speckles, none leaves the lower blocks lit
            Hit block = tracePastPlants(s, from, d, distant ? 768 : 256);
            v = !block.hit ? 1 : block.leaves ? mix(0.35, 0.75, saturate(block.t / 12)) : 0;
        } else v = clearPath(s, from, d, distant ? 768 : 256) ? 1 : 0;  // anything in the way will do
        // from the surface itself, so feet stay attached to their shadow
        if (v > 0 && hitsEntity(entities, base + d * (onBlock ? 0.0 : 0.15), d)) v = 0;
        lit += v;
        // fully lit or fully dark: not an edge, stop early (steady rays keep going, or the edge would have holes)
        if (!steady && i == 1 && count > 2 && (lit == 0 || lit == 2)) {
            count = 2;
            break;
        }
    }
    return lit / count;
}

kernel void traceKernel(constant Uniforms& u [[buffer(0)]], instance_acceleration_structure accel [[buffer(1)]],
                        const device Quad* quads [[buffer(3)]],
                        depth2d<float, access::read> depthTex [[texture(0)]],
                        texture2d<float, access::read> smap [[texture(1)]],
                        texture2d<float, access::write> outLight [[texture(2)]],  // gi rgb, ao; ao -1: no new light
                        texture2d<float, access::write> outRefl [[texture(3)]],   // direct light from lamps, sun visibility
                        texture2d<float, access::write> outGeom [[texture(4)]],   // normal, distance
                        texture2d<float, access::write> outMat [[texture(5)]],    // albedo, reflectivity
                        texture2d<float, access::read> color [[texture(6)]],
                        texture2d<float, access::sample> field [[texture(7)]],
                        primitive_acceleration_structure entities [[buffer(4)]],
                        device Cell* cells [[buffer(6)]], const device Lamp* lamps [[buffer(7)]],
                        texture2d<float, access::read> hMoments [[texture(8)]],
                        texture2d<float, access::read> hGeom [[texture(9)]],
                        constant Cine& cine [[buffer(8)]], texture2d<float, access::sample> skyMap [[texture(10)]],
                        texture2d<float, access::read> roof [[texture(11)]],
                        uint2 id [[thread_position_in_grid]]) {
    Scene s = {accel, quads};
    Bound b = {u, s, entities, cells, lamps, cine, skyMap};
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
    Surface at = surfaceAt(u, s, cine, roof, depthTex, c, d);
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
    int samples = int(u.p0.y), bounces = int(u.p0.x), stride = samples;
    bool rest = false;  // this frame only geometry and sun are new here, the rest of the light is last frame's
    if (u.prevCamOff.w < 0.5 && u.p4.z > 0) {
        // where the picture has settled one ray keeps it so; the full count goes where it is new or noisy
        float3 was = p - u.prevCamOff.xyz;
        float4 clip = u.prevViewProj * float4(was, 1);
        float2 at_ = clip.xy / clip.w * 0.5 + 0.5;
        if (clip.w > 0 && all(at_ > 0) && all(at_ < 1)) {
            uint2 q = uint2(at_ * size);
            float4 m = hMoments.read(q);
            if (abs(hGeom.read(q).w - length(was)) < 0.03 * dist + 0.1 && m.x >= 12)
                samples = max(m.z - m.y * m.y, 0.0) < 0.04 * m.y * m.y + 1e-3 || m.x >= 32 ? 1 : (samples + 1) / 2;
            // whole 8x8 groups rest in turn, see reflectKernel
            rest = u.p13.x < 0.5 && cine.bolt.w <= 0 && m.x >= 32 && abs(hGeom.read(q).w - length(was)) < 0.02 * dist + 0.05 && dot(normalize(hGeom.read(q).xyz), n) > 0.9
                && fract(52.9829189 * fract(dot(float2(id / 8), float2(0.06711056, 0.00583715))) + u.camOff.w * 0.61803399) < u.p12.x;
        }
    }
    bool2 refresh = measuring(u, id, refreshShare(outLight.get_width() * outLight.get_height()), 0);
    float3 gi = 0;
    float ao = 0;
    bool unlit = foliage || distant || rest || (bounces == 0 && u.p0.w <= 0);  // nothing asked for: no rays
    for (int i = 0; i < (unlit ? 0 : samples); i++) {
        float index = float(uint(u.camOff.w) % 4096 * uint(stride) + uint(i));
        float3 rd = cosineDir(n, fract(shift + index * float2(0.7548776662, 0.5698402909)));
        Hit h = tracePastPlants(s, o, rd, 32);
        float through = 1;
        if (h.hit && h.leaves && dot(h.n, rd) > 0) {  // started inside the leaf block next door, like a log in a canopy
            through = 0.5;  // the leaves skipped here still hide half of what is behind them
            float past = h.t + 0.002;
            h = tracePastPlants(s, o + rd * past, rd, 32 - past);
            h.t += past;
        }
        ao += max(h.hit ? saturate(1 - h.t / u.p0.z) : 0.0, 1 - through);
        if (bounces == 0) continue;
        if (!h.hit) {
            gi += sky(u, cine, skyMap, rd) * through;
            continue;
        }
        weathered(cine, o + rd * h.t - u.camOff.xyz, h);
        float3 hp = o + rd * h.t, got = leaving(b, hp, h, arrivingAt(b, hp, h, refresh, seed));
        gi += got * through * min(1.0, 3 / max(max3(got.x, got.y, got.z), 1e-4));  // a tiny bright source must not leave fireflies
    }
    gi /= samples;
    ao = 1 - ao / samples * u.p0.w;
    if ((foliage || distant) && bounces > 0) gi = sky(u, cine, skyMap, n);  // what open ground gets, so plants don't look darker
    if (foliage && !distant && bounces > 0) {  // but in or under a canopy most of the sky is hidden
        Hit above = tracePastPlants(s, p + float3(0, 0.05, 0), float3(0, 1, 0), 12);
        if (above.hit && above.leaves) {
            float open = mix(0.45, 1.0, saturate(above.t / 12));
            gi *= open;
            ao *= open;
        }
    }

    float sun = 1;
    int mode = int(u.p1.y);
    if (mode != 0 && u.sunColor.w > 0.5) {
        float3 sd = u.sunDir.xyz;
        float3 from = foliage ? p + sd * 0.9 : o;  // foliage skips its own block
        if (!foliage && dot(n, sd) <= 0) sun = 0;
        else if (mode == 1) sun = shadowFromMap(u, smap, from - u.camOff.xyz, max(dot(n, sd), 0.2));
        else {
            sun = sunSeen(u, s, entities, from, p + n * eps, surf.hit, foliage, distant, false, seed);
        }
        // the shadow map only knows blocks
        if (mode == 1 && sun > 0 && hitsEntity(entities, p + n * eps + sd * (surf.hit ? 0.0 : 0.15), sd)) sun = 0;
    }

    float3 lamp = 0;
    if (sun > 0 && mode != 0 && sunUp(u) && !distant && u.p8.w > 0.5) {
        // behind stained glass the sun counts as a coloured lamp; clear glass has no colour and lets it pass
        Hit pane = trace(s, o, u.sunDir.xyz, 256, GLASS);
        if (pane.hit) {
            float3 through = mix(float3(1), pane.albedo, 0.85);
            if (min3(through.x, through.y, through.z) < 0.98) {
                lamp = u.sunColor.rgb * through * sun * (foliage ? 0.7 : max(dot(n, u.sunDir.xyz), 0.0));
                sun = 0;
            }
        }
    }

    if (surf.hit && surf.emit > 0) {  // light sources are not shaded
        sun = 1;
        ao = 1;
        gi = 0;
        lamp = 0;
        rest = false;
    } else if (u.p11.x > 0 && !rest) {
        lamp += lampLight(b, o, n, foliage, samples < stride ? 1 : int(u.p11.y), seed);
        lamp *= min(1.0, 4 / max(max3(lamp.x, lamp.y, lamp.z), 1e-4));
    }

    if (cine.bolt.w > 0 && !distant) {  // lightning: a tall thin lamp, checked with one shadow ray somewhere along it
        float3 to = cine.bolt.xyz + u.camOff.xyz + float3(0, 4 + 50 * rnd(seed), 0) - o;
        float d = length(to), facing = foliage ? 0.6 : saturate(dot(n, to / d));
        if (facing > 0 && clearPath(s, foliage ? o + to / d : o, to / d, min(d - 1, 256.0)))
            lamp += float3(0.8, 0.87, 1) * (cine.bolt.w * facing * 2.2 / (1 + d * d / 6400));
    }

    bool water = surf.hit && surf.water && u.p5.x > 0.5 && u.p5.w < 0.5;
    // roughness for the composite; 1 means no reflection
    bool shiny = u.p2.x > 0.5 && (water || (!surf.water && u.p2.z > 0.5 && !foliage));

    if (surf.hit && surf.leaves && sun > 0 && u.sunColor.w > 0.5)  // sunlight shining through leaves
        gi += u.sunColor.rgb * sun * pow(saturate(dot(v, u.sunDir.xyz)), 3.0) * 0.6 * u.p7.w;  // tinted by the leaf texture

    outLight.write(rest ? float4(0, 0, 0, -1) : float4(finite(gi), ao), id);
    outRefl.write(float4(finite(lamp), sun), id);
    // the normal's length tags the material: 2 water, 3 metal, 4 glowing, below 1.5 plain with F0 = length - 1
    float tag = water ? 2 : surf.hit && surf.emit > 0 ? 4 : surf.hit && metal > 0.5 && u.p2.x > 0.5 && u.p2.z > 0.5 ? 3 : surf.hit && metal < 0.5 ? 1 + metal : 1.04;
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

// About what vanilla would draw there: a reflection must not change brightness where the screen ends.
static float3 vanilla(constant Uniforms& u, Hit h) {
    if (h.emit > 0) return h.albedo;
    float2 l = float2(h.lightmap >> 4, h.lightmap & 15) / 15;
    l = l / (4 - 3 * l);
    float3 light = min(u.ambient.rgb + 0.04 + u.skyLight.rgb * l.x + u.blockLight.rgb * l.y, 1.0);
    return h.albedo * light * (h.face == 1 ? 1.0 : h.face == 0 ? 0.5 : h.face < 4 ? 0.8 : 0.6);
}

// Last frame's finished picture at a point known to be on screen now: it has the shadows, lamps and reflections
// that this frame's plain picture still lacks.
static void finished(constant Uniforms& u, texture2d<float, access::sample> last, float4 point, thread float3& col) {
    if (u.info.x > 0.5 || u.p11.w < 0.5 || u.p4.x > 0.5) return;
    float4 clip = u.prevCleanViewProj * float4(point.xyz + (point.w > 0 ? u.camOff.xyz - u.prevCamOff.xyz : 0), point.w);
    float2 uv = clip.xy / clip.w * 0.5 + 0.5;
    constexpr sampler sm(filter::linear, address::clamp_to_edge);
    if (clip.w > 0 && all(uv > 0) && all(uv < 1)) col = last.sample(sm, uv).rgb;
}

// linear light arriving at o from direction rd
static float3 reflected(Bound b, depth2d<float, access::read> depthTex, texture2d<float, access::read> color,
                        texture2d<float, access::sample> last, float3 o, float3 rd, float rough, bool2 refresh, thread uint& seed) {
    constant Uniforms& u = b.u;
    Hit h = trace(b.s, o, rd, 128, SOLID);
    float3 col, ro = o - u.camOff.xyz;
    if (h.hit) {
        float4 point = float4(ro + rd * h.t, 1), light = 0;
        bool offScreen = !onScreen(u, depthTex, color, point, col);
        if (!offScreen) {
            finished(u, last, point, col);
        } else {
            // shaded the way the composite shades what is on screen
            weathered(b.cine, point.xyz, h);
            float3 hp = o + rd * h.t, base = vanilla(u, h);
            light = arrivingAt(b, hp, h, refresh, seed);
            col = base;
            if (h.emit <= 0) {
                if (u.p1.y > 0.5 && sunUp(u)) {
                    // sharp mirrors show the shadow's true edge, rough ones the average over the block face
                    float sun = rough < 0.2 ? sunAt(b, hp + h.n * 0.01, h.n) : light.a;
                    col *= 1 - (1 - pow(1 - min(u.p1.w, 0.99), max3(u.sunColor.r, u.sunColor.g, u.sunColor.b))) * (1 - sun);
                }
                col += base * light.rgb * u.p1.x * saturate(1 - base);
            }
        }
        col = toLinear(col);
        // metal has no colour of its own to light: it shows its surroundings, here their average
        if (offScreen && h.metal > 0.5 && u.p2.z > 0.5) col = mix(col, toLinear(h.albedo) * toLinear(light.rgb), 0.92);
        // the screen caps a light source at white: its reflection needs what it really emits
        if (h.emit > 0) col = max(col, toLinear(h.albedo) * h.emit * 4 * u.p4.y);
    } else {
        if (onScreen(u, depthTex, color, float4(rd, 0), col)) finished(u, last, float4(rd, 0), col);
        else col = b.cine.sky.x > 0.5 ? toDisplay(b.skyMap.sample(panorama, skyUv(rd)).rgb) : u.skyColor.rgb;
        col = toLinear(col);
    }
    return col;
}

// glass is marked in the geometry buffer by a longer normal
static float roughOf(float3 g) { float l = length(g); return l > 2.5 ? l - 3 : l - 1; }

// The surface traceKernel already found around this pixel, if it is one flat face of one material.
static bool sharedSurface(constant Uniforms& u, texture2d<float, access::read> geom, texture2d<float, access::read> mat,
                          float2 uv, float dist, thread Surface& at, thread bool& dull) {
    int2 size = int2(geom.get_width(), geom.get_height()), base = int2(floor(uv * float2(size) - 0.5));
    float3 look = normalize(unproject(u, uv, 0.5)), n = 0, first = 0;
    float rough = 0, tag = 0;
    bool same = true;
    dull = true;
    for (int i = 0; i < 4; i++) {
        uint2 q = uint2(clamp(base + int2(i & 1, i >> 1), int2(0), size - 1));
        float4 g = geom.read(q);
        float r = mat.read(q).a, len = length(g.xyz);
        dull = dull && g.w >= 0 && r > 0.85 && abs(g.w - dist) < 0.05 * dist + 0.3;
        if (g.w < 0) same = false;
        if (!same) continue;
        float3 p = normalize(unproject(u, (float2(q) + 0.5) / float2(size), 0.5)) * g.w;
        if (i == 0) {
            n = g.xyz / len;
            first = p;
            rough = r;
            tag = len;
        } else {
            same = abs(len - tag) < 0.01 && abs(r - rough) < 0.01 && dot(g.xyz / len, n) > 0.999
                && abs(dot(n, p - first)) < 0.02 + 0.001 * dist;
        }
    }
    float slope = dot(n, look);
    if (dull || !same || slope > -0.01) return false;
    float t = dot(n, first) / slope;
    // water and see-through ice sit in front of what the depth buffer saw; anything else must agree with it
    bool water = tag > 1.6 && tag < 2.5, ice = tag < 1.5 && tag > 1.2;
    if (t <= 0 || t > dist + 0.01 * dist + 0.08 || (!water && !ice && t < dist - 0.01 * dist - 0.08)) return false;
    at = {};
    at.surf.hit = true;
    at.surf.water = water;
    at.surf.metal = at.metal = water ? 0.02 : tag > 2.5 && tag < 3.5 ? 1 : tag < 1.5 ? tag - 1 : 0.04;
    at.n = n;
    at.v = look;
    at.dist = t;
    at.p = u.camOff.xyz + look * t;
    at.eps = 0.01 + t * 0.0005;
    at.rough = rough;
    return true;
}

// ---- 8x8 tiles ----
// Which tiles hold anything a pass has to do, so the pass is only dispatched there.

struct TileArgs { atomic_uint groups; uint y, z, pad; };

// x, y, and in the top bit whether glass may show there
static uint2 tileAt(const device uint* tiles, uint i) { return uint2(tiles[i] & 0xffff, tiles[i] >> 16 & 0x7fff) * 8; }

struct GlassRects { uint count, pad[3]; float4 at[64]; };  // filled by glassOnScreen

// Sun visibility on its own grid, finer than the other rays: nothing filters or stretches it, so edges stay crisp.
// shortcut: the trace pass still casts its own sun rays for stained glass and as the coarse value; drop them if they cost
kernel void sunKernel(constant Uniforms& u [[buffer(0)]], instance_acceleration_structure accel [[buffer(1)]],
                      const device Quad* quads [[buffer(3)]], primitive_acceleration_structure entities [[buffer(4)]],
                      constant Cine& cine [[buffer(8)]], depth2d<float, access::read> depthTex [[texture(0)]],
                      texture2d<float, access::read> roof [[texture(1)]], texture2d<float, access::write> out [[texture(2)]],
                      uint2 id [[thread_position_in_grid]]) {
    Scene s = {accel, quads};
    float2 uv = (float2(id) + 0.5) / float2(out.get_width(), out.get_height());
    int2 c = int2(uv * float2(depthTex.get_width(), depthTex.get_height()));
    float d = depthTex.read(uint2(c));
    float sun = 1;
    if (u.sunColor.w > 0.5 && !skipPixel(u, s, uv, d)) {
        Surface at = surfaceAt(u, s, cine, roof, depthTex, c, d);
        float3 base = at.p + at.n * at.eps, sd = u.sunDir.xyz;
        uint seed = 0;
        if (at.surf.hit && at.surf.emit > 0) sun = 1;
        else if (!at.foliage && dot(at.n, sd) <= 0) sun = 0;
        else sun = sunSeen(u, s, entities, at.foliage ? at.p + sd * 0.9 : base, base, at.surf.hit, at.foliage, at.dist > 256, true, seed);
        // behind stained glass the trace pass counts the sun as a coloured lamp instead
        if (sun > 0 && at.dist <= 256 && u.p8.w > 0.5) {
            Hit pane = trace(s, base, sd, 256, GLASS);
            float3 through = mix(float3(1), pane.albedo, 0.85);
            if (pane.hit && min3(through.x, through.y, through.z) < 0.98) sun = 0;
        }
    }
    out.write(float4(sun, 0, 0, 0), id);
}

kernel void tileResetKernel(device uint4* args [[buffer(10)]], uint id [[thread_position_in_grid]]) {
    args[id] = uint4(0, 1, 1, 0);
}

// List 0: tiles with something that may reflect, or an outline the coarser trace can have missed. List 1: the others.
kernel void reflectTilesKernel(constant Uniforms& u [[buffer(0)]], constant GlassRects& panes [[buffer(2)]], device TileArgs* args [[buffer(10)]],
                               device uint* lists [[buffer(11)]],
                               texture2d<float, access::read> geom [[texture(0)]],
                               texture2d<float, access::read> mat [[texture(1)]],
                               texture2d<float, access::read> spec [[texture(2)]],
                               uint2 id [[thread_position_in_grid]], uint2 grid [[threads_per_grid]]) {
    int2 size = int2(geom.get_width(), geom.get_height());
    float2 scale = float2(size) / float2(spec.get_width(), spec.get_height());
    float2 tile = 8 / float2(spec.get_width(), spec.get_height()), uv0 = float2(id) * tile;
    bool glass = false;
    for (uint i = 0; i < panes.count && !glass; i++)
        glass = all(uv0 - tile < panes.at[i].zw) && all(uv0 + 2 * tile > panes.at[i].xy);
    // glass is found by a ray per pixel, and MetalFX and the debug views read every pixel
    bool busy = glass || u.skyLight.w > 0.5 || u.p4.x > 0.5, empty = false;
    float lo = 1e9, hi = -1;
    int2 from = max(int2(floor(float2(id * 8) * scale)) - 1, int2(0)), to = min(int2(ceil(float2(id * 8 + 8) * scale)) + 1, size);
    for (int y = from.y; y < to.y && !busy; y++)
        for (int x = from.x; x < to.x && !busy; x++) {
            float dist = geom.read(uint2(x, y)).w;
            if (dist < 0) empty = true;
            else {
                busy = mat.read(uint2(x, y)).a <= 0.85;
                lo = min(lo, dist);
                hi = max(hi, dist);
            }
        }
    busy = busy || (hi >= 0 && (empty || hi - lo > 0.1 * lo + 0.5));
    uint list = busy ? 0 : 1;
    lists[list * grid.x * grid.y + atomic_fetch_add_explicit(&args[list].groups, 1, memory_order_relaxed)] = id.x | id.y << 16 | uint(glass) << 31;
}

// What the skipped tiles leave behind: no reflection here.
kernel void reflectClearKernel(texture2d<float, access::write> geom [[texture(0)]], const device uint* tiles [[buffer(10)]],
                               uint2 group [[threadgroup_position_in_grid]], uint2 local [[thread_position_in_threadgroup]]) {
    uint2 id = tileAt(tiles, group.x) + local;
    if (id.x < geom.get_width() && id.y < geom.get_height()) geom.write(float4(0, 0, 0, -1), id);
}

// Up to one GGX ray per pixel, at twice the lighting resolution, given out by how much of it the eye will see.
// Writes the light seen, without Fresnel, and 1; pixels without a ray write 0 there and live off their neighbours.
kernel void reflectKernel(constant Uniforms& u [[buffer(0)]], instance_acceleration_structure accel [[buffer(1)]],
                          const device Quad* quads [[buffer(3)]],
                          depth2d<float, access::read> depthTex [[texture(0)]],
                          texture2d<float, access::read> color [[texture(1)]],
                          texture2d<float, access::sample> field [[texture(2)]],
                          texture2d<float, access::write> outSpec [[texture(3)]],
                          texture2d<float, access::write> outGeom [[texture(4)]],  // normal * (1 + roughness), distance
                          texture2d<float, access::read> geom [[texture(5)]],
                          texture2d<float, access::read> mat [[texture(6)]],
                          texture2d<float, access::sample> last [[texture(7)]],
                          texture2d<float, access::read> oldSpec [[texture(8)]],
                          texture2d<float, access::read> oldGeom [[texture(9)]],
                          primitive_acceleration_structure entities [[buffer(4)]],
                          device Cell* cells [[buffer(6)]], const device Lamp* lamps [[buffer(7)]],
                          constant Cine& cine [[buffer(8)]], texture2d<float, access::sample> skyMap [[texture(10)]],
                        texture2d<float, access::read> roof [[texture(11)]],
                          constant Fluids& fluids [[buffer(9)]],
                          const device uint* tiles [[buffer(10)]], uint2 group [[threadgroup_position_in_grid]],
                          uint2 local [[thread_position_in_threadgroup]]) {
    uint2 id = tileAt(tiles, group.x) + local;
    if (id.x >= outSpec.get_width() || id.y >= outSpec.get_height()) return;
    Scene s = {accel, quads};
    Bound b = {u, s, entities, cells, lamps, cine, skyMap};
    uint seed = hash(id.x + hash(id.y + hash(uint(u.camOff.w))));
    // the lighting pass keeps most of these faces current
    bool2 refresh = measuring(u, id, 0.25 * refreshShare(outSpec.get_width() * outSpec.get_height()), 1 << 16);
    float2 dsize = float2(depthTex.get_width(), depthTex.get_height());
    float2 uv = (float2(id) + 0.5) / float2(outSpec.get_width(), outSpec.get_height());
    int2 c = int2(uv * dsize);
    float d = depthTex.read(uint2(c));
    outSpec.write(float4(0), id);
    outGeom.write(float4(0, 0, 0, -1), id);
    // glass in front of what the depth buffer holds: a clean mirror over whatever shows through
    if (u.p2.z > 0.5 && u.p12.y > 0.5 && tiles[group.x] >> 31) {
        float3 look = normalize(unproject(u, uv, 0.5));
        float far = isSky(d) ? 64.0 : min(length(unproject(u, uv, d)) + 0.02, 64.0);
        Hit pane = trace(s, u.camOff.xyz, look, far, GLASS);
        // water or a block in front wins
        if (pane.hit) pane = trace(s, u.camOff.xyz, look, far, SOLID | GLASS | WATER);
        if (pane.hit && pane.glass) {
            float3 gn = dot(pane.n, look) > 0 ? -pane.n : pane.n;
            float3 gp = u.camOff.xyz + look * pane.t + gn * 0.01;
            outSpec.write(float4(min(finite(reflected(b, depthTex, color, last, gp, reflect(look, gn), 0, refresh, seed)), float3(8)), 1), id);
            outGeom.write(float4(gn * 3.02, pane.t), id);
            return;
        }
    }
    if (isSky(d)) return;
    Surface at;
    bool dull;
    if (!sharedSurface(u, geom, mat, uv, length(unproject(u, uv, d)), at, dull)) {
        if (dull || skipPixel(u, s, uv, d)) return;
        at = surfaceAt(u, s, cine, roof, depthTex, c, d);
    }
    bool water = at.surf.hit && at.surf.water;
    bool waterOn = water && u.p5.x > 0.5 && u.p5.w < 0.5;
    if (!waterOn && (water || u.p2.z < 0.5 || at.foliage || !at.surf.hit || reflFade(at.rough) <= 0)) return;

    float3 n = at.n, v = at.v;
    // far ripples are smaller than a traced pixel: flatten them, or the mirrored shore breaks into squares
    if (water && n.y > 0.7) {  // waves, leaning with the surface where the water flows downhill
        float3 lean = float3(n.x, 0, n.z);
        n = normalize(waveNormal(field, u, at.p.xz - u.camOff.xz, at.dist, u.p7.x * saturate(1 - at.dist / 112)) + lean);
    }
    if (cine.fall.x > 0 && at.n.y > 0.9 && at.rough < 0.3 && at.dist < 24 && aboveRoof(u, roof, at.p) > -0.2)
        n = normalize(n + float3(1, 0, 1) * rings(at.p.xz + u.p6.xy, u.p6.z, cine.fall.x * climate(cine, at.p - u.camOff.xyz).x).xzy * 0.5 * (1 - at.dist / 24));
    if (water && n.y > 0.7) {
        float2 slope = ripples(fluids, at.p).yz * saturate(1 - at.dist / 64);
        n = normalize(n - float3(slope.x, 0, slope.y));
    }
    outGeom.write(float4(n * (1 + at.rough), at.dist), id);
    // a surface that returns 3% of its surroundings gets an eighth of the rays of one that mirrors them
    float3 E = envBRDF(float3(water ? 0.02 : at.metal), at.rough, saturate(dot(n, -v)));
    float seen = E.x * u.p2.y * reflFade(at.rough);
    float share = at.rough < 0.15 ? clamp(seen * 10, 0.5, 1.0) : clamp(seen * 5, 0.125, 1.0);
    // what the last frame knew about this spot
    float3 was = at.p - u.prevCamOff.xyz;
    float4 clip = u.prevViewProj * float4(was, 1);
    float2 before = clip.xy / clip.w * 0.5 + 0.5;
    float frames = 0;
    if (u.prevCamOff.w < 0.5 && clip.w > 0 && all(before > 0) && all(before < 1)) {
        uint2 q = uint2(before * float2(outSpec.get_width(), outSpec.get_height()));
        float4 g = oldGeom.read(q);
        if (g.w >= 0 && abs(g.w - length(was)) < 0.02 * at.dist + 0.05 && dot(normalize(g.xyz), n) > 0.9
            && abs(length(g.xyz) - 1 - at.rough) < 0.05) frames = oldSpec.read(q).a;
    }
    // nothing has moved here for a while: the average is as good with half the rays
    bool still = length_squared(u.camOff.xyz - u.prevCamOff.xyz) < 1e-6;
    if (still && at.rough >= 0.1 && frames >= 8) share *= 0.5;
    // the same for mirrors, whose history never counts past a few frames; water keeps moving
    if (still && at.rough < 0.1 && !water && frames >= 3) share *= 0.5;
    // the faint sheen of stone and the like: once it has an average, a few rays keep it up to date
    if (at.rough > 0.5 && at.metal < 0.5 && frames >= 8) share = max(share * mix(0.25, 1.0, saturate(seen * 5 - 0.25)), 0.02);
    // Evenly spread over neighbours and frames, so nothing waits long for its turn. With history to fall back on whole
    // 8x8 groups take turns: the GPU runs them in step, so a group saves time only when all of it is skipped.
    float2 slot = frames >= 1 ? float2(id / 8) : float2(id);
    float turn = fract(52.9829189 * fract(dot(slot, float2(0.06711056, 0.00583715))) + u.camOff.w * 0.61803399);
    if (u.p4.z > 0 && u.p12.w > 0.5 && turn >= share) return;  // without an average the gaps would show
    // the sampling tail is trimmed: its rare wild directions only show up as sparkles
    float2 xi = float2(rnd(seed), rnd(seed) * 0.9);
    float3 rd = reflect(v, ggxNormal(n, -v, max(at.rough * at.rough, 0.001), xi));
    if (dot(rd, at.n) <= 0.001) rd = reflect(v, at.n);
    if (water && at.n.y > 0.9) rd.y = abs(rd.y);

    float3 o = at.p + at.n * at.eps;
    float3 col = reflected(b, depthTex, color, last, o, rd, at.rough, refresh, seed);
    outSpec.write(float4(min(finite(col), float3(8)), 1), id);
}

// Reflection history: kept apart from diffuse light, trusted by roughness, and held near what rays see now.
kernel void reflectTemporalKernel(constant Uniforms& u [[buffer(0)]],
                                  texture2d<float, access::read> spec [[texture(0)]],
                                  texture2d<float, access::read> geom [[texture(1)]],
                                  texture2d<float, access::read> hSpec [[texture(2)]],  // rgb, frames
                                  texture2d<float, access::read> hGeom [[texture(3)]],
                                  texture2d<float, access::write> out [[texture(4)]],
                                  const device uint* tiles [[buffer(10)]], uint2 group [[threadgroup_position_in_grid]],
                          uint2 local [[thread_position_in_threadgroup]]) {
    uint2 id = tileAt(tiles, group.x) + local;
    if (id.x >= out.get_width() || id.y >= out.get_height()) return;
    float4 here = spec.read(id), g = geom.read(id);
    float3 result = here.rgb;
    float count = here.a;  // 0: no ray here this frame
    int2 size = int2(spec.get_width(), spec.get_height());
    float3 mean = 0, square = 0;
    float around = 0;
    if (g.w >= 0) {
        for (int y = -1; y <= 1; y++)
            for (int x = -1; x <= 1; x++) {
                uint2 q = uint2(clamp(int2(id) + int2(x, y), int2(0), size - 1));
                float4 a = spec.read(q);
                if (a.a < 0.5 || abs(length(geom.read(q).xyz) - length(g.xyz)) > 0.1) continue;
                mean += a.rgb;
                square += a.rgb * a.rgb;
                around += 1;
            }
        mean /= max(around, 1.0);
        square /= max(around, 1.0);
        if (here.a < 0.5 && around > 0) {
            result = mean;
            count = 0.5;
        }
    }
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
                float4 past = hSpec.read(q);
                if (pg.w < 0 || past.a <= 0 || abs(length(pg.xyz) - length(g.xyz)) > 0.1 || dot(normalize(pg.xyz), n) < 0.85 ||
                    abs(pg.w - expected) > 0.03 * expected + 0.1) continue;
                float w = (c.x ? f.x : 1 - f.x) * (c.y ? f.y : 1 - f.y) + 1e-4;
                old += past * w;
                ws += w;
            }
            if (ws > 0.01) {
                old /= ws;
                float3 held = old.rgb;
                if (around > 5) {  // fewer say too little about what belongs here
                    float3 extent = sqrt(max(square - mean * mean, 0.0)) * mix(1.0, 3.0, saturate(rough * 2)) + 0.02;
                    held = clamp(held, mean - extent, mean + extent);
                }
                // mirrors need little history and ghost with it; rough surfaces need a lot
                count = here.a > 0.5 ? min(old.a + 1, mix(4.0, 32.0, saturate(rough * 2.5))) : old.a;
                result = here.a > 0.5 ? mix(held, here.rgb, 1 / max(count, 1.0)) : held;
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
                              const device uint* tiles [[buffer(10)]], uint2 group [[threadgroup_position_in_grid]],
                          uint2 local [[thread_position_in_threadgroup]]) {
    uint2 id = tileAt(tiles, group.x) + local;
    if (id.x >= out.get_width() || id.y >= out.get_height()) return;
    float4 here = spec.read(id), g = geom.read(id);
    float rough = roughOf(g.xyz);
    if (g.w < 0 || rough < (stride == 1 ? 0.15 : 0.25)) {
        out.write(here, id);
        return;
    }
    int2 size = int2(spec.get_width(), spec.get_height());
    float3 n = normalize(g.xyz), sum = here.a > 0 ? here.rgb : float3(0);
    float ws = here.a > 0 ? 1 : 1e-4, frames = here.a, reach = saturate(rough * 3);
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
            float4 near = spec.read(q);
            if (near.a <= 0) continue;
            w *= near.a / max(here.a, 1.0);  // samples count by how many frames stand behind them
            sum += near.rgb * w;
            ws += w;
            frames = max(frames, 0.5);
        }
    out.write(float4(sum / ws, frames), id);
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
                           texture2d<float, access::write> outMoments [[texture(9)]], constant Cine& k [[buffer(8)]],
                           uint2 id [[thread_position_in_grid]]) {
    float4 l = light.read(id), r = refl.read(id), g = geom.read(id);
    bool rest = l.a < 0;
    if (rest) l.a = 1;
    float lum = luma(l.rgb) + l.a + luma(r.rgb);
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
                float keep = rest ? 1 : min(u.p4.z, count / (count + 1));
                if (rest) count = om.x;
                l = mix(l, ol, keep);
                moments = mix(moments, om.yz, keep);
                r.rgb = mix(r.rgb, orf.rgb, rest ? 1 : min(keep, k.bolt.w > 0 ? 0.3 : 0.93));  // lamps are carried around: shorter memory
                // sunlight: old values may only lie within what rays nearby see now, so a moving shadow
                // updates at once while a noisy penumbra still averages out
                float lo = r.a, hi = r.a;
                for (int y = -1; y <= 1; y++)
                    for (int x = -1; x <= 1; x++) {
                        float a = refl.read(uint2(clamp(int2(id) + int2(x, y) * 2, int2(0), int2(size) - 1))).a;
                        lo = min(lo, a);
                        hi = max(hi, a);
                    }
                wsun = min(u.p4.z, min(count / (count + 1), 0.85));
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
        float sigma = 2.5 * sqrt(variance) + 0.02, here = luma(l.rgb) + l.a + luma(r.rgb);
        float4 ls = l;
        float3 lamps = r.rgb;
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
                float4 lq = light.read(q), rq = refl.read(q);
                float wl = w * exp(-abs(luma(lq.rgb) + lq.a + luma(rq.rgb) - here) / sigma);
                ls += lq * wl;
                lamps += rq.rgb * wl;
                ws += wl;
                if (stride == 1) {  // sunlight gets one tight pass only, so shadow edges stay
                    sun += rq.a * w;
                    sunW += w;
                }
            }
        l = ls / ws;
        r = float4(lamps / ws, sun / sunW);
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

// Two versions: the lean one is for tiles without water, lava or weather, whose code slows down every pixel it is compiled for.
template <bool lean>
kernel void composite(constant Uniforms& u [[buffer(0)]],
                            texture2d<float, access::read> scene [[texture(0)]],
                            texture2d<float, access::sample> light [[texture(1)]],
                            texture2d<float, access::sample> refl [[texture(2)]],
                            texture2d<float, access::sample> geom [[texture(3)]],
                            texture2d<float, access::sample> mat [[texture(4)]],
                            texture2d<float, access::sample> bloom [[texture(5)]],
                            texture2d<float, access::write> out [[texture(6)]],
                            depth2d<float, access::read> depthTex [[texture(7)]],
                            texture2d<float, access::sample> field [[texture(8)]],
                            texture2d<float, access::sample> spec [[texture(9)]],
                            texture2d<float, access::read> specGeom [[texture(10)]],
                            constant Cine& k [[buffer(8)]],
                            texture2d<float, access::sample> fog [[texture(11)]],
                            texture2d<float, access::sample> cloudShadow [[texture(12)]],
                            texture2d<float, access::sample> clouds [[texture(13)]],
                            texture2d<float, access::sample> cloudDist [[texture(14)]],
                            texture2d<float, access::sample> skyView [[texture(15)]],
                            texture2d<float, access::read> roof [[texture(16)]], texture2d<float, access::sample> skyMap [[texture(17)]],
                            constant Fluids& fluids [[buffer(9)]],
                            texture2d<float, access::sample> sunFine [[texture(19)]],
                            texture2d<float, access::read> specFull [[texture(18)]],  // by MetalFX
                            const device uint* record [[buffer(13)]],
                            const device uint* tiles [[buffer(10)]], uint2 group [[threadgroup_position_in_grid]],
                            uint2 local [[thread_position_in_threadgroup]]) {
    uint2 id = tileAt(tiles, group.x) + local;
    if (id.x >= out.get_width() || id.y >= out.get_height()) return;
    constexpr sampler sm(filter::linear, address::clamp_to_edge);
    float2 uv = (float2(id) + 0.5) / float2(out.get_width(), out.get_height());
    float4 src = scene.read(id);
    // only take half-resolution samples lying at this pixel's depth, so lighting stays inside object edges
    float d = depthTex.read(id);
    float dist = isSky(d) ? -1 : length(unproject(u, uv, d));
    float2 half_ = float2(light.get_width(), light.get_height());
    if (!lean && fluids.info.z > 0 && u.p5.w < 0.5) {  // hot air: is there lava a little below this pixel, and nearer than what it shows?
        float hot = 0;
        for (int i = 0; i < 5; i++) {
            float2 q = uv - float2(0, 0.012 + 0.024 * i);  // rows run upwards
            if (q.y < 0) break;
            uint2 h = uint2(q * half_);
            float4 hg = geom.read(h);
            if (isLava(hg, mat.read(h)) && (dist < 0 || hg.w < dist + 1) && hg.w < 48)
                hot = max(hot, (1 - i / 5.0) * (1 - hg.w / 48) * saturate(hg.w / 3));
        }
        if (hot > 0) {
            float2 a = uv * float2(out.get_width(), out.get_height()) / out.get_height() * 512;
            float2 wob = float2(vnoise(a, int2(37, 23), float2(0, -u.p6.z * 2.1)), vnoise(a, int2(53, 31), float2(3, -u.p6.z * 2.9))) - 0.5;
            float2 size = float2(out.get_width(), out.get_height());
            uint2 moved = uint2(clamp(float2(id) + wob * float2(1, 0.6) * hot * size.y * 0.007, float2(0), size - 1));
            float md = depthTex.read(moved);
            if (isSky(md) || (dist >= 0 && length(unproject(u, uv, md)) > dist - 0.3)) src = scene.read(moved);
        }
    }
    float2 at = uv * half_ - 0.5, f = fract(at);
    float4 l = 0, r = 0, g = 0, m = 0;
    float ws = 0;
    bool waterPx = false;
    float best = 0, tag = 1;
    float4 nearGeom = float4(0, 1, 0, 0), nearMat = float4(0, 0, 0, 1);
    // water writes no depth: if a neighbouring sample is water, shade this pixel at the water plane instead
    uint2 waterAt = 0, bestAt = 0;
    constexpr int near_[16][2] = {{0, 0}, {1, 0}, {0, 1}, {1, 1}, {-1, 0}, {-1, 1}, {2, 0}, {2, 1},
                                  {0, -1}, {1, -1}, {0, 2}, {1, 2}, {-1, -1}, {2, -1}, {-1, 2}, {2, 2}};
    int agree = 0;
    float3 ray_ = normalize(unproject(u, uv, 0.5));
    float4 corner[4];  // the first four of near_, needed again for the blend below
    for (int i = 0; i < 4; i++)
        corner[i] = geom.read(uint2(clamp(int2(floor(at)) + int2(i & 1, i >> 1), int2(0), int2(half_) - 1)));
    for (int i = 0; i < (lean ? 4 : 16); i++) {
        // the four samples around are this very surface, so there is no water edge to look for further out
        if (i == 4 && agree == 4) break;
        int2 o = int2(near_[i][0], near_[i][1]);
        uint2 q = uint2(clamp(int2(floor(at)) + o, int2(0), int2(half_) - 1));
        float4 gq = i < 4 ? corner[i] : geom.read(q);
        if (gq.w >= 0 && abs(gq.w - dist) < 0.01 * dist + 0.03) agree++;
        if (lean || gq.w < 0 || gq.y < 1.5 || length_squared(gq.xyz) > 6) continue;
        float3 hit = normalize(unproject(u, (float2(q) + 0.5) / half_, 0.5)) * gq.w, face = normalize(gq.xyz);
        float t = dot(face, hit) / dot(face, ray_);
        if (t > 0 && (dist < 0 || t < dist - 0.05)) {
            dist = t;
            waterPx = true;
            waterAt = q;
        }
        break;
    }
    if (lean && agree == 4) {  // all four lie on this surface: nothing to weigh by depth, one filtered read each
        l = light.sample(sm, uv);
        r = refl.sample(sm, uv);
        m = mat.sample(sm, uv);
        g = mix(mix(corner[0], corner[1], f.x), mix(corner[2], corner[3], f.x), f.y);
        int2 o = int2(f.x > 0.5, f.y > 0.5);
        nearGeom = corner[o.x + 2 * o.y];
        tag = length(nearGeom.xyz);
        bestAt = uint2(clamp(int2(floor(at)) + o, int2(0), int2(half_) - 1));
        nearMat = mat.read(bestAt);
        ws = 1;
    } else for (int i = 0; i < 4; i++) {
        int2 o = int2(i & 1, i >> 1);
        uint2 q = uint2(clamp(int2(floor(at)) + o, int2(0), int2(half_) - 1));
        float4 gq = corner[i], mq = mat.read(q);
        float w = (o.x ? f.x : 1 - f.x) * (o.y ? f.y : 1 - f.y) + 1e-3;
        w *= gq.w < 0 ? 1e-6 : exp(-abs(gq.w - dist) / (0.02 * dist + 0.05)) + 1e-5;
        l += light.read(q) * w;
        r += refl.read(q) * w;
        g += gq * w;
        m += mq * w;
        ws += w;
        if (w > best) {
            best = w;
            tag = length(gq.xyz);
            nearGeom = gq;
            bestAt = q;
            nearMat = mq;
        }
    }
    l /= ws;
    r /= ws;
    g /= ws;
    m /= ws;
    if (!lean && waterPx && abs(g.w - dist) > 0.05 * dist + 0.1) {  // none of the four is this water: borrow the one found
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
    float sw = 0, firstTag = 0;
    int alike = 0;
    bool mirrors = u.p2.x > 0.5;  // if not, nothing was written to these buffers
    float4 seen = mirrors ? spec.gather(sm, uv, int2(0), component::w) : float4(0);  // most pixels reflect nothing
    for (int i = 0; any(seen > 0) && i < 4; i++) {
        int2 o = int2(i & 1, i >> 1);
        uint2 q = uint2(clamp(int2(floor(sat)) + o, int2(0), ssize - 1));
        float4 sg = specGeom.read(q);
        float depthAt = sg.w;
        if (depthAt < 0 || length_squared(sg.xyz) > 6.25) continue;
        float w = ((o.x ? sf.x : 1 - sf.x) * (o.y ? sf.y : 1 - sf.y) + 1e-3)
                * (exp(-abs(depthAt - dist) / (0.02 * dist + 0.05)) + 1e-5);
        float4 sq = spec.read(q);
        if (sq.a <= 0) continue;
        specLight += sq.rgb * w;
        sw += w;
        if (sw == w) firstTag = length(sg.xyz);
        if (abs(depthAt - dist) < 0.02 * dist + 0.05 && abs(length(sg.xyz) - firstTag) < 0.05) alike++;
    }
    if (sw > 0) specLight /= sw;
    // MetalFX knows nothing of depth: only use it inside one surface, never across an outline
    if (u.skyLight.w > 0.5 && alike == 4) specLight = max(finite(specFull.read(id).rgb), 0.0);
    uint2 paneAt = uint2(clamp(uv * float2(ssize), float2(0), float2(ssize) - 1));
    float4 pane = mirrors ? specGeom.read(paneAt) : float4(0, 0, 0, -1);
    bool glass = !lean && pane.w >= 0 && length_squared(pane.xyz) > 6.25;
    float3 c = src.rgb;
    bool air = u.p5.w < 0.5 && k.haze.w > 0.5;
    float cloudy = dist >= 0 && air ? cloudShade(k, cloudShadow, normalize(unproject(u, uv, 0.5)) * dist) : 1;
    // finer sun rays replace the stretched ones (water keeps the value of its own surface)
    if (sunFine.get_width() > 1 && surface && !waterPx) r.a = sunFine.sample(sm, uv).r;
    r.a *= cloudy;
    // how the sky's light differs in hue from noon's, which is what the raster image was lit with
    float3 hue = 1;
    if (air && k.sky.x > 0.5 && k.film.w > 0.5 && (!lean || dist * length(normalize(unproject(u, uv, 0.5)).xz) > 0.85 * u.p4.w)) {  // closer by only water uses it
        float3 l_ = skyView.sample(panorama, float2(0.5, 0.97)).rgb + skyView.sample(panorama, skyUv(normalize(float3(k.sun.x, 0.15, k.sun.z)))).rgb;
        hue = clamp(l_ / max(luma(l_), 1e-5) / float3(0.72, 1.03, 1.45), 0.45, 2.2);
    }
    if (surface) {
        // beyond the traced distance there is nothing to hit, and shading fogged terrain draws ghosts in the sky
        float near = 1 - smoothstep(0.85 * u.p4.w, 0.97 * u.p4.w, dist * length(ray_.xz));
        // under water the picture is already fogged: shading past the fog paints black cutouts onto blue
        if (u.p5.w > 0.5) near *= 1 - smoothstep(8.0, 40.0, dist);
        // the raster image already has vanilla lighting: modulate it instead of relighting
        // Real wave height: march the view ray into the heightfield that sits around the flat water plane
        float height = 0, foam = 0, ringLight = 1, streak = 0;
        float2 spotAt = 0;  // world position of the wave under this pixel
        float3 wn = float3(0, 1, 0);
        bool waves = !lean && waterPx && u.p5.w < 0.5 && (u.p8.y > 0 || fluids.info.x > 0) && ray_.y < -0.02;
        if (waves) {
            float fade = saturate(1 - dist / 224);
            float3 tilt = normalize(nearGeom.xyz);  // of flowing water; level water gives straight up
            bool flows = tilt.y < 0.999;
            float amp = flows ? 0 : u.p8.y * saturate(1 - dist / 128), planeY = ray_.y * dist, crash = 0;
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
            height = flows ? 0 : wave.x * fade;
            crash = wave.y;
            wn = waveNormal(field, u, (ray_ * t).xz, dist, max(u.p7.x, 0.4) * u.p8.y);
            if (flows) {  // lean with the surface, and carry ripples downhill
                wn = normalize(wn + float3(tilt.x, 0, tilt.z));
                float2 run = normalize(tilt.xz) * u.p6.z * 4.5;
                streak = (vnoise(at_, int2(1536, 1536), -run) - 0.5) * saturate(1 - dist / 64);
            }
            // broken white water where swells collide, and flecks on tall crests
            // only close by: froth finer than a pixel is just static
            if (dist < 64 && crash > 0) {
                float lace = vnoise(at_, int2(787, 733), float2(u.p6.z * 0.7, -u.p6.z * 0.5)) * 0.6
                           + vnoise(at_.yx, int2(1801, 1693), float2(-u.p6.z, u.p6.z * 0.8)) * 0.4;
                foam = saturate(crash * smoothstep(0.45, 0.8, lace)) * 0.4 * (1 - dist / 64);
            }
            if (fluids.info.x > 0) {
                float3 spot = u.camOff.xyz + ray_ * t;
                spot.y = u.camOff.y + planeY;
                float4 rip = ripples(fluids, spot) * saturate(1 - dist / 80);
                height += rip.x;
                wn = normalize(wn - float3(rip.y, 0, rip.z) * 1.0);
                float lace = vnoise(at_, int2(3203, 2999), float2(u.p6.z * 0.6, -u.p6.z * 0.4)) * 0.45
                           + vnoise(at_.yx, int2(7001, 6203), float2(-u.p6.z, u.p6.z * 0.8)) * 0.55;
                ringLight = clamp(1 - dot(rip.yz, u.sunDir.xz) * 1.1 + rip.x * 1.2, 0.55, 1.7);
                foam = max(foam, saturate(rip.w * 1.4 * smoothstep(0.3, 0.75, lace + 0.25 * rip.w)) * 0.75);
            }
            float2 size = float2(out.get_width(), out.get_height());
            // bend what is seen below and above the surface by its slope
            // close water only: further out it smears hairline seams and shore edges into dotted chains
            float2 bend = wn.xz * 0.06 / (1 + dist * 0.08) * saturate(1 - dist / 48);
            uint2 below = uint2(clamp((uv + bend) * size, float2(0), size - 1));
            if (depthTex.read(below) <= d + 1e-5) c = scene.read(below).rgb;
            float2 ruv = uv + bend * float2(1, -1);
            uint2 moved = uint2(clamp(ruv * float2(ssize), float2(0), float2(ssize) - 1));
            float4 mg = specGeom.read(moved);
            if (mirrors && dist < 48 && mg.w >= 0 && abs(mg.w - dist) < 0.1 * dist + 0.2) specLight = spec.read(moved).rgb;
        }
        if (!lean && (k.surf.x > 0 || k.surf.y > 0) && !waterPx && u.p5.w < 0.5 && tag < 3.5 && !(tag > 1.5 && tag < 2.5)) {
            float3 rel = ray_ * dist, p = rel + u.camOff.xyz, n = normalize(nearGeom.xyz);
            float2 ground = groundAt(k, rel), at_ = p.xz + (p.y + u.info.z) * 0.7 + u.p6.xy;  // world height: the mesh origin moves
            bool mapped = max(abs(rel.x), abs(rel.z)) <= 60;
            float over = mapped ? aboveRoof(u, roof, p - n * 0.03) + 0.03 * n.y : n.y > 0.7 ? 0 : -1;
            // drifts grow from patches, and a ragged edge hangs over the side of the block
            float patchy = vnoise(at_, int2(331, 307), 0) * 0.55 + vnoise(at_, int2(1801, 1693), 0) * 0.45;
            float snow = smoothstep(patchy * 0.7, patchy * 0.7 + 0.3, ground.y) * smoothstep(-0.05 - 0.3 * ground.y * patchy, -0.02, over) * (over < 0.12 ? 1 : 0);
            float wet = mapped ? (aboveRoof(u, roof, p + n * 0.3) > -0.06 ? 1 : 0) : n.y > 0.7 ? 1 : 0.5;
            wet *= ground.x * (1 - snow) * (n.y > 0.5 ? 1 : 0.6);
            c *= 1 - (tag < 1.5 ? 0.3 : 0.1) * wet;  // water in the pores swallows light; metal only gets a film
            float pool = n.y > 0.7 && tag < 1.5 ? puddleAt(u, p, ground.x) * wet : 0;
            c *= 1 - 0.3 * pool;  // standing water, the same patches that mirror
            float3 day = min(u.ambient.rgb + 0.04 + u.skyLight.rgb, 1.0);
            c = mix(c, float3(0.90, 0.93, 0.97) * day * (0.94 + 0.06 * vnoise(at_ * 3, int2(1801, 1693), 0)), snow * 0.96);
            m.rgb = mix(m.rgb, float3(0.9), snow);
            if (k.fall.x > 0 && n.y > 0.7 && dist < 20 && wet > 0.1)  // splashes
                c += dot(day, float3(0.3333)) * rings(p.xz + u.p6.xy, u.p6.z, k.fall.x).z * 0.25 * wet * (1 - dist / 20);
        }
        // exclusive lighting: this pixel is terrain we saw being drawn, so take vanilla's light out and put ours in
        uint key = u.p13.y > 0.5 && !waterPx && tag < 3.5 ? record[id.y * out.get_width() + id.x] : 0;
        bool exact = key != 0 && abs(int(key >> 16) - int(as_type<uint>(d) >> 16)) <= 1;
        float3 vanilla = c;
        if (exact) {
            // shortcut: depths within ~1% match, so something flat lying on terrain takes its light; store more depth bits if it shows
            float3 van = float3((key >> 10) & 31, (key >> 5) & 31, key & 31) / 31;
            // under the sky, shadows are as strong as the slider says; elsewhere only what the rays see gets sun
            float seen = key & 0x8000 ? mix(1.0, r.a, saturate(u.p1.w)) : r.a;
            float direct = u.p1.y > 0.5 ? seen * saturate(1.5 * dot(normalize(nearGeom.xyz), u.sunDir.xyz)) : 0;
            float3 sunlight = u.sunColor.w > 0.5 ? u.sunColor.rgb * direct * 0.8 : float3(0);
            float3 ours = (u.ambient.rgb + 0.04 + sunlight + l.rgb * u.p1.x * 2) * l.a;
            float3 lift = 1 / max(van * van, 0.04);
            float3 albedo = saturate(c * lift);
            c *= min(min(ours, 1.25) * lift, 3.0);  // capped: particles and rain sit on this depth too
            // lamp light falls mostly on the block's average colour, as in the normal mode, or dark rooms turn gritty
            c += mix(m.rgb * 0.9, albedo, saturate(dot(c, float3(0.333)) * 3)) * r.rgb * l.a * saturate(1 - c);
        }
        float3 base = c;
        bool glowing = isLava(nearGeom, nearMat);  // lava lights itself: no occlusion or sun shadow on it
        if (!exact && !glowing) c *= l.a;
        if (waterPx) c = toDisplay(toLinear(c) * hue);
        // water swallows red first: deep floors turn blue-green, shallows stay clear
        if (waterPx && u.p12.z > 0 && u.p5.w < 0.5 && !isSky(d)) {
            float under = max(length(unproject(u, uv, d)) - dist, 0.0);
            float3 left = exp(-float3(0.22, 0.055, 0.04) * under * u.p12.z);
            // the water's own glow comes from the sky, so it goes down with the daylight
            float3 glow = float3(0.004, 0.030, 0.040) * (0.3 * saturate(luma(u.skyLight.rgb)) + 2 * luma(u.sunColor.rgb) * r.a);
            c = toDisplay(toLinear(c) * left + glow * (1 - left));
        }
        if (!exact && !glowing && u.p1.y > 0.5 && u.sunColor.w > 0.5) {
            // p1.w is the direct light's share of the picture at full sun; dimmer lights take less of it
            float strength = 1 - pow(1 - min(u.p1.w, 0.99), max3(u.sunColor.r, u.sunColor.g, u.sunColor.b));
            // that share carries the light's colour (at unchanged luminance) and is lost in shadow
            float3 chroma = u.sunColor.rgb / max(luma(u.sunColor.rgb), 1e-3);
            // no tint where nothing says the sun arrives: shadows off, or a light source (tag 4)
            float tinted = u.p1.y > 0.5 && dot(nearGeom.xyz, nearGeom.xyz) < 12 ? 1 : 0;
            // walls the sun only grazes go dark gradually, not all at once when it passes behind them
            float3 wall = normalize(nearGeom.xyz);
            float facing = tinted > 0 && abs(wall.y) < 0.5 ? saturate(1.5 * dot(wall, u.sunDir.xyz)) : 1;
            c *= 1 - strength * (1 - r.a * facing * mix(float3(1), chroma, tinted));
        }
        if (!exact) c += base * l.rgb * u.p1.x * saturate(1 - base);  // only into the headroom, so it can't clip
        float brightest = max3(r.r, r.g, r.b);
        if (!exact && brightest > 0 && !waterPx && tag < 3.5) {
            // vanilla block light is always orange: recolour it to the light that really arrives here
            float day = saturate(dot(u.sunColor.rgb, float3(0.333))) * r.a * u.sunColor.w;
            float share = saturate(brightest * 6) * (1 - 0.85 * day);
            c *= mix(float3(1), r.rgb / brightest * 1.15, 0.85 * share);
            // the light itself falls on the surface's own colour, which survives where the picture is black
            float3 surfaceColor = mix(m.rgb * 0.9, base, saturate(dot(base, float3(0.333)) * 3));
            c += surfaceColor * r.rgb * saturate(1 - c) * (1 - 0.7 * day);
        }
        if (waves) {
            float light_ = saturate(dot(u.sunColor.rgb, float3(0.333))) * r.a;
            float facing = (dot(wn, u.sunDir.xyz) - u.sunDir.y) * saturate(1 - dist / 320);  // faces toward the sun brighten, backs darken
            c *= mix(float3(1), float3(0.7, 0.85, 0.95), saturate(-ray_.y * 4));  // richer where you look into it
            c *= clamp(1 + facing * 0.9 * light_ + height * 0.35 * saturate(1 - dist / 128), 0.75, 1.3);
            c = mix(c, c * float3(0.35, 0.55, 0.7), saturate(-height * 2.2) * 0.35 * saturate(1 - dist / 128));  // troughs
            c += float3(0.02, 0.12, 0.13) * saturate(height * 3.5) * light_;
            c *= 1 + streak * 0.35;
            c *= mix(1.0, ringLight, 0.35 + 0.65 * light_);  // rings show by their lit and shaded flanks
        }
        bool isWater = !lean && (waterPx || (tag > 1.5 && tag < 2.5));
        bool isMetal = tag > 2.5 && tag < 3.5;
        float rough = isWater ? 0.03 : nearMat.a;
        float3 normal = waves ? wn : normalize(nearGeom.xyz);
        float nv = saturate(dot(normal, -ray_));
        // Metals reflect their own colour. Texture detail is the pixel against its neighbours, so shading cancels out.
        float around = 0;
        for (int i = 0; isMetal && i < 4; i++) {
            int2 step = int2(i < 2 ? (i * 2 - 1) * 5 : 0, i < 2 ? 0 : (i * 2 - 5) * 5);
            around += luma(scene.read(uint2(clamp(int2(id) + step, int2(0), int2(out.get_width(), out.get_height()) - 1))).rgb);
        }
        float detail = clamp(luma(src.rgb) / max(around / 4, 0.02), 0.8, 1.2);
        float3 f0 = isWater ? float3(0.02) : isMetal ? saturate(toLinear(nearMat.rgb) * detail) : float3(tag < 1.5 ? tag - 1 : 0.04);
        float3 E = envBRDF(f0, rough, nv);
        // the setting scales what is reflected, never past returning all the light, and keeps the hue
        // below 100% a metal's strength is its mix weight alone, or it would be dimmed twice
        float wanted = (isMetal ? max(u.p2.y, 1.0) : u.p2.y) * reflFade(rough);
        float strength = min(wanted, 1 / max(max3(E.x, E.y, E.z), 1e-4));
        E *= glass || sw <= 0 ? 0 : strength;
        float3 lit = toLinear(c);
        if (isMetal) lit = mix(lit, specLight * E, glass || sw <= 0 ? 0.0 : 0.92 * saturate(u.p2.y));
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
        if (!lean && (waterPx || u.p5.w > 0.5) && d > 0 && !isSky(d) && u.sunColor.w > 0.5 && dist < 64 && u.p7.y > 0 && r.a > 0) {
            float3 floorAt = unproject(u, uv, d) + u.camOff.xyz;
            float web = caustic(floorAt.xz + u.p6.xy, u.p6.z);
            c += base * u.sunColor.rgb * web * 0.45 * u.p7.y * r.a * saturate(1 - dist / 64);
        }
        if (waves) {
            float light_ = saturate(dot(u.sunColor.rgb, float3(0.333))) * r.a;
            c = mix(c, float3(0.92, 0.96, 1) * (0.35 * saturate(luma(u.skyLight.rgb + u.ambient.rgb) + 0.1) + 0.65 * light_), foam);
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
        if (!lean && (fluids.info.y > 0 || fluids.info.x > 0) && nearGeom.y > 3.5 && isLava(nearGeom, nearMat) && ray_.y < -0.02) {
            // lava may not be in the depth buffer: find this pixel's spot on its plane from the traced sample
            float far = normalize(unproject(u, (float2(bestAt) + 0.5) / half_, 0.5)).y * nearGeom.w / ray_.y;
            float3 p = u.camOff.xyz + ray_ * far;
            float4 shape = far < 64 ? lavaShape(fluids, p, p.xz + u.p6.xy, u.p6.z, far) * saturate(2 - far / 32) : float4(0);
            if (any(shape != 0)) {
                // slide the texture down the slope, so the surface seems to rise and sink
                float3 lift = ray_ * far + float3(shape.y, 0, shape.z) * 0.22 - ray_ * (shape.x / max(-ray_.y, 0.25));
                float4 clip = u.viewProj * float4(lift, 1);
                float2 size = float2(out.get_width(), out.get_height());
                uint2 moved = uint2(clamp((clip.xy / clip.w * 0.5 + 0.5) * size, float2(0), size - 1));
                uint2 mg = uint2(clamp(float2(moved) / size * half_, float2(0), half_ - 1));
                if (isLava(geom.read(mg), mat.read(mg))) c = scene.read(moved).rgb;
                // glowing by itself, it shows its shape by the crust: thick and dark where it faces away
                float3 ln = normalize(float3(-shape.y, 1, -shape.z));
                c *= clamp(0.35 + 0.65 * saturate(dot(ln, -ray_)) / max(-ray_.y, 0.2) + 0.5 * dot(ln.xz, float2(0.6, 0.35)), 0.3, 1.5);
                c = shape.w < 0 ? mix(c, molten(0.12) + luma(c) * 0.12, saturate(-shape.w)) : mix(c, molten(0.55 + 0.45 * shape.w), saturate(shape.w) * 0.8);
            }
        }
        c = mix(exact ? vanilla : base, c, near);
    }
    // past the traced distance the sun still has its colour and clouds still shade the land
    float far = !surface ? 1 : smoothstep(0.85 * u.p4.w, 0.97 * u.p4.w, dist * length(normalize(unproject(u, uv, 0.5)).xz));
    if (dist >= 0 && far > 0) c = mix(c, toDisplay(toLinear(c) * hue), 0.6 * far);  // closer by, bounce light does this
    if (dist >= 0 && far > 0 && air && k.sky.x > 0.5 && u.sunColor.w > 0.5 && u.p1.y > 0.5) {
        float strength = 1 - pow(1 - min(u.p1.w, 0.99), max3(u.sunColor.r, u.sunColor.g, u.sunColor.b));
        c *= 1 - far * strength * (1 - cloudy * u.sunColor.rgb / max(luma(u.sunColor.rgb), 1e-3));
    }
    if (!lean && glass) {
        float nv = saturate(dot(normalize(pane.xyz), -ray_));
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
            // under a closed sky that is the colour of the clouds, not the blue above them
            behind = mix(behind, skyMap.sample(panorama, skyUv(normalize(float3(look.x, max(look.y, 0.03), look.z)))).rgb, saturate(k.weather.x * 1.4));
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
    if (!lean && u.p7.z > 0 && u.sunColor.w > 0.5 && u.p5.w < 0.5 && !(k.fog.x > 0.5 && k.haze.x > 0.5)) {  // unless they are traced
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
    if (view == 8) c = r.rgb;
    if (view == 5) c = surface ? normalize(g.xyz) * 0.5 + 0.5 : float3(0);
    if (view == 6) c = surface ? m.rgb : float3(0);
    out.write(float4(saturate(c), src.a), id);
}
template [[host_name("compositeKernel")]] kernel decltype(composite<false>) composite<false>;
template [[host_name("compositeLeanKernel")]] kernel decltype(composite<true>) composite<true>;

// List 0: tiles that need the full composite. List 1: the lean one will do.
kernel void compositeTilesKernel(constant Uniforms& u [[buffer(0)]], constant Cine& k [[buffer(8)]], constant Fluids& fluids [[buffer(9)]],
                                 device TileArgs* args [[buffer(10)]], device uint* lists [[buffer(11)]],
                                 texture2d<float, access::read> geom [[texture(0)]],
                                 texture2d<float, access::read> out [[texture(1)]],
                                 uint2 id [[thread_position_in_grid]], uint2 grid [[threads_per_grid]]) {
    int2 size = int2(geom.get_width(), geom.get_height());
    float2 scale = float2(size) / float2(out.get_width(), out.get_height());
    bool shafts = u.p7.z > 0 && u.sunColor.w > 0.5 && !(k.fog.x > 0.5 && k.haze.x > 0.5);
    bool full = u.p5.w > 0.5 || u.p8.w > 0.5 || u.p4.x > 0.5 || k.surf.x > 0 || k.surf.y > 0 || fluids.info.z > 0 || shafts;
    // the composite looks for water two samples away
    int2 from = max(int2(floor(float2(id * 8) * scale)) - 3, int2(0)), to = min(int2(ceil(float2(id * 8 + 8) * scale)) + 3, size);
    for (int y = from.y; y < to.y && !full; y++)
        for (int x = from.x; x < to.x && !full; x++) {
            float4 g = geom.read(uint2(x, y));
            float tag = length_squared(g.xyz);
            full = g.w >= 0 && ((tag > 2.2 && tag < 6.3) || tag > 12);  // water, or a light source: lava is one
        }
    uint list = full ? 0 : 1;
    lists[list * grid.x * grid.y + atomic_fetch_add_explicit(&args[list].groups, 1, memory_order_relaxed)] = id.x | id.y << 16;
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

// What the MetalFX denoiser asks to know about each ray pixel. Depth is reversed: near / distance, sky 0.
// shortcut: motion is the camera's only, so moving entities can trail; add their vertices as motionKernel does if they do
kernel void guideKernel(constant Uniforms& u [[buffer(0)]], texture2d<float, access::read> geom [[texture(0)]],
                        texture2d<float, access::write> normal [[texture(1)]], texture2d<float, access::write> depth [[texture(2)]],
                        texture2d<float, access::write> motion [[texture(3)]], texture2d<float, access::write> diffuse [[texture(4)]],
                        texture2d<float, access::write> specular [[texture(5)]], texture2d<float, access::write> rough [[texture(6)]],
                        uint2 id [[thread_position_in_grid]]) {
    float4 g = geom.read(id);
    float2 uv = (float2(id) + 0.5) / float2(depth.get_width(), depth.get_height());
    bool sky_ = g.w < 0;
    float3 rel = viewDir(u, uv) * (sky_ ? 1.0 : g.w);
    float3 was = sky_ ? rel : rel + u.camOff.xyz - u.prevCamOff.xyz;
    float4 now = u.cleanViewProj * float4(rel, sky_ ? 0 : 1), then = u.prevCleanViewProj * float4(was, sky_ ? 0 : 1);
    float2 move = now.w > 0 && then.w > 0 ? (then.xy / then.w - now.xy / now.w) * 0.5 : float2(0);
    normal.write(float4(sky_ ? float3(0, 1, 0) : normalize(g.xyz), 0), id);
    depth.write(float4(sky_ ? 0 : saturate(0.05 / max(g.w, 0.05))), id);
    motion.write(float4(move, 0, 0), id);
    diffuse.write(float4(1), id);  // the light is kept apart from the surface's colour
    specular.write(float4(0), id);
    rough.write(float4(1), id);
}

// MetalFX's colour with the alpha (ambient occlusion, sun) of our own filtered light
kernel void mergeKernel(texture2d<float, access::read> clean [[texture(0)]], texture2d<float, access::read> ours [[texture(1)]],
                        texture2d<float, access::write> out [[texture(2)]], uint2 id [[thread_position_in_grid]]) {
    out.write(float4(max(finite(clean.read(id).rgb), 0.0), ours.read(id).a), id);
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


// ---- Splashes: drawn over the finished picture, after anti-aliasing, so fast drops leave no trails in its history.

struct Splash {
    float4 at [[position]];
    float3 rel;            // from the camera
    float2 uv;             // -1..1 across a drop; around and up on a crown
    float heat;            // melt temperature, or opacity of steam
    float3 n;
    float solid;           // share of the quad the drop itself fills; the rest is its glow
    uint kind [[flat]];    // 0 water, 1 lava, 2 steam; +4 crown, +8 ring
    uint ev [[flat]];
};

static float4 toTarget(constant Uniforms& u, float3 rel) {
    float4 clip = u.cleanViewProj * float4(rel, 1);
    return float4(clip.x, -clip.y, 0.5 * clip.w, clip.w);  // the picture is stored bottom row first
}

static float3 rnd3(uint n) {
    uint a = hash(n), b = hash(a), c = hash(b);
    return float3(a >> 8, b >> 8, c >> 8) / 16777216.0;
}

vertex Splash dropVertex(constant Uniforms& u [[buffer(0)]], constant Fluids& f [[buffer(9)]],
                         uint vid [[vertex_id]], uint iid [[instance_id]]) {
    uint which = iid >> 16, i = iid & 0xffffu, kind;
    constant FluidEvent& e = f.ev[which];
    kind = uint(e.a.z);
    Splash o = {};
    o.at = float4(0, 0, 0, -1);  // behind the camera: dropped
    o.kind = kind;
    o.ev = which;
    uint seed = i * 7919u + uint(e.a.w * 1e6);
    float3 r = rnd3(seed), q = rnd3(seed ^ 0x5bd1e995u);
    float R = e.pos.w, H = e.a.y, t = e.a.x, g = 9.81, size, angle = r.x * 2 * M_PI_F;
    float2 ring = float2(cos(angle), sin(angle));
    float3 pos, vel;
    float alpha = 1;
    o.solid = 1;
    if (kind == 2) {
        t -= q.z * 1.2;
        float life = 1.6 + r.y;
        if (t < 0 || t > life) return o;
        pos = float3(ring.x * (0.45 * r.z + 0.12 * t), 0.1 + t * (0.75 + 0.5 * q.x) - 0.09 * t * t, ring.y * (0.45 * r.z + 0.12 * t));
        pos.xz += 0.12 * float2(sin(t * 2.1 + q.y * 6), cos(t * 1.7 + q.x * 6)) * t;
        vel = float3(0, 1, 0);
        size = 0.14 + 0.3 * t;
        alpha = smoothstep(0.0, 0.25, t) * (1 - t / life) * 0.30;
    } else {
        bool lava = kind == 1, ember = lava && i % 5 == 4, jet = !lava && i % 6 == 5;
        float slow = lava ? 0.75 : 1;
        // thrown from the rim in a crown; later the closing cavity shoots a thin jet up the middle
        float up = H * (jet ? 0.7 + 0.8 * r.y : 0.12 + 1.1 * r.y * r.y) * slow;
        t -= jet ? 1.5 * sqrt(max(R, 0.05) / g) + 0.12 * r.z : 0.10 * r.z;
        if (t < 0) return o;
        size = e.c.y * mix(0.4, 1.9, pow(q.x, 3.0)) * (lava ? 1.7 : 1);
        if (ember) {
            float life = 0.9 + 1.4 * q.z;
            if (t > life) return o;
            float rise = sqrt(2 * g * up) * 0.5;
            pos = float3(ring.x * R * (0.6 + 0.9 * t * r.z), rise * (1 - exp(-1.5 * t)) / 1.5 + 0.25 * t, ring.y * R * (0.6 + 0.9 * t * r.z));
            pos.xz += 0.08 * float2(sin(t * 5 + q.y * 6), cos(t * 4 + q.x * 6));
            vel = float3(0, rise * exp(-1.5 * t), 0);
            size = 0.012;
            o.heat = 1 - 0.6 * t / life;
            alpha = saturate(3 - 3 * t / life);
        } else {
            float vy = sqrt(2 * g * up), land = 2 * vy / g;
            float side = jet ? 0.12 * vy * r.z : vy * (0.25 + 0.5 * q.y) + 0.4 * R;
            float2 from = ring * R * (jet ? 0.1 : 0.75 + 0.3 * r.z);
            float2 go = ring * side;
            // a slanted hit throws its spray forwards
            go = mix(go, go * (0.6 + 0.8 * saturate(dot(ring, e.b.xy))) + e.b.xy * vy * 0.9, e.b.z);
            float drag = 0.9;
            float age = t;
            if (t > land) {  // back on the surface: some knock out one smaller, lower drop
                if (i % (lava ? 9 : 3) != 0) return o;
                t -= land;
                from += go * (1 - exp(-drag * land)) / drag;
                go *= 0.35;
                vy *= lava ? 0.22 : 0.38;
                size *= 0.55;
                if (t > 2 * vy / g) return o;
            }
            float2 xz = from + go * (1 - exp(-drag * t)) / drag;
            pos = float3(xz.x, vy * t - 0.5 * g * t * t, xz.y);
            vel = float3(go.x * exp(-drag * t), vy - g * t, go.y * exp(-drag * t));
            o.heat = lava ? exp(-age * mix(0.9, 0.3, saturate(size / 0.12))) : 0;  // small drops cool first
        }
    }
    float3 rel = e.pos.xyz + pos - u.camOff.xyz;
    float dist = length(rel);
    if (dist < 0.35 || dist > 160) return o;
    float3 look = rel / dist;
    float speed = length(vel);
    float3 along = vel - look * dot(vel, look);
    float seenSpeed = length(along);
    along = seenSpeed > 0.05 ? along / seenSpeed : normalize(cross(look, float3(0.3, 0.1, 0.9)));
    float3 across = cross(look, along);
    // never thinner than about a pixel: fade instead
    float2 px = float2(u.cleanViewProj[0][1], u.cleanViewProj[1][1]);
    float least = dist * 0.0009 / max(length(px), 0.2);
    alpha *= min(size / least, 1.0);
    size = min(max(size, least), dist * 0.12);  // a drop at the lens must not cover the screen
    float grow = kind == 1 ? 2.6 : 1;
    float stretch = kind == 2 ? 1 : 1 + min(seenSpeed * (kind == 1 ? 0.22 : 0.14), kind == 1 ? 2.2 : 1.6);
    o.uv = float2(vid & 1 ? 1 : -1, vid & 2 ? 1 : -1);
    o.rel = rel + across * o.uv.x * size * grow + along * o.uv.y * size * (stretch + grow - 1);
    o.at = toTarget(u, o.rel);
    o.solid = 1 / grow;
    o.n = float3(alpha, speed, dist);
    if (kind == 2) o.heat = q.y;
    return o;
}

constant uint CROWN_AROUND = 64, CROWN_UP = 8;  // also in metalrt.mm

// the sheet of fluid thrown up around the cavity
vertex Splash crownVertex(constant Uniforms& u [[buffer(0)]], constant Fluids& f [[buffer(9)]],
                          uint vid [[vertex_id]], uint which [[instance_id]]) {
    constant FluidEvent& e = f.ev[which];
    bool lava = e.a.z == 1;
    uint cell = vid / 6, corner = vid % 6;
    uint2 step = uint2(corner == 1 || corner == 2 || corner == 4, corner == 2 || corner == 4 || corner == 5);
    float s = float(cell / CROWN_AROUND + step.y) / CROWN_UP, turn = float((cell % CROWN_AROUND + step.x) % CROWN_AROUND) / CROWN_AROUND;
    float R = e.pos.w, H = e.a.y * (lava ? 0.45 : 0.62), t = e.a.x;
    float T = 2 * sqrt(2 * max(H, 0.01) / 9.81) * (lava ? 1.9 : 1), age = t / T;
    Splash o = {};
    o.at = float4(0, 0, 0, -1);
    o.kind = (lava ? 1 : 0) + 4;
    o.ev = which;
    if (age >= 1) return o;
    float angle = turn * 2 * M_PI_F, sd = e.a.w * 40;
    float lobes = lava ? 0.75 + 0.25 * sin(angle * 5 + sd) : 0.62 + 0.24 * sin(angle * 9 + sd) + 0.14 * sin(angle * 17 + sd * 3);
    float2 ring = float2(cos(angle), sin(angle));
    lobes *= mix(1.0, 0.25 + 1.1 * saturate(0.5 + 0.5 * dot(ring, e.b.xy)), e.b.z);
    float rise = 4 * age * (1 - age) * H * lobes;
    float rad = R * (0.75 + (lava ? 0.45 : 0.6) * sqrt(age)) + rise * s * s * (lava ? 0.18 : 0.38);
    float3 pos = float3(ring.x * rad, rise * s, ring.y * rad);
    pos.xz += e.b.xy * e.b.z * rise * s * 0.6;
    o.rel = e.pos.xyz + pos - u.camOff.xyz;
    o.at = toTarget(u, o.rel);
    o.uv = float2(turn, s);
    o.n = normalize(float3(ring.x, -0.35 * s, ring.y));
    o.heat = lava ? 1 - 0.45 * age - 0.2 * s : age;
    return o;
}

constant uint RING_AROUND = 96, RING_UP = 16;  // also in metalrt.mm

// A point on the skin of the ring: s runs up the outer wall, over the rounded lip and down the inner one.
static float3 ringPoint(constant FluidEvent& e, float angle, float s, float age) {
    bool lava = e.a.z == 1;
    float R = max(e.pos.w, 0.05), H = e.a.y * (lava ? 0.6 : 1.0), sd = e.a.w * 40;
    float2 out = float2(cos(angle), sin(angle));
    float wave = 1 + (lava ? 0.07 : 0.10) * sin(angle * 5 + sd) + 0.05 * sin(angle * 8 - sd * 2 + age * 3);
    wave *= mix(1.0, 0.35 + 0.95 * saturate(0.5 + 0.5 * dot(out, e.b.xy)), e.b.z);  // a slanted hit lifts the far side
    float high = 4 * age * (1 - age) * H * wave;
    float up = max(sin(M_PI_F * s), 0.0), y = high * pow(up, 0.55);
    float share = y / max(high, 1e-4);
    // broad where it leaves the surface, thin at the lip, and slumping outwards as it falls
    float thick = R * (lava ? 0.30 : 0.20) * mix(1.0, 0.38, share) * (1 + 0.8 * age);
    float rad = R * (0.8 + 0.75 * sqrt(age)) + high * share * share * (lava ? 0.12 : 0.30) + thick * cos(M_PI_F * s);
    float2 xz = out * rad + e.b.xy * e.b.z * y * 0.6;
    return float3(xz.x, y, xz.y);
}

// The splash as one body of fluid. The pass has no depth buffer, so columns go from the far side round to the near one.
vertex Splash ringVertex(constant Uniforms& u [[buffer(0)]], constant Fluids& f [[buffer(9)]],
                         uint vid [[vertex_id]], uint which [[instance_id]]) {
    constant FluidEvent& e = f.ev[which];
    bool lava = e.a.z == 1;
    float T = 2 * sqrt(2 * max(e.a.y * (lava ? 0.6 : 1.0), 0.05) / 9.81) * (lava ? 1.9 : 1.15), age = e.a.x / T;
    Splash o = {};
    o.at = float4(0, 0, 0, -1);
    o.kind = (lava ? 1 : 0) + 8;
    o.ev = which;
    if (age >= 1) return o;
    uint cell = vid / 6, corner = vid % 6, column = cell / RING_UP, row = cell % RING_UP;
    uint2 step = uint2(corner == 1 || corner == 2 || corner == 4, corner == 2 || corner == 4 || corner == 5);
    float2 away = e.pos.xz - u.camOff.xz;
    float far = atan2(away.y, away.x), side = column & 1 ? -1 : 1;
    float turn = float(column / 2 + step.x) / (RING_AROUND / 2) * M_PI_F, angle = far + side * turn;
    // the wall facing the eye comes last: the inner one on the far half, the outer one on the near half
    float s = float(row + step.y) / RING_UP;
    if (column / 2 >= RING_AROUND / 4) s = 1 - s;
    float3 p = ringPoint(e, angle, s, age);
    float3 along = ringPoint(e, angle + 0.02, s, age) - ringPoint(e, angle - 0.02, s, age);
    float3 over = ringPoint(e, angle, min(s + 0.02, 1.0), age) - ringPoint(e, angle, max(s - 0.02, 0.0), age);
    float3 n = cross(over, along);
    o.n = length_squared(n) > 1e-14 ? normalize(n) : float3(0, 1, 0);
    o.rel = e.pos.xyz + p - u.camOff.xyz;
    o.at = toTarget(u, o.rel);
    o.uv = float2(angle, sin(M_PI_F * s));
    o.heat = lava ? 1 - 0.5 * age - 0.2 * o.uv.y : age;
    return o;
}

fragment float4 splashFragment(Splash in [[stage_in]], constant Uniforms& u [[buffer(0)]], constant Fluids& f [[buffer(9)]],
                               texture2d<float, access::sample> picture [[texture(0)]],
                               depth2d<float, access::read> depthTex [[texture(1)]]) {
    constexpr sampler sm(filter::linear, address::clamp_to_edge);
    constant FluidEvent& e = f.ev[in.ev];
    float2 size = float2(picture.get_width(), picture.get_height()), uv = in.at.xy / size;
    float d = depthTex.read(uint2(in.at.xy)), dist = length(in.rel);
    float behind = isSky(d) ? 1e5 : length(unproject(u, uv, d));
    if (behind < dist - 0.02) discard_fragment();
    if (in.rel.y + u.camOff.y < e.pos.y - 0.03) discard_fragment();
    float3 look = in.rel / dist;
    float sunLum = u.sunColor.w > 0.5 ? luma(u.sunColor.rgb) * e.b.w : 0;
    float3 light = u.skyColor.rgb * 0.55 * e.b.w + u.sunColor.rgb * 0.75 * (u.sunColor.w > 0.5 ? e.b.w : 0) + float3(1, 0.75, 0.5) * 0.6 * e.d.w + 0.03;
    uint kind = in.kind & 3;
    float3 n;
    float alpha = 1, thick = 1;
    if (in.kind & 8) {
        n = normalize(in.n);
        if (dot(n, look) > 0) discard_fragment();  // the skin turned away from the eye
        float swirl = vnoise(float2(in.uv.x * 40, in.uv.y * 14 - e.a.x * 9), int2(512, 512), 0) - 0.5;
        n = normalize(n + swirl * float3(0.18, 0.10, 0.18));
        thick = 0.5 + swirl;
        // melts into the surface at its foot, and away at the very end
        alpha = smoothstep(0.0, 0.3, in.uv.y) * (kind == 1 ? 1 : 1 - smoothstep(0.85, 1.0, in.heat));
    } else if (in.kind & 4) {
        n = normalize(in.n);
        if (dot(n, look) > 0) n = -n;
        float veins = vnoise(float2(in.uv.x * 512, in.uv.y * 60 - e.a.x * 90), int2(48, 40), 0);
        n = normalize(n + (veins - 0.5) * float3(0.5, 0.3, 0.5));
        alpha = kind == 1 ? smoothstep(1.0, 0.85, in.uv.y + 0.25 * veins)
                          : smoothstep(1.0, 0.55, in.uv.y + 0.45 * veins) * (1 - in.heat * in.heat);
        thick = veins;
    } else {
        float r2 = length_squared(in.uv);
        if (r2 > 1) discard_fragment();
        alpha = in.n.x;
        if (kind == 2) {
            float soft = (1 - r2) * (1 - r2) * saturate((behind - dist) * 3);
            return float4(min(light * 1.1 + 0.08, 1.0) * soft * alpha, soft * alpha);
        }
        float2 q = in.uv / in.solid;
        float in2 = dot(q, q);
        if (kind == 1 && in2 > 1) {  // the glow around a hot drop, added to the picture
            float glow = (1 - r2) * (1 - r2) * in.heat * in.heat * 0.30 * alpha;
            return float4(float3(1, 0.38, 0.08) * glow, 0);
        }
        float3 x = normalize(cross(look, float3(0, 1, 0) + look.zxy * 0.01)), y = cross(x, look);
        n = normalize(x * q.x + y * q.y - look * sqrt(saturate(1 - in2)));
        alpha *= smoothstep(1.0, 0.75, in2);
        thick = 0.5;
    }
    float nv = saturate(dot(n, -look));
    if (kind == 1) {
        // a cooling skin cracks open where the melt is thickest
        float3 c = molten(in.heat * (0.6 + 0.5 * nv) + 0.15 * (thick - 0.5));
        return float4(c * alpha, alpha);
    }
    // water: what is behind, bent, with the sky mirrored at the rim and the sun in the middle
    float2 bend = float2(dot(n, normalize(cross(look, float3(0, 1, 0)))), n.y) * 0.05 / (0.6 + dist * 0.15);
    float3 through = picture.sample(sm, uv + bend).rgb * (in.kind & 8 ? float3(0.50, 0.78, 1.0) : float3(0.93, 0.98, 1.0));
    float fresnel = 0.04 + 0.96 * pow(1 - nv, 4.0);
    float3 up = reflect(look, n);
    float3 mirrored = mix(light * 0.45, light, saturate(up.y * 0.5 + 0.5));
    float spark = sunLum > 0 ? pow(saturate(dot(up, u.sunDir.xyz)), 90.0) * 1.5 * saturate(sunLum * 4) : 0;
    float through_ = pow(saturate(dot(look, u.sunDir.xyz)), 6.0) * sunLum * 0.5;  // lit from behind, spray flares up
    float froth = in.kind & 8 ? 0.10 + 0.45 * smoothstep(0.86, 1.0, in.uv.y) : in.kind & 4 ? 0.22 + 0.5 * smoothstep(0.45, 0.85, thick) : 0.38;
    float3 c = mix(mix(through, min(light * 1.05, 1.0), froth), mirrored, fresnel * 0.7) + spark + through_;
    return float4(min(c, 1.0) * alpha, alpha);
}
