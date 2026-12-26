// Appended to rt.metal: sky, clouds, fog and camera effects. The Cine struct and the helpers other passes need
// (filmic, skyLight, cloudShade, haze) live in rt.metal.

// ---- atmosphere, in kilometres (coefficients from Hillaire 2020, with half as much ozone again for deeper sunsets) ----

constant float R_GROUND = 6360, R_TOP = 6460;

struct Air {
    float3 rayleigh, extinction;
    float mie;
};

static Air airAt(float h, float haze) {
    h = max(h, 0.0);
    float3 ray = float3(5.802, 13.558, 33.1) * 1e-3 * exp(-h / 8);
    float mie = 3.996e-3 * haze * exp(-h / 1.2);
    // ozone takes the green out of long grazing paths: without it twilight is grey instead of violet
    float3 ozone = float3(0.650, 1.881, 0.085) * 1.5e-3 * max(0.0, 1 - abs(h - 25) / 15);
    return {ray, ray + mie * 1.11 + ozone, mie};
}

// distance along the ray to a sphere around the planet's centre, -1 when missed
static float toSphere(float r, float mu, float radius) {
    float b = r * mu, disc = b * b - r * r + radius * radius;
    if (disc < 0) return -1;
    float s = sqrt(disc);
    return -b - s > 0 ? -b - s : -b + s > 0 ? -b + s : -1;
}

// light left after crossing the air from height h (km) towards a direction whose upward part is mu
static float3 airLight(texture2d<float, access::sample> lut, float h, float mu) {
    float r = R_GROUND + max(h, 0.0), horizon = -sqrt(max(0.0, 1 - (R_GROUND / r) * (R_GROUND / r)));
    float above = smoothstep(-0.005, 0.005, mu - horizon);  // the planet itself is in the way, softened by the sun's size
    return lut.sample(lutSampler, float2((mu + 0.3) / 1.3, sqrt(saturate(h / 100)))).rgb * above;
}

kernel void transmittanceKernel(texture2d<float, access::write> out [[texture(0)]], constant Cine& k [[buffer(8)]],
                                uint2 id [[thread_position_in_grid]]) {
    float2 uv = float2(id) / float2(out.get_width() - 1, out.get_height() - 1);
    float mu = uv.x * 1.3 - 0.3, h = uv.y * uv.y * 100, r = R_GROUND + h;
    float end = max(toSphere(r, mu, R_TOP), 0.0), dt = end / 48;
    float3 depth = 0;
    for (int i = 0; i < 48; i++) {
        float t = (i + 0.5) * dt;
        depth += airAt(sqrt(r * r + t * t + 2 * r * t * mu) - R_GROUND, k.sky.y).extinction * dt;
    }
    out.write(float4(exp(-depth), 1), id);
}

// Light that has bounced around in the air many times, as a table over sun height and altitude.
kernel void scatterKernel(texture2d<float, access::write> out [[texture(0)]],
                          texture2d<float, access::sample> trans [[texture(1)]], constant Cine& k [[buffer(8)]],
                          uint2 id [[thread_position_in_grid]]) {
    float2 uv = (float2(id) + 0.5) / float2(out.get_width(), out.get_height());
    float sunMu = uv.x * 2 - 1, r0 = R_GROUND + max(uv.y * 100, 0.01);
    float3 sun = float3(sqrt(1 - sunMu * sunMu), sunMu, 0), light = 0, again = 0;
    for (int i = 0; i < 64; i++) {
        float z = 1 - (i + 0.5) / 32, a = i * 2.399963, s = sqrt(1 - z * z);
        float3 d = float3(s * cos(a), z, s * sin(a));
        float ground = toSphere(r0, d.y, R_GROUND), end = ground > 0 ? ground : toSphere(r0, d.y, R_TOP);
        float dt = end / 20;
        float3 left = 1;
        for (int j = 0; j < 20; j++) {
            float3 p = float3(0, r0, 0) + d * ((j + 0.5) * dt);
            float r = length(p);
            Air air = airAt(r - R_GROUND, k.sky.y);
            float3 step = exp(-air.extinction * dt), scatter = air.rayleigh + air.mie;
            float3 part = (scatter - scatter * step) / max(air.extinction, 1e-7);
            light += left * part * airLight(trans, r - R_GROUND, dot(p / r, sun)) / (4 * M_PI_F);
            again += left * part;
            left *= step;
        }
        if (ground > 0) {
            float3 n = (float3(0, r0, 0) + d * end) / R_GROUND;
            light += left * airLight(trans, 0, dot(n, sun)) * saturate(dot(n, sun)) * 0.3 / M_PI_F;
        }
    }
    out.write(float4(light / 64 / (1 - again / 64), 1), id);
}

static float mieLobe(float c, float g) {
    return 3 / (8 * M_PI_F) * (1 - g * g) * (1 + c * c) / ((2 + g * g) * pow(max(1 + g * g - 2 * g * c, 1e-4), 1.5));
}

