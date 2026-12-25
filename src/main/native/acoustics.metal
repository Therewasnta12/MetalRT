// Acoustic ray tracing over a voxel grid around the listener. One block is one metre.
// Voxel: bits 0-3 material, then 4 bits each of x, y, z coverage (share of the cross section a ray along that axis hits).
#include <metal_stdlib>
using namespace metal;

constant int3 GRID = int3(128, 64, 128);
constant uint WATER = 9;
constant int MAX_SOURCES = 64;
constant float SPEED = 343.0;
constant float EARLY_SECONDS = 0.08;
// wavelengths at the three band centres: 250 Hz, 1 kHz, 4 kHz
constant float3 WAVELENGTH = float3(1.37, 0.343, 0.086);

struct Material {
    float4 absorbScatter; // absorption low/mid/high, scattering
    float4 reflect;       // reflected share low/mid/high
    float4 loss;          // transmission loss in dB per block; for water, per surface crossed
};

struct Params {
    float4 listener; // grid coordinates
    uint rays, bounces, sources, connectBounces;
    float4 source[MAX_SOURCES];
    Material material[13];
};

struct RayStat {
    float length, hits, escapes, first;
    float4 absorb;
};

struct Connection {
    float4 early; // energy per band, w = delay * mid energy
    float4 late;
};

struct Direct {
    float4 gain; // per band, w = share of unobstructed probe rays
    float4 info; // x = reached by diffraction
};

static uint voxel(device const ushort *grid, int3 c) {
    if (any(c < 0) || any(c >= GRID)) return 0;
    return grid[c.x + GRID.x * (c.z + GRID.z * c.y)];
}

static float3 coverage(uint v) {
    return float3((v >> 4) & 15, (v >> 8) & 15, (v >> 12) & 15) / 15.0;
}

struct Walk {
    int3 cell, step;
    float3 next, delta;
};

static Walk walk(float3 from, float3 dir) {
    Walk w;
    w.cell = int3(floor(from));
    w.step = int3(sign(dir));
    w.delta = 1.0 / max(abs(dir), 1e-6);
    float3 frac = from - floor(from);
    w.next = w.delta * select(frac, 1.0 - frac, dir > 0);
    return w;
}

/** Share of the amplitude that gets from a to b straight through everything in between. */
static float3 transmit(device const ushort *grid, constant Params &p, float3 a, float3 b) {
    float len = distance(a, b);
    if (len < 1e-3) return 1.0;
    float3 dir = (b - a) / len, weight = abs(dir) / dot(abs(dir), float3(1.0));
    Walk w = walk(a, dir);
    // the blocks holding the two ends never count: block sounds start inside a block
    int3 from = w.cell, to = int3(floor(b));
    bool wet = (voxel(grid, from) & 15) == WATER;
    float3 db = 0;
    float t = 0;
    for (int i = 0; i < 256 && t < len; i++) {
        float exit = min(min(w.next.x, w.next.y), w.next.z);
        uint v = voxel(grid, w.cell);
        uint m = v & 15;
        if (all(w.cell == to)) {
            if ((m == WATER || m == 0) && wet != (m == WATER)) db += p.material[WATER].loss.xyz;
            break;
        }
        if (m == 0 || m == WATER) {
            if (wet != (m == WATER)) db += p.material[WATER].loss.xyz;
            wet = m == WATER;
        } else if (any(w.cell != from)) {
            db += p.material[m].loss.xyz * (min(exit, len) - t) * dot(coverage(v), weight);
        }
        if (min(db.x, min(db.y, db.z)) > 120) break;
        t = exit;
        if (w.next.x <= exit) { w.next.x += w.delta.x; w.cell.x += w.step.x; }
        else if (w.next.y <= exit) { w.next.y += w.delta.y; w.cell.y += w.step.y; }
        else { w.next.z += w.delta.z; w.cell.z += w.step.z; }
    }
    return pow(10.0, -db / 20.0);
}

struct Hit {
    float t;
    float3 normal;
    uint material;
};

/** First reflecting surface: a block face, or the water surface from either side. t < 0 means the ray got away. */
static Hit trace(device const ushort *grid, float3 origin, float3 dir) {
    Walk w = walk(origin, dir);
    bool wet = (voxel(grid, w.cell) & 15) == WATER;
    for (int i = 0; i < 256; i++) {
        int axis = w.next.x < w.next.y ? (w.next.x < w.next.z ? 0 : 2) : (w.next.y < w.next.z ? 1 : 2);
        float t = w.next[axis];
        w.next[axis] += w.delta[axis];
        w.cell[axis] += w.step[axis];
        if (any(w.cell < 0) || any(w.cell >= GRID)) break;
        uint v = voxel(grid, w.cell);
        uint m = v & 15;
        bool solid = m != 0 && m != WATER && coverage(v)[axis] >= 0.3;
        bool surface = (m == WATER && !wet) || (m == 0 && wet);
        if (solid || surface) {
            float3 n = 0;
            n[axis] = -float(w.step[axis]);
            return Hit{t, n, surface ? WATER : m};
        }
    }
    return Hit{-1.0, float3(0), 0};
}

