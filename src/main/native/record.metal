// Appended to MetalRender's terrain_decode.h and terrain_shade.h: terrain looks exactly as MetalRender draws it,
// and the vanilla light on each pixel is noted so the composite can take it out again.

// Our own vertex stage: MetalRender's terrain_vs only reads the records of merged quads.
struct MrtFrame {
    int4 camBlock;
    float4 camFrac;
};

struct MrtOut {
    float4 position [[position]];
    half4 color;
    half2 lightUV;
    float2 uv;
    float2 tile;
    float4 rect [[flat]];  // zero unless the quad repeats its texture
    float shade;           // vanilla's face shade and corner darkening, already in color
};

vertex MrtOut mrt_vs(uint vid [[vertex_id]], uint iid [[instance_id]], device const uint2* list [[buffer(0)]],
                     constant float4x4& projection [[buffer(1)]], constant float4x4& modelView [[buffer(2)]],
                     constant MrtFrame& frame [[buffer(4)]], device const uint* arena [[buffer(5)]],
                     device const uint2* sprites [[buffer(8)]]) {
    MrtOut out = {};
    out.position = float4(0, 0, 2, 1);
    uint quad = vid >> 2;
    uint2 entry = list[iid];
    if (quad > (entry.y & 31u)) return out;
    uint tier = (entry.y >> 5) & 3u, corner = vid & 3u;
    TerrainCorner c = terr_decode(arena, sprites, tier, entry.x, quad, corner);
    // the decoder only hands the shade back multiplied into the colour; the third tier has no separate one
    out.shade = tier == 0u ? float((arena[(entry.x + quad) * 4u + 3u] >> (8u * corner)) & 255u) / 255.0f
              : tier == 1u ? float(terr_bits(arena + (entry.x + quad * 2u) * 4u, 223u + 8u * corner, 8)) / 255.0f : 1.0f;
    int3 secOff = int3(int(entry.y << 17) >> 24, int(entry.y << 9) >> 24, int(entry.y << 1) >> 24);
    int3 secPos = ((frame.camBlock.xyz >> 4) + secOff) << 4;
    float3 world = c.pos + float3(secPos - frame.camBlock.xyz) - frame.camFrac.xyz;
    out.position = projection * (modelView * float4(world, 1));
    out.color = half4(half3(c.rgb), half(c.alpha));
    out.lightUV = half2(kLightmapLut[c.light & 0xFFu]);
    out.uv = c.uv;
    out.tile = c.tile;
    out.rect = c.tileRect;
    return out;
}

fragment half4 mrt_terrain(MrtOut in [[stage_in]], texture2d<half> blockAtlas [[texture(0)]],
                           texture2d<half> lightmap [[texture(1)]], constant FogUniforms& fog [[buffer(6)]],
                           constant TerrainFogRecon& recon [[buffer(7)]], device atomic_uint* record [[buffer(20)]],
                           constant uint2& size [[buffer(21)]]) {
    bool tiled = in.rect.z > 0;
    float2 gx = dfdx(tiled ? in.tile * in.rect.zw : in.uv), gy = dfdy(tiled ? in.tile * in.rect.zw : in.uv);
    float2 uv = tiled ? in.rect.xy + fract(in.tile * 0.99999f) * in.rect.zw : in.uv;
    float2 fogDist = terrain_fog_dist(in.position, recon);
    half4 out = terrain_shade_cutout(blockAtlas.sample(kTerrAtlasSampler, uv, gradient2d(gx, gy)), in.color,
                                     in.lightUV, fogDist, lightmap, fog);
    // fogged pixels keep vanilla's light: relighting them would relight the fog too
    bool clear = vanilla_apply_fog(half3(1), fogDist, fog).r - vanilla_apply_fog(half3(0), fogDist, fog).r > 0.97h;
    uint2 px = uint2(in.position.xy);
    if (clear && all(px < size)) {
        float3 light = max(float3(lightmap.sample(kTerrLightSampler, float2(in.lightUV)).rgb), 0.04) * in.shade;
        uint3 q = uint3(round(sqrt(saturate(light)) * 31));
        uint sky = in.lightUV.y > 0.5h;  // open to the sky, as far as vanilla knows
        // depth on top (reversed, so larger is nearer): the nearest surface wins whatever order they are drawn in
        uint key = (as_type<uint>(in.position.z) & 0xFFFF0000u) | sky << 15 | q.r << 10 | q.g << 5 | q.b;
        atomic_fetch_max_explicit(&record[px.y * size.x + px.x], key, memory_order_relaxed);
    }
    return out;
}