// Colour of the bare sky in every direction, without the sun's disc. Stored exposed: a night sky is too faint for 16 bits.
kernel void skyViewKernel(texture2d<float, access::write> out [[texture(0)]],
                          texture2d<float, access::sample> trans [[texture(1)]],
                          texture2d<float, access::sample> multi [[texture(2)]], constant Cine& k [[buffer(8)]],
                          uint2 id [[thread_position_in_grid]]) {
    float3 d = skyDirection((float2(id) + 0.5) / float2(out.get_width(), out.get_height()));
    // Minecraft's land ends long before the planet does: below the horizon there is haze, for the last blocks to fade into
    float down = saturate(-d.y);
    d = normalize(float3(d.x, max(d.y, 0.012), d.z));
    float r0 = R_GROUND + 0.05 + max(k.cam.y - 63, 0.0) * 0.001;
    float ground = toSphere(r0, d.y, R_GROUND), end = ground > 0 ? ground : toSphere(r0, d.y, R_TOP);
    float3 total = 0;
    for (int body = 0; body < 2; body++) {
        float3 sun = body ? k.moon.xyz : k.sun.xyz;
        float power = body ? k.moon.w * MOONLIGHT : 1;
        if (power <= 0 || sun.y < -0.35) continue;
        float c = dot(d, sun), rayleigh = 3 / (16 * M_PI_F) * (1 + c * c);
        float mie = mieLobe(c, 0.8);
        float3 light = 0, left = 1;
        float before = 0;
        for (int i = 0; i < 28; i++) {
            float x = (i + 1) / 28.0, t = end * x * x, dt = t - before;  // short steps close by, where the air is thick
            float3 p = float3(0, r0, 0) + d * (before + dt * 0.4);
            before = t;
            float r = length(p), h = r - R_GROUND, mu = dot(p / r, sun);
            Air air = airAt(h, k.sky.y);
            float3 step = exp(-air.extinction * dt);
            float3 many = multi.sample(lutSampler, float2(mu * 0.5 + 0.5, h / 100)).rgb;
            float3 s = airLight(trans, h, mu) * (air.rayleigh * rayleigh + air.mie * mie) + many * (air.rayleigh + air.mie);
            light += left * (s - s * step) / max(air.extinction, 1e-7);
            left *= step;
        }
        if (ground > 0) light += left * airLight(trans, 0, sun.y) * saturate(sun.y) * 0.1 / M_PI_F;
        total += light * power;
    }
    total += float3(0.6, 0.85, 1.3) * 2.2e-6;  // airglow: a moonless night is not black
    // an overcast sky loses its colour and some of its light
    total = mix(total, luma(total) * float3(0.92, 0.98, 1.08), 0.75 * k.weather.x) * (1 - 0.55 * k.weather.x - 0.25 * k.weather.y);
    out.write(float4(total * exposure(k) * mix(1.0, 0.5, smoothstep(0.0, 0.9, down)), 1), id);
}

// ---- cloud noise, made once; every layer repeats at the texture's edge ----

static float3 lattice(int3 c, int period, uint salt) {
    c = ((c % period) + period) % period;
    uint h = hash(uint(c.x) + hash(uint(c.y) + hash(uint(c.z) + salt)));
    return float3(h & 1023, (h >> 10) & 1023, (h >> 20) & 1023) / 1023;
}

static float worley(float3 p, int period, uint salt) {
    p *= period;
    int3 c = int3(floor(p));
    float best = 1;
    for (int i = 0; i < 27; i++) {
        int3 o = int3(i % 3, i / 3 % 3, i / 9) - 1;
        best = min(best, length_squared(float3(c + o) + lattice(c + o, period, salt) - p));
    }
    return 1 - saturate(sqrt(best));
}

static float gradientNoise(float3 p, int period, uint salt) {
    p *= period;
    int3 c = int3(floor(p));
    float3 f = p - float3(c), w = f * f * f * (f * (f * 6 - 15) + 10);
    float v[8];
    for (int i = 0; i < 8; i++) {
        int3 o = int3(i & 1, i >> 1 & 1, i >> 2);
        v[i] = dot(lattice(c + o, period, salt) * 2 - 1, f - float3(o));
    }
    return mix(mix(mix(v[0], v[1], w.x), mix(v[2], v[3], w.x), w.y), mix(mix(v[4], v[5], w.x), mix(v[6], v[7], w.x), w.y), w.z);
}

// red: billows, green: fine wisps
kernel void cloudNoiseKernel(texture3d<float, access::write> out [[texture(0)]], uint3 id [[thread_position_in_grid]]) {
    float3 p = (float3(id) + 0.5) / float3(out.get_width(), out.get_height(), out.get_depth());
    float soft = 0, amp = 0.55;
    for (int i = 0; i < 4; i++, amp *= 0.5) soft += gradientNoise(p, 4 << i, 7 + i) * amp;
    float puffs = worley(p, 4, 1) * 0.6 + worley(p, 9, 2) * 0.28 + worley(p, 18, 3) * 0.12;
    float fine = worley(p, 8, 4) * 0.55 + worley(p, 17, 5) * 0.3 + worley(p, 32, 6) * 0.15;
    out.write(float4(saturate(mix(puffs, soft + 0.5, 0.42) * 1.25 - 0.1), fine, 0, 1), id);
}

// Where clouds gather. red: cover, already spread evenly over 0..1; green: how tall they grow
kernel void weatherKernel(texture2d<float, access::write> out [[texture(0)]], uint2 id [[thread_position_in_grid]]) {
    float3 p = float3((float2(id) + 0.5) / float(out.get_width()), 0.37);
    float cover = 0, tall = 0, amp = 0.5;
    for (int i = 0; i < 5; i++, amp *= 0.5) {
        cover += gradientNoise(p, 6 << i, 21 + i) * amp;
        tall += gradientNoise(p, 4 << i, 41 + i) * amp;
    }
    out.write(float4(smoothstep(-0.3, 0.3, cover), saturate(tall * 1.6 + 0.5), 0, 1), id);
}

// ---- clouds ----

constexpr sampler tiled(filter::linear, address::repeat);

struct CloudMaps {
    texture3d<float, access::sample> noise;
    texture2d<float, access::sample> weather, trans, skyView;
};