static float random(thread uint &state) {
    state = state * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28) + 4)) ^ state) * 277803737u;
    return float((word >> 22) ^ word) / 4294967296.0;
}

static float3 sphere(thread uint &seed) {
    float z = random(seed) * 2 - 1, a = random(seed) * 2 * M_PI_F;
    return float3(sqrt(1 - z * z) * float2(cos(a), sin(a)), z);
}

/**
 * Paths start at the listener and are connected to every source at each bounce (the same paths a source would
 * send, run backwards, so one set of rays serves all sources). The seeds are fixed, so a still scene gives
 * the same answer every update.
 */
kernel void traceRays(device const ushort *grid [[buffer(0)]], constant Params &p [[buffer(1)]],
        device RayStat *stats [[buffer(2)]], device Connection *connections [[buffer(3)]],
        uint ray [[thread_position_in_grid]]) {
    uint seed = ray * 9973u + 1u;
    float3 pos = p.listener.xyz, dir = sphere(seed), power = 1.0;
    float travelled = 0;
    RayStat s = {0, 0, 0, 0, float4(0)};
    device Connection *out = connections + ray * p.sources;
    for (uint i = 0; i < p.sources; i++) out[i] = {float4(0), float4(0)};
    for (uint bounce = 0; bounce < p.bounces; bounce++) {
        Hit h = trace(grid, pos, dir);
        if (h.t < 0) {
            s.escapes += 1;
            break;
        }
        Material m = p.material[h.material];
        pos += dir * h.t + h.normal * 0.01;
        travelled += h.t;
        s.length += h.t;
        s.hits += 1;
        if (bounce == 0) s.first = h.t;
        s.absorb.xyz += m.absorbScatter.xyz;
        power *= m.reflect.xyz;
        for (uint i = 0; i < p.sources && bounce < p.connectBounces; i++) {
            float3 to = p.source[i].xyz;
            float total = travelled + distance(pos, to);
            float3 amplitude = transmit(grid, p, pos, to);
            float3 energy = power * amplitude * amplitude / (1 + total / 16) / 8.0; // fixed, so more bounces only ever add energy
            if (total < EARLY_SECONDS * SPEED) out[i].early += float4(energy, energy.y * total / SPEED);
            else out[i].late.xyz += energy;
        }
        if (random(seed) < m.absorbScatter.w) {
            dir = normalize(h.normal + sphere(seed) * 0.999);
        } else {
            dir = reflect(dir, h.normal);
        }
    }
    stats[ray] = s;
}

/** Straight path through walls, and for hidden sources the shortest one-bend path around them. */
kernel void directPaths(device const ushort *grid [[buffer(0)]], constant Params &p [[buffer(1)]],
        device Direct *result [[buffer(2)]], uint i [[thread_position_in_grid]]) {
    float3 ear = p.listener.xyz, src = p.source[i].xyz;
    float3 sum = 0;
    float open = 0;
    // several probes, so a source half behind an edge is half muffled
    for (int k = 0; k < 9; k++) {
        float3 to = src;
        if (k > 0) {
            float3 corner = float3((k - 1) & 1, ((k - 1) >> 1) & 1, ((k - 1) >> 2) & 1) - 0.5;
            float3 moved = src + corner * 0.7;
            uint m = voxel(grid, int3(floor(moved))) & 15;
            if (m == 0 || all(floor(moved) == floor(src))) to = moved;
        }
        float3 t = transmit(grid, p, ear, to);
        sum += t;
        open += t.y > 0.9 ? 1.0 : 0.0;
    }
    float3 gain = sum / 9;
    float clear = open / 9, around = 0;
    if (clear < 0.99) {
        float len = max(distance(ear, src), 1e-3), best = 1e9;
        float3 d = (src - ear) / len;
        float3 u = normalize(cross(d, abs(d.y) < 0.9 ? float3(0, 1, 0) : float3(1, 0, 0))), v = cross(d, u);
        Hit h = trace(grid, ear, d);
        float3 pivot[2] = {(ear + src) * 0.5, h.t > 0 && h.t < len ? ear + d * h.t : (ear + src) * 0.5};
        float radius[6] = {1, 2, 3, 4.5, 6, 9};
        for (int c = 0; c < 2; c++)
            for (int r = 0; r < 6; r++)
                for (int a = 0; a < 8; a++) {
                    float angle = a * M_PI_F / 4;
                    float3 point = pivot[c] + (u * cos(angle) + v * sin(angle)) * radius[r];
                    float detour = distance(ear, point) + distance(point, src) - len;
                    uint m = voxel(grid, int3(floor(point))) & 15;
                    if (detour >= best || (m != 0 && m != WATER)) continue;
                    if (transmit(grid, p, ear, point).y > 0.9 && transmit(grid, p, point, src).y > 0.9) best = detour;
                }
        if (best < 1e8) {
            // Maekawa's barrier formula: the longer the detour in wavelengths, the weaker
            float3 bent = 1.0 / sqrt(3.0 + 20.0 * (2.0 * best / WAVELENGTH));
            around = any(bent > gain) ? 1 : 0;
            gain = max(gain, bent);
        }
    }
    result[i] = {float4(gain, clear), float4(around, 0, 0, 0)};
}