// p: x and z in blocks (wrapped every 8192), y is altitude. Returns extinction per block.
static float cloudDensity(constant Cine& k, CloudMaps m, float3 p, bool detail) {
    float h = (p.y - k.cloud.z) / k.cloud.w;
    if (h <= 0 || h >= 1) return 0;
    float2 drift = float2(k.wind.x, k.wind.y);
    float2 w = m.weather.sample(tiled, (p.xz + drift) / 8192, level(0)).rg;
    // a second pattern moving the other way lets clouds form and dissolve instead of only passing by
    w.r = saturate((w.r * 0.7 + m.weather.sample(tiled, (p.zx - drift * 0.5) / 4096, level(0)).r * 0.3 - 0.5) * 1.25 + 0.5);
    float cover = saturate((w.r - (1 - k.cloud.y * 1.2)) / 0.4);
    if (cover <= 0) return 0;
    float top = mix(0.35, 1.0, w.g * (0.5 + 0.5 * cover));
    float shape = smoothstep(0.0, 0.08, h) * smoothstep(top, top * 0.35, h);  // flat base, rounded head
    float n = m.noise.sample(tiled, float3(p.x + drift.x, p.y * 1.3, p.z + drift.y) / 512, level(0)).r;
    float d = saturate((n * shape - (1 - cover * 0.85)) / 0.3 + shape * cover * 0.2);
    if (d <= 0) return 0;
    if (detail) {
        float f = m.noise.sample(tiled, float3(p.x + drift.x * 1.5, p.y - k.wind.z, p.z + drift.y * 1.5) / 128, level(0)).g;
        d = saturate(d - (1 - d) * mix(1 - f, f, saturate(h * 4)) * 0.6);  // ragged below, billowing above
    }
    return d * 0.075 * (1 + k.weather.x + k.weather.y);
}

struct Cloud {
    float3 light;
    float left, dist;
};

// d from the camera. Light is exposed, like the sky.
static Cloud marchClouds(constant Cine& k, CloudMaps m, float3 d, int steps, int lightSteps, float jitter, bool detail) {
    Cloud out = {float3(0), 1, 1e5};
    float y = k.cam.y, low = k.cloud.z - y, high = low + k.cloud.w;
    float a = 0, b = 6000;
    if (abs(d.y) > 1e-4) {
        float2 t = float2(low, high) / d.y;
        a = max(min(t.x, t.y), 0.0);
        b = min(max(t.x, t.y), b);
    } else if (low > 0 || high < 0) return out;
    if (b <= a || a > 6000) return out;
    b = min(b, a + k.cloud.w * 7);  // seen edge on, the far half is hidden by the near one anyway
    float3 origin = float3(k.cam.x, y, k.cam.z);

    float3 sunDir = k.sun.y > -0.09 ? k.sun.xyz : k.moon.xyz;  // clouds still catch the sun after it left the ground
    float power = k.sun.y > -0.09 ? 1 : k.moon.w * MOONLIGHT;
    float3 sun = airLight(m.trans, 3.5, sunDir.y) * power * exposure(k) * (1 - 0.7 * k.weather.x);  // more layers above
    // light from the rest of the sky: blue from above, the horizon's colour from the side
    float3 above = m.skyView.sample(lutSampler, skyUv(float3(0, 1, 0))).rgb;
    float3 side = (m.skyView.sample(panorama, skyUv(normalize(float3(d.x, 0.12, d.z)))).rgb
                   + m.skyView.sample(panorama, skyUv(normalize(float3(sunDir.x, 0.12, sunDir.z)))).rgb) * 0.5;
    float3 flash = detail ? float3(0.75, 0.8, 1) * k.weather.z * 2.5 : float3(0);  // not into the sky map: it would linger there
    float c = dot(d, sunDir), dt = (b - a) / steps, seen = 0, where = 0;
    float phase = mix(mieLobe(c, 0.75), mieLobe(c, -0.15), 0.45), wide = mieLobe(c, 0.35);
    float lightLeft = k.cloud.w * 0.5 / max(lightSteps, 1);
    for (int i = 0; i < steps && out.left > 0.02; i++) {
        float t = a + (i + jitter) * dt;
        float3 p = origin + d * t;
        float sigma = cloudDensity(k, m, p, detail);
        if (sigma <= 0) continue;
        float depth = 0;
        for (int j = 0; j < lightSteps; j++) {
            float s = lightLeft * (j + 0.5) * (0.4 + 0.3 * j);
            depth += cloudDensity(k, m, p + sunDir * s, false) * lightLeft * (0.4 + 0.6 * j);
        }
        float h = saturate((p.y - k.cloud.z) / k.cloud.w);
        // the second term stands in for light scattered many times: it reaches deeper and has no direction
        float3 lit = flash * (0.3 + h) / (1 + length_squared(d.xz * t - k.bolt.xz) / 40000);
        float3 s = sun * (exp(-depth) * phase + 0.55 * exp(-depth * 0.2) * wide) * 1.35
                 + (above * (0.35 + 0.65 * h) + side * (0.55 - 0.2 * h)) * (1 - 0.35 * k.weather.x) + lit;
        float step = exp(-sigma * dt), part = out.left * (1 - step);
        out.light += s * part;
        where += t * part;
        seen += part;
        out.left *= step;
    }
    if (seen > 0) out.dist = where / seen;
    if (out.left <= 0.02) out.left = 0;
    return out;
}

// distant clouds sink into the air in front of them
static Cloud hazed(constant Cine& k, Cloud c, float3 sky) {
    float clear = exp(-c.dist / 3200) * (1 - smoothstep(4200.0, 6000.0, c.dist));
    if (c.dist > 9e4) return c;
    c.light = mix(sky * (1 - c.left), c.light, clear);
    return c;
}

// Clouds at reduced size, averaged over frames. rgb light, a what shines through; dist for whatever stands in between.
kernel void cloudKernel(constant Cine& k [[buffer(8)]], texture2d<float, access::write> out [[texture(0)]],
                        texture2d<float, access::write> outDist [[texture(1)]],
                        texture2d<float, access::sample> old [[texture(2)]],
                        texture2d<float, access::read> oldDist [[texture(3)]],
                        texture3d<float, access::sample> noise [[texture(4)]],
                        texture2d<float, access::sample> weather [[texture(5)]],
                        texture2d<float, access::sample> trans [[texture(6)]],
                        texture2d<float, access::sample> skyView [[texture(7)]],
                        depth2d<float, access::read> lastDepth [[texture(8)]],
                        uint2 id [[thread_position_in_grid]]) {
    float2 size = float2(out.get_width(), out.get_height()), uv = (float2(id) + 0.5) / size;
    // Walls all around this pixel last frame: nothing to draw. The margin covers quick turns.
    if (k.quality.w > 0.5) {
        int2 dsize = int2(lastDepth.get_width(), lastDepth.get_height()), at = int2(uv * float2(dsize));
        bool open = false;
        for (int i = 0; i < 9 && !open; i++) {
            int2 q = clamp(at + int2(i % 3 - 1, i / 3 - 1) * dsize.y / 12, int2(0), dsize - 1);
            open = isSky(lastDepth.read(uint2(q)));
        }
        if (!open) {
            out.write(float4(0, 0, 0, -1), id);  // -1: unknown, the sky map stands in
            outDist.write(float4(1e5), id);
            return;
        }
    }
    float3 d = cineDirection(k, uv);
    float jitter = fract(52.9829189 * fract(dot(float2(id), float2(0.06711056, 0.00583715))) + k.cam.w * 0.61803399);
    CloudMaps m = {noise, weather, trans, skyView};
    Cloud c = hazed(k, marchClouds(k, m, d, int(k.quality.x), int(k.quality.y), jitter, true),
                    skyView.sample(panorama, skyUv(d)).rgb);
    float4 now = float4(c.light, c.left);
    if (k.moved.w < 0.5) {
        float far = min(c.dist, 3000.0);
        float4 clip = k.prevViewProj * float4(d * far + k.moved.xyz, 1);
        float2 was = clip.xy / clip.w * 0.5 + 0.5;
        if (clip.w > 0 && all(was > 0) && all(was < 1)) {
            float4 h = old.sample(lutSampler, was);
            float hd = oldDist.read(uint2(was * size)).r;
            bool same = far < 400 ? abs(hd - c.dist) < 0.4 * far + 40 : true;  // flying through them there is little to reuse
            if (h.a >= 0 && same) now = mix(h, now, k.weather.z > 0 ? 0.5 : 0.09);
        }
    }
    out.write(now, id);
    outDist.write(float4(min(c.dist, 6e4)), id);
}

// Sky and clouds all around the camera, for reflections and bounce light. A quarter of it is renewed each frame.
kernel void skyMapKernel(constant Cine& k [[buffer(8)]], texture2d<float, access::read_write> map [[texture(0)]],
                         texture3d<float, access::sample> noise [[texture(1)]],
                         texture2d<float, access::sample> weather [[texture(2)]],
                         texture2d<float, access::sample> trans [[texture(3)]],
                         texture2d<float, access::sample> skyView [[texture(4)]],
                         uint2 id [[thread_position_in_grid]]) {
    bool reset = k.moved.w > 0.5;
    if (!reset && ((id.x & 1) + (id.y & 1) * 2) != uint(k.cam.w) % 4) return;
    float3 d = skyDirection((float2(id) + 0.5) / float2(map.get_width(), map.get_height()));
    float3 light = skyView.sample(panorama, skyUv(d)).rgb;
    if (k.cloud.x > 0.5) {
        Cloud c = hazed(k, marchClouds(k, {noise, weather, trans, skyView}, d, 14, 3, 0.5, false), light);
        light = light * c.left + c.light;
    }
    float4 now = float4(filmic(light), 1);
    map.write(reset ? now : mix(map.read(id), now, 0.35), id);
}

// Sunlight let through by the clouds, looked up where the ray to the sun enters them. 2048 blocks across.
kernel void cloudShadowKernel(constant Cine& k [[buffer(8)]], texture2d<float, access::write> out [[texture(0)]],
                              texture3d<float, access::sample> noise [[texture(1)]],
                              texture2d<float, access::sample> weather [[texture(2)]],
                              texture2d<float, access::sample> none [[texture(3)]],
                              uint2 id [[thread_position_in_grid]]) {
    float2 rel = ((float2(id) + 0.5) / float(out.get_width()) - 0.5) * CLOUD_SHADOW_SPAN;
    float3 light = k.light.xyz;
    float slope = max(light.y, 0.15), dt = k.cloud.w / 8;
    float3 p = float3(k.cam.x + rel.x, k.cloud.z, k.cam.z + rel.y);
    float depth = 0;
    CloudMaps m = {noise, weather, none, none};
    for (int i = 0; i < 8; i++)
        depth += cloudDensity(k, m, p + float3(light.x / slope, 1, light.z / slope) * ((i + 0.5) * dt), false) * dt;
    out.write(float4(exp(-depth * 0.5)), id);
}

// ---- the finished sky ----

static float3 stars(float3 d, float seconds) {
    float3 sum = 0;
    for (int layer = 0; layer < 2; layer++) {
        float3 p = d * (layer ? 170.0 : 85.0), c = floor(p);
        uint h = hash(uint(int(c.x) + 512) + hash(uint(int(c.y) + 512) + hash(uint(int(c.z) + 512) + layer)));
        if ((h & 255) > (layer ? 9 : 4)) continue;
        float3 at = c + 0.25 + 0.5 * float3((h >> 8) & 255, (h >> 16) & 255, h >> 24) / 255;
        float off = length(cross(normalize(at), d)) * (layer ? 170 : 85), size = float((h >> 12) & 63) / 63;
        float twinkle = 0.8 + 0.2 * sin(seconds * (2 + size * 4) + float(h & 1023));
        float3 tint = mix(float3(1, 0.78, 0.6), float3(0.65, 0.8, 1), float((h >> 18) & 63) / 63);
        sum += tint * smoothstep(0.16, 0.0, off) * (0.15 + size * size * size * 1.6) * twinkle;
    }
    return sum;
}

kernel void skyKernel(constant Cine& k [[buffer(8)]], texture2d<float, access::write> out [[texture(0)]],
                      texture2d<float, access::sample> skyView [[texture(1)]],
                      texture2d<float, access::sample> trans [[texture(2)]],
                      texture2d<float, access::sample> clouds [[texture(3)]],
                      texture2d<float, access::sample> map [[texture(4)]],
                      texture3d<float, access::sample> noise [[texture(5)]],
                      uint2 id [[thread_position_in_grid]]) {
    float2 uv = (float2(id) + 0.5) / float2(out.get_width(), out.get_height());
    float3 d = cineDirection(k, uv), light = skyView.sample(panorama, skyUv(d)).rgb;
    float dull = 1 - 0.95 * k.weather.x;  // rain clouds hide sun and stars even with the clouds switched off
    float3 through = airLight(trans, 0.05 + max(k.cam.y - 63, 0.0) * 0.001, d.y);

    float c = dot(d, k.sun.xyz), away = acos(clamp(c, -1.0, 1.0));
    if (k.sun.w > 0.5 && c > 0 && k.sun.y > -0.1) {
        float disc = 1 - smoothstep(0.0150, 0.0165, away);
        float edge = 0.55 + 0.45 * sqrt(saturate(1 - away * away / (0.0165 * 0.0165)));
        light += through * disc * edge * 60 * dull;
        if (k.sky.z > 0) {
            float glow = 0.55 * exp(-away * 38) + 0.16 * exp(-away * 11) + 0.045 * exp(-away * 3.5);
            light += airLight(trans, 0.05, max(k.sun.y, d.y * 0.5)) * glow * 1.7 * k.sky.z * dull;
        }
    }
    if (k.night.x > 0) {
        float dark = k.night.x * dull * saturate(through.g * 1.3);
        float3 s = float3(d.x * k.night.y - d.y * k.night.z, d.x * k.night.z + d.y * k.night.y, d.z);  // turns with the night
        float band = exp(-pow(dot(s, normalize(float3(0.35, 0.25, 0.9))) * 3.6, 2.0));  // the galaxy seen edge on
        float dust = noise.sample(tiled, s * 0.45, level(0)).r, fine = noise.sample(tiled, s * 1.3, level(0)).g;
        if (k.quality.z > 0.5) light += (stars(s, k.wind.w) * (1 + band) + float3(0.055, 0.06, 0.085) * band * smoothstep(0.3, 0.8, dust) * (0.4 + fine)) * dark;
        float m = dot(d, k.moon.xyz);
        if (k.sun.w > 0.5 && m > 0.995) {
            float3 x = normalize(cross(k.moon.xyz, float3(0, 0, 1))), y = cross(x, k.moon.xyz);
            float2 q = float2(dot(d, x), dot(d, y)) / 0.034;
            float rr = dot(q, q);
            if (rr < 1) {
                float3 n = float3(q, sqrt(1 - rr));
                // moon.w is the lit share, night.w says on which side
                float turn = acos(clamp(1 - 2 * k.moon.w, -1.0, 1.0));
                float lit = smoothstep(-0.05, 0.12, dot(n, float3(sin(turn) * k.night.w, 0, -cos(turn))));
                float seas = noise.sample(tiled, n * 0.16 + 0.3, level(0)).r;
                float3 face = float3(1, 0.97, 0.9) * mix(0.35, 1.0, smoothstep(0.3, 0.62, seas));
                float rim = smoothstep(1.0, 0.94, rr);
                light = mix(light, light + through * face * (lit * 1.7 + 0.015) * dull, rim);
            }
        }
        if (k.sun.w > 0.5) light += float3(0.5, 0.6, 0.8) * 0.05 * exp(-acos(clamp(m, -1.0, 1.0)) * 14) * k.moon.w * k.sky.z * dark;
    }

    float3 c3;
    float4 cloud = k.cloud.x > 0.5 ? clouds.sample(lutSampler, uv) : float4(0, 0, 0, 1);
    if (cloud.a < 0 || (k.cloud.x > 0.5 && clouds.read(uint2(uv * float2(clouds.get_width(), clouds.get_height()))).a < 0)) {
        c3 = map.sample(panorama, skyUv(d)).rgb;
    } else {
        // a middle layer of small puffs, between the big clouds and the ice clouds
        if (k.cloud.x > 0.5 && d.y > 0.02 && k.cam.y < 700) {
            float2 q = (float2(k.cam.x, k.cam.z) + d.xz / d.y * (800 - k.cam.y) + k.wind.xy * 4) / 8192;  // high up, it takes more wind to be seen moving
            float where = noise.sample(tiled, float3(q * 3, 0.6), level(0)).r, puff = noise.sample(tiled, float3(q.x * 14, 0.4, q.y * 18), level(0)).r;
            float fine = noise.sample(tiled, float3(q.x * 40, 0.15, q.y * 40), level(0)).g;
            float a = smoothstep(0.55, 0.95, puff * 0.75 + fine * 0.35 + (where - 0.5) * 0.9 + (k.cloud.y - 0.5) * 0.3) * smoothstep(0.03, 0.22, d.y) * 0.6;
            float3 day = airLight(trans, 5, k.sun.y) * exposure(k) * (0.07 + 0.35 * mieLobe(c, 0.55) * (1.2 - a));
            light = mix(light, day + skyView.sample(lutSampler, skyUv(float3(0, 1, 0))).rgb * 0.8, a);
        }
        // high thin ice clouds, far above the others
        if (k.cloud.x > 0.5 && d.y > 0.02) {
            float2 q = (float2(k.cam.x, k.cam.z) + d.xz / d.y * 1500 + k.wind.xy * 8) / 8192;
            float bend = noise.sample(tiled, float3(q * 1.0, 0.9), level(0)).r;
            float veil = noise.sample(tiled, float3(q.x + bend * 0.15, 0.2, q.y * 3 + bend * 0.3), level(0)).r * 0.65
                       + noise.sample(tiled, float3(q.x * 2 + bend * 0.3, 0.7, q.y * 9 + bend), level(0)).r * 0.35;
            veil = smoothstep(0.42, 0.8, veil) * smoothstep(0.02, 0.25, d.y) * 0.4 * k.cloud.y;
            float3 high = airLight(trans, 9, k.sun.y) * (0.05 + 0.25 * mieLobe(c, 0.6)) * exposure(k);
            light = light * (1 - veil * 0.5) + high * veil;
        }
        c3 = filmic(light * cloud.a + cloud.rgb);
    }
    // the picture has 8 bits: without a little noise the gradients show steps
    float dither = (fract(52.9829189 * fract(dot(float2(id) + k.cam.w * 5.588238, float2(0.06711056, 0.00583715)))) - 0.5) / 255;
    out.write(float4(saturate(toDisplay(c3) + dither), 1), id);
}

// ---- fog near the camera, with the sun's shafts traced through it ----

kernel void fogKernel(constant Uniforms& u [[buffer(0)]], instance_acceleration_structure accel [[buffer(1)]],
                      const device Quad* quads [[buffer(3)]], constant Cine& k [[buffer(8)]],
                      depth2d<float, access::read> depthTex [[texture(0)]],
                      texture2d<float, access::sample> old [[texture(1)]],
                      texture2d<float, access::write> out [[texture(2)]],
                      texture2d<float, access::sample> map [[texture(3)]],
                      texture2d<float, access::sample> shade [[texture(4)]],
                      uint2 id [[thread_position_in_grid]]) {
    Scene s = {accel, quads};
    float2 size = float2(out.get_width(), out.get_height()), uv = (float2(id) + 0.5) / size;
    float d = depthTex.read(uint2(uv * float2(depthTex.get_width(), depthTex.get_height())));
    float3 dir = normalize(unproject(u, uv, 0.5));
    float reach = 192, end = isSky(d) ? reach : min(length(unproject(u, uv, d)), reach);
    int steps = int(k.fog.w);
    float jitter = fract(52.9829189 * fract(dot(float2(id), float2(0.06711056, 0.00583715))) + k.cam.w * 0.61803399);
    float3 around = k.sky.x < 0.5 ? toLinear(u.skyColor.rgb) : (map.sample(panorama, skyUv(normalize(float3(dir.x, 0.25, dir.z)))).rgb
                     + map.sample(panorama, skyUv(float3(0, 1, 0))).rgb) * 0.5;
    float c = dot(dir, u.sunDir.xyz);
    float phase = 0.10 + 0.55 * pow(saturate(c * 0.5 + 0.5), 6.0) + 1.1 * pow(saturate(c), 40.0);
    float3 sun = u.sunColor.w > 0.5 ? u.sunColor.rgb * phase : float3(0), light = 0;
    float left = 1, before = 0, vis = 1;
    for (int i = 0; i < steps; i++) {
        float x = (i + jitter) / steps, edge = (i + 1.0) / steps, t = end * x * x, next = end * edge * edge, dt = next - before;
        before = next;
        float3 p = dir * t;
        float height = max(p.y + k.cam.y - 62, 0.0);
        float sigma = k.fog.y * exp(-height / k.fog.z);
        sigma *= 0.4 + 1.2 * vnoise(p.xz + u.camOff.xz + u.p6.xy, int2(19, 23), -k.wind.xy * float2(19, 23) / 1024);  // banks that drift with the wind
        float step = exp(-sigma * dt), gain = left * (1 - step);
        // where the mist is too thin for its light to be seen, the step before says enough about the shade
        if (luma(sun) > 0.002 && gain * luma(sun) > 0.0002) {
            vis = k.haze.x < 0.5 || t >= u.p4.w || clearPath(s, p + u.camOff.xyz, u.sunDir.xyz, 96) ? 1 : 0;
            if (vis > 0) vis *= cloudShade(k, shade, p);
        }
        // shafts read as light against dark: shaded air keeps only part of the sky's light
        light += gain * (sun * vis * (1.6 - 1.2 * k.weather.x) + around * mix(0.45 + 0.3 * k.weather.x, 0.8, vis));
        left *= step;
    }
    float4 now = float4(light, left);
    if (u.prevCamOff.w < 0.5) {
        float3 p = dir * end * 0.6 + u.camOff.xyz - u.prevCamOff.xyz;
        float4 clip = u.prevViewProj * float4(p, 1);
        float2 was = clip.xy / clip.w * 0.5 + 0.5;
        if (clip.w > 0 && all(was > 0) && all(was < 1)) {
            float4 h = old.sample(lutSampler, was);
            if (abs(h.a - left) < 0.12) now = mix(h, now, 0.12);  // another depth last frame: start again
        }
    }
    out.write(now, id);
}

// ---- rain and snow ----

// The highest block of every column around the camera, so weather stops at roofs: x height, yz which column it is.
// The texture wraps every 128 blocks: walking only replaces the columns that come into range, and an eighth is renewed each frame.
kernel void roofKernel(constant Uniforms& u [[buffer(0)]], instance_acceleration_structure accel [[buffer(1)]],
                       constant int& renew [[buffer(2)]], const device Quad* quads [[buffer(3)]],
                       texture2d<float, access::read_write> roof [[texture(0)]], uint2 id [[thread_position_in_grid]]) {
    int2 origin = int2(u.info.yw), cam = int2(floor(u.camOff.xz)) + origin;
    int2 column = cam + ((int2(id) - cam + 64) & 127) - 64;
    float4 was = roof.read(id);
    if (renew != 1 && all(int2(was.yz) == column) && (id.x + id.y * 3) % 8 != uint(u.camOff.w) % 8) return;
    float3 o = float3(column.x - origin.x + 0.5, u.camOff.y + 160, column.y - origin.y + 0.5);
    Hit h = trace({accel, quads}, o, float3(0, -1, 0), 512, SOLID | GLASS | WATER);
    for (int i = 0; i < 4 && h.hit && h.plant; i++) {  // grass is no roof: the rain reaches the ground under it
        float past = h.t + 0.002;
        h = trace({accel, quads}, o - float3(0, past, 0), float3(0, -1, 0), 512 - past, SOLID | GLASS | WATER);
        h.t += past;
    }
    roof.write(float4(h.hit ? o.y - h.t + u.info.z : -1000, float2(column), 0), id);
}

struct Falling {
    float3 at, speed;   // camera in the drops' own frame, their velocity in the world
    float gap, wide, tall, amount, shutter;  // between layers, cell size, 0..1, seconds of motion one frame shows
    bool snow;
};

// Upright layers of cells, one drop in each. In their own frame drops never move, so nothing has to be simulated or stored.
// Layers across x and across z share the view by its direction, or they would be seen edge on.
static void drops(constant Uniforms& u, constant Cine& k, texture2d<float, access::read> roof, Falling f, float3 ray, float dist,
                  float pixel, float3 around, float3 sun, thread float4& acc) {
    int layers = int(k.fall.z);
    float level_ = max(length_squared(ray.xz), 1e-4);
    for (int axis = 0; axis < 3; axis += 2) {
        float along = ray[axis], share = along * along / level_;
        if (share < 0.05) continue;
        int side = 2 - axis, first = int(floor(f.at[axis] / f.gap)) + (along > 0 ? 1 : 0);
        float2 smear = float2(f.speed[side], f.speed.y) * f.shutter * 0.5;
        for (int i = 0; i < layers; i++) {
            int plane = first + (along > 0 ? i : -i);
            float t = (plane * f.gap - f.at[axis]) / along;
            if (t > dist || acc.a < 0.05) break;
            if (t < 0.35) continue;
            float2 q = float2(f.at[side] + ray[side] * t, f.at.y + ray.y * t);
            int column = int(floor(q.x / f.wide)) & (int(256 / f.wide) - 1);
            uint h = hash(uint(plane & (int(256 / f.gap) - 1)) + hash(uint(column) + axis * 977u + (f.snow ? 31337u : 0u)));
            if (f.snow) q.y += float(h & 255) / 255 * 0.7 * k.wind.w;  // no two flakes fall alike
            float2 cell = floor(q / float2(f.wide, f.tall));
            h = hash(h + uint(int(cell.y) & (int(256 / f.tall) - 1)));
            if (float(h & 1023) / 1023 > f.amount * share * 1.3) continue;
            float2 size = float2(f.wide, f.tall), room = 0.5 * size - abs(smear) - 0.05;
            float2 centre = (cell + 0.5) * size + (float2(h >> 10 & 255, h >> 18 & 255) / 127.5 - 1) * max(room, 0.0) * (f.snow ? 0.6 : 1.0);
            float big = float(h >> 26) / 63, sway = f.snow ? 0.06 : 0;
            centre += sway * sin(k.wind.w * (1 + 1.5 * big) + float2(h & 63, h >> 6 & 63));
            float real = f.snow ? mix(0.010, 0.032, big * big) : 0.005, radius = max(real, t * pixel * 0.75);
            float2 off = q - centre;
            off -= smear * clamp(dot(off, smear) / max(dot(smear, smear), 1e-6), -1.0, 1.0);
            float a = smoothstep(radius, radius * 0.3, length(off));
            if (a <= 0) continue;
            float3 rel = ray * t;
            float2 kind = k.surf.z > 0 ? float2(k.surf.z == 1, k.surf.z == 2) : climate(k, rel);
            if ((f.snow ? kind.y : kind.x) < big * 0.98 + 0.01 || aboveRoof(u, roof, rel + u.camOff.xyz) < 0) continue;
            // drops thinner than a pixel cover only part of it
            a *= min(1.0, real / radius * (f.snow ? 1.6 : 2.2)) * (f.snow ? 0.9 : 0.42) * saturate((layers - i) / (0.35 * layers)) * saturate((t - 0.35) * (f.snow ? 0.4 : 1.0));
            acc.rgb += acc.a * a * (around + sun);
            acc.a *= 1 - a;
        }
    }
}

kernel void precipKernel(constant Uniforms& u [[buffer(0)]], constant Cine& k [[buffer(8)]],
                         texture2d<float, access::read> src [[texture(0)]], depth2d<float, access::read> depthTex [[texture(1)]],
                         texture2d<float, access::write> out [[texture(2)]], texture2d<float, access::read> roof [[texture(3)]],
                         texture2d<float, access::sample> map [[texture(4)]], uint2 id [[thread_position_in_grid]]) {
    float2 size = float2(src.get_width(), src.get_height()), uv = (float2(id) + 0.5) / size;
    float d = depthTex.read(id);
    float3 ray = normalize(unproject(u, uv, 0.5));
    float dist = isSky(d) ? 1e4 : length(unproject(u, uv, d)), pixel = length(normalize(unproject(u, uv + float2(0, 1 / size.y), 0.5)) - ray);
    float3 around = k.sky.x < 0.5 ? toLinear(u.skyColor.rgb) : (map.sample(panorama, skyUv(float3(0, 1, 0))).rgb
                    + map.sample(panorama, skyUv(normalize(float3(-ray.x, 0.2, -ray.z)))).rgb) * 0.5;
    around += float3(0.6, 0.7, 0.9) * k.bolt.w * 0.5;
    float c = saturate(dot(ray, u.sunDir.xyz));
    float3 sun = sunUp(u) ? u.sunColor.rgb : float3(0);
    float4 acc = float4(0, 0, 0, 1);
    if (k.fall.y > 0)
        drops(u, k, roof, {k.snowAt.xyz, float3(k.gust.x, -k.gust.w, k.gust.y), 1, 0.5, 0.5, saturate(k.fall.y), 0.007, true},
              ray, dist, pixel, around * 1.25 + 0.02, sun * (0.25 + 0.8 * pow(c, 6.0)), acc);
    if (k.fall.x > 0)
        drops(u, k, roof, {k.rainAt.xyz, float3(k.gust.x * 0.7, -k.gust.z, k.gust.y * 0.7), 2, 1, 2, saturate(k.fall.x), 0.035, false},
              ray, dist, pixel, around * 1.1 + 0.02, sun * (0.1 + 1.2 * pow(c, 10.0)), acc);  // rain is clear: it shines against the light
    float4 was = src.read(id);
    out.write(acc.a < 1 ? float4(saturate(toDisplay(toLinear(was.rgb) * acc.a + acc.rgb)), was.a) : was, id);
}

// ---- the camera: runs last, on the finished picture ----

static float3 withFringe(texture2d<float, access::sample> src, float2 uv, float amount) {
    if (amount <= 0) return src.sample(lutSampler, uv).rgb;
    float2 off = (uv - 0.5) * dot(uv - 0.5, uv - 0.5) * amount;
    return float3(src.sample(lutSampler, uv - off).r, src.sample(lutSampler, uv).g, src.sample(lutSampler, uv + off).b);
}

kernel void cameraKernel(constant Uniforms& u [[buffer(0)]], constant Cine& k [[buffer(8)]],
                         texture2d<float, access::sample> src [[texture(0)]],
                         depth2d<float, access::read> depthTex [[texture(1)]],
                         texture2d<float, access::read> motion [[texture(2)]],
                         texture2d<float, access::write> out [[texture(3)]],
                         uint2 id [[thread_position_in_grid]]) {
    float2 size = float2(src.get_width(), src.get_height()), uv = (float2(id) + 0.5) / size;
    float3 c = withFringe(src, uv, k.lens.w);
    float noise = fract(52.9829189 * fract(dot(float2(id), float2(0.06711056, 0.00583715))));

    auto distAt = [&](float2 q) {
        float d = depthTex.read(uint2(clamp(q, float2(0), float2(0.9999)) * size));
        return isSky(d) ? 1e4 : length(unproject(u, clamp(q, float2(0), float2(1)), d));
    };
    if (k.lens.x > 0) {  // depth of field: blur by how far a point is from the plane in focus
        float focus = max(k.lens.y, 0.5), widest = size.y * 0.012 * k.lens.x;
        auto blurAt = [&](float dist) { return widest * saturate(abs(dist - focus) / dist * 1.2 - 0.08); };
        float here = distAt(uv), mine = blurAt(here);
        float3 sum = c;
        float ws = 1;
        for (int i = 0; i < 28; i++) {
            float r = widest * sqrt((i + 0.5) / 28), a = i * 2.399963 + noise * 6.2831853;
            float2 q = uv + float2(cos(a), sin(a)) * r / size;
            float there = distAt(q), reach = blurAt(there);
            if (there > here) reach = min(reach, mine);  // what lies behind must not bleed over a sharp edge
            float w = saturate(reach - r + 1);
            sum += src.sample(lutSampler, q).rgb * w;
            ws += w;
        }
        c = sum / ws;
    }
    if (k.lens.z > 0) {  // motion blur: average along the pixel's own path
        float2 path = motion.read(id).xy * k.lens.z;
        float px = length(path * size);
        if (px > 1) {
            path *= min(1.0, size.y * 0.04 / px);
            float3 sum = c;
            for (int i = 0; i < 8; i++) sum += src.sample(lutSampler, uv + path * ((i + noise) / 8 - 0.5)).rgb;
            c = sum / 9;
        }
    }
    if (k.film.y > 0 && k.sun.y > -0.05 && u.p5.w < 0.5) {  // lens flare
        float4 clip = u.viewProj * float4(k.sun.xyz, 0);
        float2 sun = clip.xy / clip.w * 0.5 + 0.5;
        if (clip.w > 0 && all(sun > 0) && all(sun < 1)) {
            float bright = 0;  // hidden behind a tree or a cloud: no flare
            for (int i = 0; i < 9; i++) bright += luma(src.read(uint2(clamp(sun * size + float2(i % 3 - 1, i / 3 - 1) * 4, float2(0), size - 1))).rgb);
            bright = smoothstep(0.75, 0.98, bright / 9) * k.film.y;
            float2 aspect = float2(size.x / size.y, 1), axis = 0.5 - sun;
            constexpr float at[5] = {0.55, 0.85, 1.35, 1.6, 2.1}, radius[5] = {0.035, 0.018, 0.05, 0.028, 0.09};
            constexpr float3 tint[5] = {float3(1, 0.6, 0.3), float3(0.4, 0.8, 1), float3(0.5, 1, 0.6), float3(1, 0.4, 0.7), float3(0.4, 0.5, 1)};
            float3 flare = 0;
            for (int i = 0; i < 5 && bright > 0; i++) {
                float r = length((uv - (sun + axis * at[i])) * aspect) / radius[i];
                flare += tint[i] * (smoothstep(1.0, 0.75, r) * 0.05 + 0.05 * exp(-pow((r - 0.92) * 8, 2.0)));
            }
            float2 off = (uv - sun) * aspect;
            flare += float3(0.5, 0.7, 1) * 0.10 * exp(-abs(off.y) * 180) * exp(-abs(off.x) * 3.5);
            c += flare * bright * (1 - c);
        }
    }
    if (k.grade.x > 0.5) {
        float3 lin = toLinear(c) * exp2(float3(k.grade.y, 0, -k.grade.y) * 0.5 + float3(k.grade.z, -k.grade.z, k.grade.z) * 0.3);
        c = toDisplay(lin);
        float l = luma(c);
        c += c * k.grade.w * (1 - l) * (1 - l) + (1 - c) * k.film.z * l * l * 0.5;  // shadows, then highlights
    }
    if (k.film.x > 0) {
        uint seed = hash(id.x + hash(id.y + hash(uint(k.cam.w))));
        float l = luma(c);
        c += (rnd(seed) + rnd(seed) - 1) * k.film.x * 0.09 * (1 - 0.7 * l) * smoothstep(0.0, 0.08, l);
    }
    out.write(float4(saturate(c), 1), id);
}
