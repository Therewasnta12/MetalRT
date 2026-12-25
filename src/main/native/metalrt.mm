// Ray tracing passes, run between MetalRender's world rendering and its hand/GUI rendering.
#include <atomic>
#import <Metal/Metal.h>
#import <IOKit/IOKitLib.h>
#include <mach/mach.h>
#import <MetalFX/MetalFX.h>
#include <jni.h>
#include <vector>
#include <unordered_map>
#include <cstring>
#include <algorithm>
#include <map>
#include <mutex>
#include <string>

static id<MTLDevice> gDevice;
static id<MTLCommandQueue> gQueue;
static NSMutableDictionary<NSString *, id<MTLComputePipelineState>> *gPipes;
// Profiling only: METALRT_AB=<rt.metal>[:<rt.metal>...] takes turns with the built-in shader (B) every 24 frames,
// so all (A1, A2...) are timed under the same clocks and load. They share their history, so the first 8 frames of a turn are
// not counted.
static std::vector<NSMutableDictionary<NSString *, id<MTLComputePipelineState>> *> gOthers;
static size_t gUse = 0;  // 0 is the built-in shader
static bool gWarmUp = false;
static std::string variant() { return gOthers.empty() ? "" : gWarmUp ? "-" : gUse ? "A" + std::to_string(gUse) + "." : "B."; }
// Orders our queue against MetalRender's Metal 4 queue without stalling the CPU.
static id<MTLSharedEvent> gEvent;
static uint64_t gEventValue = 0;

static id<MTLAccelerationStructure> gAccel;
static id<MTLBuffer> gQuads;
// corners of the sections that changed since the last build, by section key
struct Corners {
    int32_t version;
    std::vector<float> verts;
};
static std::unordered_map<uint64_t, Corners> gPendingVerts;
static std::vector<uint32_t> gPendingQuads;
// per section: key (2), version, first quad, quad count, offset from the scene origin (3 floats), how many of the
// quads are solid, how many glass (the rest is water), first quad in the sent corners or -1 if they are unchanged
static const int kSection = 11;
static std::vector<int32_t> gPendingSections;
static std::vector<int32_t> gBuiltSections;  // the table gAccel was built from, as geometryOf() returns it
struct Box { simd_float3 lo, hi; };

struct Blas {
    int32_t version;
    id<MTLAccelerationStructure> accel[3];  // solid, glass, water; nil where there is none
    Box glass;  // around the glass, relative to the section
};
static id<MTLResidencySet> gSceneResident;  // the scene's structures: thousands, so only touched when it changes
static id<MTLBuffer> gCells;  // light remembered per block face, see Cell in rt.metal
static const NSUInteger kCells = 512 * 512, kCellBytes = 40;
static std::vector<float> gLights;  // this frame's light list, eight floats each
static std::unordered_map<uint64_t, Blas> gSections;
static NSArray<id<MTLAccelerationStructure>> *gUsed;  // everything the instance structure points at
static bool gPending = false;
static bool gGlass = false;  // any in the scene? if not, the rays that look for it are skipped
static std::vector<Box> gGlassBoxes;  // one per section that has any

// Metal 4 objects for tracing. Nothing is tracked or retained for us, so each frame in flight keeps its own.
struct Frame {
    id<MTL4CommandAllocator> allocator;
    id<MTL4CommandBuffer> cb;
    id<MTLBuffer> constants;  // uniforms at 0, then one int per pass constant
    id<MTLResidencySet> resident;
    NSArray *keep;
    uint64_t done;
    id<MTL4CounterHeap> stamps;  // profiling only: one timestamp before the first pass and one after each
    std::vector<std::string> passes;
};
static const int kStamps = 64;
// METALRT_PROFILE=1 times every pass. Samples are milliseconds, keyed by pass, until Native.profile() takes them.
static const bool gProfile = getenv("METALRT_PROFILE") != nullptr;
static std::map<std::string, std::vector<double>> gSamples;
static std::mutex gSampleLock;  // the build command buffer reports from another thread
static NSUInteger gWidth = 0, gHeight = 0;
static void sample(const std::string &name, double value) {
    if (name[0] == '-') return;  // a warm-up frame
    std::lock_guard<std::mutex> lock(gSampleLock);
    auto &v = gSamples[name];
    if (v.size() < 4096) v.push_back(value);
}
static double now() { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6; }
// CPU milliseconds until the end of the enclosing block
struct Timed {
    const char *name;
    double start = now();
    ~Timed() { if (gProfile) sample(name, now() - start); }
};
static Frame gFrames[3];
static int gFrame = 0;
static id<MTLSharedEvent> gFrameDone;
static uint64_t gFrameValue = 0;
static id<MTL4ArgumentTable> gTable;
static const int kConstants[] = {0, 1, 2, 4, 8, 16};
static std::atomic<float> gGpuMs{0};
static std::vector<float> gFluids;  // struct Fluids in rt.metal
static id<MTLRenderPipelineState> gDropPipe, gCrownPipe, gRingPipe;
static const NSUInteger kFluidsAt = 3072, kFluidsMax = 32 + 16 * 80;  // in the constants buffer
static const NSUInteger kGlassAt = 4608, kGlassMax = 64;  // glassOnScreen: how many, then a float4 each
static_assert(kFluidsAt + kFluidsMax <= kGlassAt, "fluid and glass data overlap");
static std::vector<float> gEntityVerts;  // posed entity quads, replaced every frame

// gLight/gRefl: slots 0 and 1 are history, slot 2 is the raw trace
static id<MTLTexture> gWave[2], gField, gCount[2];  // water simulation, denoiser history length
static id<MTLTexture> gMotion[2], gWorld[2], gTaa[2], gFinal, gInterp;  // anti-aliasing and frame interpolation
static std::vector<float> gEntityPrev;
static Frame gExtra[9];  // up to three a frame: sky, in-between frame, restore
static const int INFO = 192, DEBUG_VIEW = 48 + 9 * 4;  // p4.x
static std::atomic<float> gInterpMs{0};  // index of info.x in the uniforms, set below
static int gExtraIdx = 0, gStreak = 0;  // frames in a row with usable motion
static id<MTLTexture> gSun, gColor, gDepth, gOut, gShadow, gBloom[2], gLight[3], gRefl[3], gGeom[2], gMat;
static id<MTLTexture> gSpec[4], gSpecGeom[2];  // reflections: history 0 and 1, raw 2, filtered 3; no ray starts from gSpecGeom, so half floats do
static id<MTL4FXSpatialScaler> gScaler;  // reflections to full resolution; nil unless that quality is chosen
static id<MTLTexture> gSpecFull;
static id<MTLFence> gScalerFence;
static NSUInteger gSpecWidth = 0;
// which of the optional passes run, as far as they need textures of their own
struct Uses { bool mirrors, motion, taa, interp, shadowMap, last; };
static int gIdx = 0;
static id<MTLBuffer> gTiles;  // kTileLists dispatch sizes, then as many lists of 8x8 tiles
static const NSUInteger kTileLists = 2;
// sky and camera effects; the ones that are switched off are not allocated
static id<MTLTexture> gTrans, gMulti, gSkyView, gSkyMap, gNoise, gWeather, gSkyOut, gCloud[2], gCloudDist[2], gCloudShade, gFog[2], gRoof;
static id<MTLTexture> gPlain;  // bound where a disabled effect's texture would be
static int gCloudIdx = 0;
static bool gDepthFresh = false;
static std::atomic<float> gSkyMs{0};
// floats in the shader's Cine struct, and where its members start
enum { K_CAM = 32, K_MOVED = 36, K_LIGHT = 48, K_SKY = 52, K_CLOUD = 56, K_QUALITY = 60, K_FOG = 76, K_LENS = 84, K_FILM = 88, K_GRADE = 92, K_SURF = 96, K_FALL = 100, CINE = 140 };
static const NSUInteger CINE_AT = 2048;  // offset in a frame's constants
static_assert(CINE_AT + CINE * 4 <= kFluidsAt, "sky and fluid data overlap");

static id<MTLTexture> makeTexture(MTLPixelFormat f, NSUInteger w, NSUInteger h) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    return [gDevice newTextureWithDescriptor:d];
}

static NSUInteger tilesIn(id<MTLTexture> t) { return ((t.width + 7) / 8) * ((t.height + 7) / 8); }

static id<MTLLibrary> gLibrary;

// Needs the picture's pixel format, so it waits for the first frame.
static NSString *makeSplashPipes(MTLPixelFormat format) {
    NSError *err = nil;
    for (int kind = 0; kind < 3; kind++) {
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [gLibrary newFunctionWithName:@[ @"dropVertex", @"crownVertex", @"ringVertex" ][kind]];
        d.fragmentFunction = [gLibrary newFunctionWithName:@"splashFragment"];
        MTLRenderPipelineColorAttachmentDescriptor *c = d.colorAttachments[0];
        c.pixelFormat = format;
        c.blendingEnabled = YES;  // premultiplied: alpha 0 adds light
        c.sourceRGBBlendFactor = MTLBlendFactorOne;
        c.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        c.writeMask = MTLColorWriteMaskAll & ~MTLColorWriteMaskAlpha;
        id<MTLRenderPipelineState> p = [gDevice newRenderPipelineStateWithDescriptor:d error:&err];
        if (!p) return err.localizedDescription;
        (kind == 0 ? gDropPipe : kind == 1 ? gCrownPipe : gRingPipe) = p;
    }
    return nil;
}

static NSString *setup(id<MTLDevice> device, NSString *source) {
    if (![device supportsRaytracing]) return @"this GPU does not support Metal ray tracing";
    NSError *err = nil;
    MTLCompileOptions *opts = [MTLCompileOptions new];
    opts.languageVersion = (MTLLanguageVersion)((4 << 16) | 1);  // Metal 4.1
    id<MTLLibrary> library = [device newLibraryWithSource:source options:opts error:&err];
    if (!library) return err.localizedDescription;
    gPipes = [NSMutableDictionary new];
    for (NSString *name in library.functionNames) {
        id<MTLFunction> fn = [library newFunctionWithName:name];
        if (fn.functionType != MTLFunctionTypeKernel) continue;  // splashes are drawn, see makeSplashPipes
        id<MTLComputePipelineState> p = [device newComputePipelineStateWithFunction:fn error:&err];
        if (!p) return err.localizedDescription;
        gPipes[name] = p;
        if (gProfile) fprintf(stderr, "PIPE %s %lu\n", name.UTF8String, (unsigned long)p.maxTotalThreadsPerThreadgroup);
    }
    if (const char *older = getenv("METALRT_AB")) {
        for (NSString *path in [@(older) componentsSeparatedByString:@":"]) {
            NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:&err];
            id<MTLLibrary> lib = text ? [device newLibraryWithSource:text options:opts error:&err] : nil;
            if (!lib) return err.localizedDescription;
            NSMutableDictionary *pipes = [NSMutableDictionary new];
            for (NSString *name in lib.functionNames)
                if ([lib newFunctionWithName:name].functionType == MTLFunctionTypeKernel)
                    pipes[name] = [device newComputePipelineStateWithFunction:[lib newFunctionWithName:name] error:&err];
            gOthers.push_back(pipes);
        }
    }
    gLibrary = library;
    gQueue = [device newCommandQueue];
    gEvent = [device newSharedEvent];
    if (!gQueue || !gEvent) return @"could not create a command queue";
    MTL4ArgumentTableDescriptor *table = [MTL4ArgumentTableDescriptor new];
    table.maxBufferBindCount = 14;
    table.maxTextureBindCount = 20;
    gTable = [device newArgumentTableWithDescriptor:table error:&err];
    if (!gTable) return err.localizedDescription;
    for (Frame &f : gFrames) {
        f.allocator = [device newCommandAllocator];
        f.cb = [device newCommandBuffer];
        f.constants = [device newBufferWithLength:kGlassAt + 16 * (kGlassMax + 1) options:MTLResourceStorageModeShared];
        f.resident = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&err];
        if (!f.allocator || !f.cb || !f.constants || !f.resident) return @"could not create Metal 4 objects";
        for (int i = 0; i < 6; i++) ((int *)((char *)f.constants.contents + 1024))[i * 4] = kConstants[i];
        if (gProfile) {
            MTL4CounterHeapDescriptor *heap = [MTL4CounterHeapDescriptor new];
            heap.type = MTL4CounterHeapTypeTimestamp;
            heap.count = kStamps;
            f.stamps = [device newCounterHeapWithDescriptor:heap error:&err];
            if (!f.stamps) return err.localizedDescription;
        }
    }
    gFrameDone = [device newSharedEvent];
    gCells = [device newBufferWithLength:kCells * kCellBytes options:MTLResourceStorageModePrivate];
    if (!gCells) return @"could not create the light cache";
    for (Frame &f : gExtra) {
        f.allocator = [device newCommandAllocator];
        f.cb = [device newCommandBuffer];
        f.constants = [device newBufferWithLength:CINE_AT + CINE * 4 options:MTLResourceStorageModeShared];
        f.resident = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&err];
        if (!f.allocator || !f.cb || !f.constants || !f.resident) return @"could not create Metal 4 objects";
        if (gProfile) {
            MTL4CounterHeapDescriptor *heap = [MTL4CounterHeapDescriptor new];
            heap.type = MTL4CounterHeapTypeTimestamp;
            heap.count = kStamps;
            f.stamps = [device newCounterHeapWithDescriptor:heap error:&err];
        }
    }
    gDevice = device;
    gPlain = makeTexture(MTLPixelFormatRGBA8Unorm, 1, 1);
    return nil;
}

// Built with the classic API: M1 and M2 refuse Metal 4 structure builds, but their Metal 4 queue can trace these.
// One structure per chunk section, so a change only rebuilds that section, plus a small instance structure over them.
// The table without the column that only says where new corners were sent.
static std::vector<int32_t> geometryOf(std::vector<int32_t> rows) {
    for (size_t i = kSection - 1; i < rows.size(); i += kSection) rows[i] = -1;
    return rows;
}

// Only light or colour changed: new quad data for the structures we have. False when they must be built again.
static bool refreshMaterials() {
    if (!gAccel || geometryOf(gPendingSections) != gBuiltSections) return false;
    Timed timed{"cpu.refreshMaterials"};
    // a new buffer: frames in flight still read the old one, and keep it alive
    id<MTLBuffer> data = [gDevice newBufferWithBytes:gPendingQuads.data() length:gPendingQuads.size() * 4 options:MTLResourceStorageModeShared];
    if (!data) return false;
    gQuads = data;
    gPendingVerts.clear();
    return true;
}

static void buildScene(id<MTLCommandBuffer> cb) {
    Timed timed{"cpu.buildScene"};
    gPending = false;
    gAccel = nil;  // command buffers in flight keep their own references
    gQuads = nil;
    gUsed = nil;
    size_t count = gPendingSections.size() / kSection;
    if (!count) {
        gSections.clear();
        gPendingVerts.clear();
        gSceneResident = nil;
        return;
    }

    gGlass = false;
    gGlassBoxes.clear();
    std::unordered_map<uint64_t, Blas> next;
    NSMutableArray<id<MTLAccelerationStructure>> *used = [NSMutableArray new];
    std::vector<MTLAccelerationStructureUserIDInstanceDescriptor> instances;
    NSMutableArray<MTLPrimitiveAccelerationStructureDescriptor *> *descs = [NSMutableArray new];
    NSMutableArray<id<MTLAccelerationStructure>> *targets = [NSMutableArray new];
    std::vector<NSUInteger> offsets;
    NSUInteger scratchSize = 0, maxQuads = 0;
    for (size_t i = 0; i < count; i++) maxQuads = MAX(maxQuads, (NSUInteger)gPendingSections[i * kSection + 4]);

    static id<MTLBuffer> indices;  // the same for every section, so it only ever grows
    if (indices.length < maxQuads * 24) {
        indices = [gDevice newBufferWithLength:maxQuads * 24 options:MTLResourceStorageModeShared];
        if (!indices) return;
        uint32_t *ix = (uint32_t *)indices.contents;
        for (uint32_t q = 0; q < maxQuads; q++) {
            uint32_t v = q * 4, pattern[6] = {v, v + 1, v + 2, v, v + 2, v + 3};
            memcpy(ix + q * 6, pattern, sizeof(pattern));
        }
    }

    for (size_t i = 0; i < count; i++) {
        const int32_t *s = &gPendingSections[i * kSection];
        uint64_t key = (uint64_t)(uint32_t)s[0] << 32 | (uint32_t)s[1];
        // each kind gets its own structure and mask bit: rays that ignore water or glass never enter it
        const NSUInteger counts[3] = {(NSUInteger)s[8], (NSUInteger)s[9], (NSUInteger)(s[4] - s[8] - s[9])};
        auto old = gSections.find(key);
        Blas blas = {s[2], {nil, nil, nil}, {}};
        if (old != gSections.end() && old->second.version == s[2]) blas = old->second;
        else {
            auto sent = gPendingVerts.find(key);
            if (sent == gPendingVerts.end() || sent->second.version != s[2]) continue;
            id<MTLBuffer> verts = [gDevice newBufferWithBytes:sent->second.verts.data() length:sent->second.verts.size() * 4
                                                      options:MTLResourceStorageModeShared];
            blas.glass = {simd_make_float3(INFINITY, INFINITY, INFINITY), simd_make_float3(-INFINITY, -INFINITY, -INFINITY)};
            for (const float *p = sent->second.verts.data() + counts[0] * 12, *end = p + counts[1] * 12; p < end; p += 3) {
                simd_float3 v = simd_make_float3(p[0], p[1], p[2]);
                blas.glass = {simd_min(blas.glass.lo, v), simd_max(blas.glass.hi, v)};
            }
            NSUInteger at = 0;
            for (int kind = 0; kind < 3; at += counts[kind++]) {
                if (!counts[kind]) continue;
                MTLAccelerationStructureTriangleGeometryDescriptor *geo = [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
                geo.vertexBuffer = verts;
                geo.vertexBufferOffset = at * 48;
                geo.vertexStride = 12;
                geo.indexBuffer = indices;
                geo.indexType = MTLIndexTypeUInt32;
                geo.triangleCount = counts[kind] * 2;
                geo.opaque = YES;
                MTLPrimitiveAccelerationStructureDescriptor *desc = [MTLPrimitiveAccelerationStructureDescriptor descriptor];
                desc.geometryDescriptors = @[ geo ];
                MTLAccelerationStructureSizes sizes = [gDevice accelerationStructureSizesWithDescriptor:desc];
                id<MTLAccelerationStructure> accel = [gDevice newAccelerationStructureWithSize:sizes.accelerationStructureSize];
                if (!verts || !accel) return;
                blas.accel[kind] = accel;
                [descs addObject:desc];
                [targets addObject:accel];
                offsets.push_back(scratchSize);
                scratchSize += (sizes.buildScratchBufferSize + 255) & ~(NSUInteger)255;
            }
        }
        next[key] = blas;

        gGlass |= counts[1] > 0;
        if (counts[1]) {
            simd_float3 origin;
            memcpy(&origin, s + 5, 12);
            gGlassBoxes.push_back({blas.glass.lo + origin, blas.glass.hi + origin});
        }
        NSUInteger first = s[3];
        for (int kind = 0; kind < 3; first += counts[kind++]) {
            if (!blas.accel[kind]) continue;
            MTLAccelerationStructureUserIDInstanceDescriptor inst = {};
            for (int c = 0; c < 3; c++) inst.transformationMatrix.columns[c].elements[c] = 1;
            memcpy(&inst.transformationMatrix.columns[3], s + 5, 12);
            inst.options = MTLAccelerationStructureInstanceOptionOpaque | MTLAccelerationStructureInstanceOptionDisableTriangleCulling;
            inst.mask = 1 << kind;
            inst.accelerationStructureIndex = (uint32_t)used.count;
            inst.userID = (uint32_t)first;  // where this structure's quad data starts
            instances.push_back(inst);
            [used addObject:blas.accel[kind]];
        }
    }
    if (instances.empty()) return;

    MTLInstanceAccelerationStructureDescriptor *top = [MTLInstanceAccelerationStructureDescriptor descriptor];
    top.instancedAccelerationStructures = used;
    top.instanceCount = instances.size();
    top.instanceDescriptorType = MTLAccelerationStructureInstanceDescriptorTypeUserID;
    top.instanceDescriptorStride = sizeof(instances[0]);
    top.instanceDescriptorBuffer = [gDevice newBufferWithBytes:instances.data() length:instances.size() * sizeof(instances[0]) options:MTLResourceStorageModeShared];
    MTLAccelerationStructureSizes sizes = [gDevice accelerationStructureSizesWithDescriptor:top];
    id<MTLAccelerationStructure> accel = [gDevice newAccelerationStructureWithSize:sizes.accelerationStructureSize];
    id<MTLBuffer> topScratch = [gDevice newBufferWithLength:sizes.buildScratchBufferSize options:MTLResourceStorageModePrivate];
    id<MTLBuffer> scratch = [gDevice newBufferWithLength:MAX(scratchSize, (NSUInteger)256) options:MTLResourceStorageModePrivate];
    id<MTLBuffer> data = [gDevice newBufferWithBytes:gPendingQuads.data() length:gPendingQuads.size() * 4 options:MTLResourceStorageModeShared];
    if (!accel || !topScratch || !scratch || !data) return;

    if (gProfile) sample("count.blasBuilt", targets.count), sample("count.sections", used.count);
    if (targets.count) {
        id<MTLAccelerationStructureCommandEncoder> enc = [cb accelerationStructureCommandEncoder];
        for (NSUInteger i = 0; i < targets.count; i++)
            [enc buildAccelerationStructure:targets[i] descriptor:descs[i] scratchBuffer:scratch scratchBufferOffset:offsets[i]];
        [enc endEncoding];
    }
    id<MTLAccelerationStructureCommandEncoder> enc = [cb accelerationStructureCommandEncoder];
    [enc buildAccelerationStructure:accel descriptor:top scratchBuffer:topScratch scratchBufferOffset:0];
    [enc endEncoding];
    gSections = std::move(next);
    gUsed = used;
    gPendingVerts.clear();
    gSceneResident = [gDevice newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil];
    for (id<MTLAllocation> a in used) [gSceneResident addAllocation:a];
    [gSceneResident addAllocation:accel];
    [gSceneResident commit];
    gAccel = accel;
    gQuads = data;
    gBuiltSections = geometryOf(gPendingSections);
}

// Entities move every frame, so they get a small structure of their own that only sun rays look at.
static id<MTLAccelerationStructure> buildEntities(id<MTLCommandBuffer> cb) {
    static id<MTLAccelerationStructure> none;  // with nothing to cast a shadow, build the placeholder once
    if (gEntityVerts.empty() && none) return none;
    std::vector<float> verts = gEntityVerts;
    if (verts.empty()) verts.assign(12, 0.0f);  // one degenerate quad: nothing to hit
    size_t quads = verts.size() / 12;
    std::vector<uint32_t> indices;
    for (uint32_t q = 0; q < quads; q++) {
        uint32_t v = q * 4;
        indices.insert(indices.end(), {v, v + 1, v + 2, v, v + 2, v + 3});
    }
    MTLAccelerationStructureTriangleGeometryDescriptor *geo = [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
    geo.vertexBuffer = [gDevice newBufferWithBytes:verts.data() length:verts.size() * 4 options:MTLResourceStorageModeShared];
    geo.vertexStride = 12;
    geo.indexBuffer = [gDevice newBufferWithBytes:indices.data() length:indices.size() * 4 options:MTLResourceStorageModeShared];
    geo.indexType = MTLIndexTypeUInt32;
    geo.triangleCount = quads * 2;
    geo.opaque = YES;
    MTLPrimitiveAccelerationStructureDescriptor *desc = [MTLPrimitiveAccelerationStructureDescriptor descriptor];
    desc.geometryDescriptors = @[ geo ];
    MTLAccelerationStructureSizes sizes = [gDevice accelerationStructureSizesWithDescriptor:desc];
    id<MTLAccelerationStructure> accel = [gDevice newAccelerationStructureWithSize:sizes.accelerationStructureSize];
    id<MTLBuffer> scratch = [gDevice newBufferWithLength:sizes.buildScratchBufferSize options:MTLResourceStorageModePrivate];
    id<MTLAccelerationStructureCommandEncoder> enc = [cb accelerationStructureCommandEncoder];
    [enc buildAccelerationStructure:accel descriptor:desc scratchBuffer:scratch scratchBufferOffset:0];
    [enc endEncoding];
    if (gEntityVerts.empty()) none = accel;
    return accel;
}

// Whether nothing that bounced and lamp light depends on has changed for as long as the history remembers: no block nearby,
// no lamp, no jump in the sky's colours. Mobs only stop sun rays, which are new every frame.
static bool steady(const float *u) {
    static std::vector<float> lights;
    static float sky[8];
    static uint64_t blocks = 0;
    static int since = 0;
    bool changed = u[55] > 0.5f || lights != gLights;  // u[55]: history dropped
    if (gPending) {  // somewhere in a loaded world a block changes every second: only shapes within 64 blocks count
        uint64_t now = 0;
        for (size_t i = 0; i < gPendingSections.size(); i += kSection) {
            float at[3];
            memcpy(at, &gPendingSections[i + 5], 12);
            if (MAX(fabsf(at[0]), MAX(fabsf(at[1]), fabsf(at[2]))) > 64) continue;
            for (int c : {0, 1, 2}) now = (now ^ (uint32_t)gPendingSections[i + c]) * 0x100000001b3;
        }
        changed |= now != blocks;
        blocks = now;
    }
    for (int i = 0; i < 8; i++) changed |= fabsf(u[60 + i] - sky[i]) > 0.03f;  // sunColor, skyColor
    if (changed) {
        lights = gLights;
        memcpy(sky, u + 60, sizeof(sky));
        since = 0;
    } else since++;
    if (gProfile) sample("count.steady", since);
    return since > 120;
}

static void makeScaler(id<MTLTexture> from, NSUInteger w, NSUInteger h) {
    static id<MTL4Compiler> compiler;
    static NSUInteger tried[4];  // a size that was refused is not asked for again every frame
    const NSUInteger want[4] = {from.width, from.height, w, h};
    if (!memcmp(tried, want, sizeof(want))) return;
    memcpy(tried, want, sizeof(want));
    gScaler = nil;
    gSpecFull = nil;
    if (from.width == w || ![MTLFXSpatialScalerDescriptor supportsMetal4FX:gDevice]) return;
    if (!compiler) compiler = [gDevice newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:nil];
    MTLFXSpatialScalerDescriptor *d = [MTLFXSpatialScalerDescriptor new];
    d.colorTextureFormat = d.outputTextureFormat = from.pixelFormat;
    d.inputWidth = from.width;
    d.inputHeight = from.height;
    d.outputWidth = w;
    d.outputHeight = h;
    d.colorProcessingMode = MTLFXSpatialScalerColorProcessingModeHDR;
    id<MTL4FXSpatialScaler> scaler = compiler ? [d newSpatialScalerWithDevice:gDevice compiler:compiler] : nil;
    if (!scaler) return;
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:from.pixelFormat width:w height:h mipmapped:NO];
    t.storageMode = MTLStorageModePrivate;
    t.usage = MTLTextureUsageShaderRead | scaler.outputTextureUsage;
    gSpecFull = [gDevice newTextureWithDescriptor:t];
    gScalerFence = [gDevice newFence];
    if (gSpecFull && gScalerFence) gScaler = scaler;
}

// For what only some settings use: made when they are switched on, given back when they go off (frames in flight keep theirs).
static void need(bool wanted, id<MTLTexture> __strong &t, MTLPixelFormat f, NSUInteger w, NSUInteger h) {
    if (!wanted) t = nil;
    else if (!t || t.width != w || t.height != h || t.pixelFormat != f) t = makeTexture(f, w, h);
}

// MetalFX as a denoiser only (same size in and out), for bounce light [0] and lamp light [1]
static id<MTL4FXTemporalDenoisedScaler> gDenoiser[2];
static id<MTLTexture> gDenoised[2], gMerged[2], gGuide[6];  // normal, depth, motion, diffuse, specular, roughness
static id<MTLFence> gDenoiseFence;
static bool gDenoiseReset;

static void dropDenoiser() {
    for (int i = 0; i < 2; i++) gDenoiser[i] = nil, gDenoised[i] = gMerged[i] = nil;
    for (int i = 0; i < 6; i++) gGuide[i] = nil;
}

static bool makeDenoiser(NSUInteger w, NSUInteger h) {
    static id<MTL4Compiler> compiler;
    static NSUInteger tried[2];  // a refused size is not asked for again every frame
    if (gDenoiser[1] && gGuide[0].width == w && gGuide[0].height == h) return true;
    if (tried[0] == w && tried[1] == h && !gDenoiser[1]) return false;
    tried[0] = w, tried[1] = h;
    dropDenoiser();
    if (![MTLFXTemporalDenoisedScalerDescriptor supportsMetal4FX:gDevice]) return false;
    if (!compiler) compiler = [gDevice newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:nil];
    const MTLPixelFormat guide[6] = {MTLPixelFormatRGBA16Float, MTLPixelFormatR32Float, MTLPixelFormatRG16Float,
                                     MTLPixelFormatRGBA8Unorm, MTLPixelFormatRGBA8Unorm, MTLPixelFormatR16Float};
    MTLFXTemporalDenoisedScalerDescriptor *d = [MTLFXTemporalDenoisedScalerDescriptor new];
    d.colorTextureFormat = d.outputTextureFormat = MTLPixelFormatRGBA16Float;
    d.normalTextureFormat = guide[0];
    d.depthTextureFormat = guide[1];
    d.motionTextureFormat = guide[2];
    d.diffuseAlbedoTextureFormat = guide[3];
    d.specularAlbedoTextureFormat = guide[4];
    d.roughnessTextureFormat = guide[5];
    d.inputWidth = d.outputWidth = w;
    d.inputHeight = d.outputHeight = h;
    d.requiresSynchronousInitialization = YES;
    id<MTL4FXTemporalDenoisedScaler> made[2];
    for (int i = 0; i < 2; i++) {
        made[i] = compiler ? [d newTemporalDenoisedScalerWithDevice:gDevice compiler:compiler] : nil;
        if (!made[i]) {
            NSLog(@"MetalRT: no MetalFX denoiser at %lux%lu, keeping our own", (unsigned long)w, (unsigned long)h);
            return false;
        }
    }
    for (int i = 0; i < 6; i++) gGuide[i] = makeTexture(guide[i], w, h);
    for (int i = 0; i < 2; i++) {
        MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:w height:h mipmapped:NO];
        t.storageMode = MTLStorageModePrivate;
        t.usage = MTLTextureUsageShaderRead | made[i].outputTextureUsage;
        gDenoised[i] = [gDevice newTextureWithDescriptor:t];
        gMerged[i] = makeTexture(MTLPixelFormatRGBA16Float, w, h);
        gDenoiser[i] = made[i];
    }
    if (!gDenoiseFence) gDenoiseFence = [gDevice newFence];
    gDenoiseReset = true;
    return true;
}

// Returns true when history is invalid.
static bool resize(id<MTLTexture> color, id<MTLTexture> depth, NSUInteger div, NSUInteger shadowRes, bool fineSpec, Uses uses) {
    NSUInteger w = color.width, h = color.height;
    NSUInteger rw = MAX(w / div, (NSUInteger)1), rh = MAX(h / div, (NSUInteger)1);
    NSUInteger sdiv = fineSpec ? MAX(div / 2, (NSUInteger)1) : div;  // reflection resolution
    bool changed = !gColor || gColor.width != w || gColor.height != h || gColor.pixelFormat != color.pixelFormat ||
                   gDepth.pixelFormat != depth.pixelFormat || gMat.width != rw || gMat.height != rh || gSpecWidth != MAX(w / sdiv, (NSUInteger)1);
    if (changed) {
        gColor = makeTexture(color.pixelFormat, w, h);
        gDepth = makeTexture(depth.pixelFormat, w, h);
        gOut = makeTexture(color.pixelFormat, w, h);
        for (int i = 0; i < 3; i++) {
            gLight[i] = makeTexture(MTLPixelFormatRGBA16Float, rw, rh);
            gRefl[i] = makeTexture(MTLPixelFormatRGBA16Float, rw, rh);
        }
        for (int i = 0; i < 2; i++) {
            gGeom[i] = makeTexture(MTLPixelFormatRGBA32Float, rw, rh);
            gBloom[i] = makeTexture(MTLPixelFormatRGBA16Float, MAX(w / 4, (NSUInteger)1), MAX(h / 4, (NSUInteger)1));
        }
        gMat = makeTexture(MTLPixelFormatRGBA8Unorm, rw, rh);
        for (int i = 0; i < 2; i++) {
            gCount[i] = makeTexture(MTLPixelFormatRGBA16Float, rw, rh);
            gWave[i] = makeTexture(MTLPixelFormatRGBA32Float, 512, 512);
        }
        gField = makeTexture(MTLPixelFormatRG16Float, 512, 512);
        MTLTextureDescriptor *world = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:color.pixelFormat width:w height:h mipmapped:NO];
        world.storageMode = MTLStorageModePrivate;
        world.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;  // splashes
        for (int i = 0; i < 2; i++) gWorld[i] = [gDevice newTextureWithDescriptor:world];
        gFinal = nil;
        gTiles = [gDevice newBufferWithLength:kTileLists * (16 + 4 * tilesIn(gOut)) options:MTLResourceStorageModePrivate];
        gStreak = 0;
    }
    gSpecWidth = MAX(w / sdiv, (NSUInteger)1);
    for (id<MTLTexture> __strong &t : gSpec) need(uses.mirrors, t, MTLPixelFormatRGBA16Float, gSpecWidth, MAX(h / sdiv, (NSUInteger)1));
    for (id<MTLTexture> __strong &t : gSpecGeom) need(uses.mirrors, t, MTLPixelFormatRGBA16Float, gSpecWidth, MAX(h / sdiv, (NSUInteger)1));
    for (id<MTLTexture> __strong &t : gMotion) need(uses.motion, t, MTLPixelFormatRGBA32Float, w, h);
    for (id<MTLTexture> __strong &t : gTaa) need(uses.taa, t, MTLPixelFormatRGBA16Float, w, h);
    need(uses.interp, gInterp, color.pixelFormat, w, h);
    need(uses.shadowMap, gShadow, MTLPixelFormatR32Float, shadowRes, shadowRes);
    if (!uses.last) gFinal = nil;
    else if (!gFinal) {  // splashes are drawn into it
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:color.pixelFormat width:w height:h mipmapped:NO];
        d.storageMode = MTLStorageModePrivate;
        d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        gFinal = [gDevice newTextureWithDescriptor:d];
    }
    return changed;
}

// each pass reads what the one before wrote
static void barrier(id<MTL4ComputeCommandEncoder> enc) {
    [enc barrierAfterEncoderStages:MTLStageDispatch | MTLStageBlit
               beforeEncoderStages:MTLStageDispatch | MTLStageBlit
                 visibilityOptions:MTL4VisibilityOptionDevice];
}

static void stamp(id<MTL4ComputeCommandEncoder> enc, Frame &f, const std::string &pass) {
    if (!f.stamps || f.passes.size() >= kStamps) return;
    [enc writeTimestampWithGranularity:MTL4TimestampGranularityPrecise intoHeap:f.stamps atIndex:f.passes.size()];
    f.passes.push_back(variant() + pass);
}

// Call once the frame that wrote the stamps has finished: nothing here waits for the GPU.
static void collect(Frame &f) {
    if (f.passes.size() < 2) return;
    NSData *data = [f.stamps resolveCounterRange:NSMakeRange(0, f.passes.size())];
    if (data) {
        const MTL4TimestampHeapEntry *t = (const MTL4TimestampHeapEntry *)data.bytes;
        double ms = 1000.0 / gDevice.queryTimestampFrequency;
        std::map<std::string, double> frame;  // passes that run twice add up
        for (size_t i = 1; i < f.passes.size(); i++) frame[f.passes[i]] += (t[i].timestamp - t[i - 1].timestamp) * ms;
        for (auto &p : frame) sample(p.first, p.second);
        std::string prefix = f.passes[0].substr(0, f.passes[0].size() - strlen("start"));
        sample(prefix + "total.stamped", (t[f.passes.size() - 1].timestamp - t[0].timestamp) * ms);
    }
    f.passes.clear();
}

// passes the other shader lacks run as built in
static id<MTLComputePipelineState> pipeOf(NSString *name) { return (gUse ? gOthers[gUse - 1][name] : nil) ?: gPipes[name]; }

static void run(id<MTL4ComputeCommandEncoder> enc, Frame &f, NSString *name, id<MTLTexture> sizeOf,
                NSArray<id<MTLTexture>> *textures, int constant = 0) {
    id<MTLComputePipelineState> pipe = pipeOf(name);
    if (!pipe) return;  // the older shader of an A/B run has no such pass
    for (NSUInteger i = 0; i < textures.count; i++) [gTable setTexture:textures[i].gpuResourceID atIndex:i];
    int slot = 0;
    while (slot < 5 && kConstants[slot] != constant) slot++;
    [gTable setAddress:f.constants.gpuAddress + 1024 + 16 * slot atIndex:2];
    [enc setComputePipelineState:pipe];
    [enc setArgumentTable:gTable];
    [enc dispatchThreads:MTLSizeMake(sizeOf.width, sizeOf.height, sizeOf.depth) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    barrier(enc);
    if (f.stamps) {
        std::string pass(name.UTF8String);
        if (constant) pass += "." + std::to_string(constant);
        stamp(enc, f, pass);
    }
}

static void finishPass(id<MTL4ComputeCommandEncoder> enc, Frame &f, NSString *name, int constant = 0) {
    barrier(enc);
    if (f.stamps) stamp(enc, f, std::string(name.UTF8String) + (constant ? "." + std::to_string(constant) : ""));
}

// Sorts the 8x8 tiles of `target` into two lists, for runTiles.
static void sortTiles(id<MTL4ComputeCommandEncoder> enc, Frame &f, NSString *name, NSArray<id<MTLTexture>> *textures, id<MTLTexture> target) {
    for (NSUInteger i = 0; i < textures.count; i++) [gTable setTexture:textures[i].gpuResourceID atIndex:i];
    [gTable setAddress:gTiles.gpuAddress atIndex:10];
    [gTable setAddress:gTiles.gpuAddress + 16 * kTileLists atIndex:11];
    [enc setArgumentTable:gTable];
    [enc setComputePipelineState:pipeOf(@"tileResetKernel")];
    [enc dispatchThreads:MTLSizeMake(kTileLists, 1, 1) threadsPerThreadgroup:MTLSizeMake(kTileLists, 1, 1)];
    barrier(enc);
    [enc setComputePipelineState:pipeOf(name)];
    [enc dispatchThreads:MTLSizeMake((target.width + 7) / 8, (target.height + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    finishPass(enc, f, name);
}

// Like run, but only on the tiles sortTiles put in this list.
static void runTiles(id<MTL4ComputeCommandEncoder> enc, Frame &f, NSString *name, NSUInteger list, id<MTLTexture> target,
                     NSArray<id<MTLTexture>> *textures, int constant = 0) {
    for (NSUInteger i = 0; i < textures.count; i++) [gTable setTexture:textures[i].gpuResourceID atIndex:i];
    int slot = 0;
    while (slot < 5 && kConstants[slot] != constant) slot++;
    [gTable setAddress:f.constants.gpuAddress + 1024 + 16 * slot atIndex:2];
    [gTable setAddress:gTiles.gpuAddress + 16 * kTileLists + 4 * list * tilesIn(target) atIndex:10];
    [enc setComputePipelineState:pipeOf(name)];
    [enc setArgumentTable:gTable];
    [enc dispatchThreadgroupsWithIndirectBuffer:gTiles.gpuAddress + 16 * list threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    finishPass(enc, f, name, constant);
}

static void copy(id<MTL4ComputeCommandEncoder> enc, NSArray<id<MTLTexture>> *from, NSArray<id<MTLTexture>> *to) {
    for (NSUInteger i = 0; i < from.count; i++) [enc copyFromTexture:from[i] toTexture:to[i]];
    barrier(enc);
}

// Drops and crowns of the impacts still in the air, over the finished picture. Without any, nothing is encoded.
static id<MTL4ComputeCommandEncoder> drawSplashes(id<MTL4ComputeCommandEncoder> enc, Frame &f, id<MTLTexture> target) {
    struct Draw { NSUInteger event, drops; bool crown; };
    std::vector<Draw> draws;
    for (int i = 0; i < (int)gFluids[0]; i++) {
        const float *e = gFluids.data() + 8 + i * 20;
        float age = e[4], height = e[5], kind = e[6], drops = e[12];
        bool ring = gFluids[5] > 0.5f;  // the connected ring needs no drops
        bool crown = kind < 1.5f && (ring ? gFluids[kind > 0.5f ? 7 : 6] > 0.5f && height > 0.03f : drops > 0 && height > 0.12f) && age < 4;
        // two flights of the highest drop are the longest anything lives; embers and steam take up to 4 s
        if (age > 4) drops = 0;
        if (drops > 0 || crown) draws.push_back({(NSUInteger)i, (NSUInteger)drops, crown});
    }
    if (draws.empty()) return enc;
    [enc endEncoding];
    MTL4RenderPassDescriptor *pass = [MTL4RenderPassDescriptor new];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTL4RenderCommandEncoder> r = [f.cb renderCommandEncoderWithDescriptor:pass];
    [r barrierAfterQueueStages:MTLStageDispatch | MTLStageBlit beforeStages:MTLStageVertex | MTLStageFragment
             visibilityOptions:MTL4VisibilityOptionDevice];
    [gTable setTexture:gOut.gpuResourceID atIndex:0];
    [gTable setTexture:gDepth.gpuResourceID atIndex:1];
    [r setArgumentTable:gTable atStages:MTLRenderStageVertex | MTLRenderStageFragment];
    for (Draw &d : draws)
        if (d.crown) {
            bool ring = gFluids[5] > 0.5f;
            [r setRenderPipelineState:ring ? gRingPipe : gCrownPipe];
            [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:(ring ? 96 * 16 : 64 * 8) * 6 instanceCount:1 baseInstance:d.event];
        }
    [r setRenderPipelineState:gDropPipe];
    for (Draw &d : draws)
        if (d.drops)
            [r drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:d.drops
                 baseInstance:d.event << 16];
    [r endEncoding];
    enc = [f.cb computeCommandEncoder];
    [enc barrierAfterQueueStages:MTLStageFragment beforeStages:MTLStageDispatch | MTLStageBlit
               visibilityOptions:MTL4VisibilityOptionDevice];
    stamp(enc, f, "splashes");
    return enc;
}

// The parts of the picture that can show glass (from and to, 0-1), so only those look for it. Never too small.
static void glassOnScreen(const float *u, float *out) {
    simd_float4x4 viewProj;
    memcpy(&viewProj, u + 16, 64);
    simd_float3 eye = simd_make_float3(u[48], u[49], u[50]);
    simd_float4 *rects = (simd_float4 *)out + 1;
    const simd_float4 all = simd_make_float4(0, 0, 1, 1);
    uint32_t n = 0;
    for (const Box &b : gGlassBoxes) {
        simd_float3 lo = b.lo - eye - 0.05f, hi = b.hi - eye + 0.05f;
        if (simd_length(simd_max(simd_max(lo, -hi), 0.0f)) > 64) continue;  // as far as reflectKernel looks
        simd_float2 from = simd_make_float2(INFINITY, INFINITY), to = -from;
        int behind = 0;
        for (int i = 0; i < 8; i++) {
            simd_float4 c = simd_mul(viewProj, simd_make_float4(i & 1 ? hi.x : lo.x, i & 2 ? hi.y : lo.y, i & 4 ? hi.z : lo.z, 1));
            if (c.w < 0.01f) {
                behind++;
                continue;
            }
            simd_float2 at = c.xy / c.w * 0.5f + 0.5f;
            from = simd_min(from, at);
            to = simd_max(to, at);
        }
        if (behind == 8) continue;
        if (behind || n == kGlassMax) {  // reaches past the camera, or too many to list
            rects[0] = all;
            n = 1;
            break;
        }
        if (to.x > 0 && to.y > 0 && from.x < 1 && from.y < 1) rects[n++] = simd_make_float4(from, to);
    }
    memcpy(out, &n, 4);
}

#define JNI(name) Java_dev_metalrt_Native_##name

extern "C" JNIEXPORT void JNICALL JNI(setScene)(JNIEnv *env, jclass, jobject verts, jobject quads, jint quadCount,
                                              jobject sections, jint sectionCount) {
    Timed timed{"cpu.setScene"};
    float *v = (float *)env->GetDirectBufferAddress(verts);
    uint32_t *q = (uint32_t *)env->GetDirectBufferAddress(quads);
    gPendingQuads.assign(q, q + (size_t)quadCount * 2);
    int32_t *s = (int32_t *)env->GetDirectBufferAddress(sections);
    gPendingSections.assign(s, s + (size_t)sectionCount * kSection);
    if (!sectionCount) gPendingVerts.clear();
    for (jint i = 0; i < sectionCount; i++, s += kSection)
        if (s[10] >= 0)
            gPendingVerts[(uint64_t)(uint32_t)s[0] << 32 | (uint32_t)s[1]] =
                    {s[2], std::vector<float>(v + (size_t)s[10] * 12, v + ((size_t)s[10] + s[4]) * 12)};
    gPending = true;
}

extern "C" JNIEXPORT void JNICALL JNI(setLights)(JNIEnv *env, jclass, jobject lights, jint count) {
    float *v = (float *)env->GetDirectBufferAddress(lights);
    gLights.assign(v, v + (size_t)count * 8);
}

extern "C" JNIEXPORT void JNICALL JNI(setFluids)(JNIEnv *env, jclass, jobject data, jint bytes) {
    float *v = (float *)env->GetDirectBufferAddress(data);
    gFluids.assign(v, v + MIN((size_t)bytes, (size_t)kFluidsMax) / 4);
}

extern "C" JNIEXPORT void JNICALL JNI(setEntities)(JNIEnv *env, jclass, jobject verts, jobject before, jint quadCount) {
    float *v = (float *)env->GetDirectBufferAddress(verts), *p = (float *)env->GetDirectBufferAddress(before);
    gEntityVerts.assign(v, v + (size_t)quadCount * 12);
    gEntityPrev.assign(p, p + (size_t)quadCount * 12);
}

// The queue MetalRender draws on, or nil when its layout is not the one we know.
static id<MTL4CommandQueue> frameQueueOf(jlong mrContext, id<MTLDevice> device) {
    void **slots = (void **)mrContext;
    if (!slots || slots[0] != (__bridge void *)device) return nil;
    id queue = (__bridge id)slots[1];
    return [NSStringFromClass([queue class]) isEqualToString:@"MRQueue"] ? [queue valueForKey:@"q4"] : nil;
}

// A small command buffer of our own, between MetalRender's work on the same queue.
static bool submitExtra(id<MTL4CommandQueue> queue, NSArray<id<MTLTexture>> *textures,
                        void (^encode)(id<MTL4ComputeCommandEncoder>, Frame &),
                        std::atomic<float> *timing = nullptr, const float *cine = nullptr) {
    Frame &f = gExtra[gExtraIdx = (gExtraIdx + 1) % 9];
    if (f.done && ![gFrameDone waitUntilSignaledValue:f.done timeoutMS:4000]) return false;
    if (gProfile) collect(f);
    [f.allocator reset];
    f.keep = textures;
    [f.resident removeAllAllocations];
    for (id<MTLAllocation> a in textures) [f.resident addAllocation:a];
    [f.resident addAllocation:f.constants];
    if (cine) {
        memcpy((char *)f.constants.contents + CINE_AT, cine, CINE * 4);
        [gTable setAddress:f.constants.gpuAddress + CINE_AT atIndex:8];
    }
    [f.resident commit];
    [f.cb beginCommandBufferWithAllocator:f.allocator];
    [f.cb useResidencySet:f.resident];
    id<MTL4ComputeCommandEncoder> enc = [f.cb computeCommandEncoder];
    [enc barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageDispatch | MTLStageBlit
               visibilityOptions:MTL4VisibilityOptionDevice];
    encode(enc, f);
    [enc barrierAfterStages:MTLStageDispatch | MTLStageBlit beforeQueueStages:MTLStageAll
          visibilityOptions:MTL4VisibilityOptionDevice];
    [enc endEncoding];
    [f.cb endCommandBuffer];
    MTL4CommitOptions *options = [MTL4CommitOptions new];
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> done) {
        if (timing) *timing = (float)((done.GPUEndTime - done.GPUStartTime) * 1000);
        if (timing && gProfile) sample(timing == &gInterpMs ? "interpolate" : "sky.commit", *timing);
    }];
    id<MTL4CommandBuffer> cb = f.cb;
    [queue commit:&cb count:1 options:options];
    f.done = ++gFrameValue;
    [queue signalEvent:gFrameDone value:f.done];
    return true;
}

// Replaces the finished picture with the in-between frame; the finished one is kept for restore().
extern "C" JNIEXPORT jboolean JNICALL JNI(interpolate)(JNIEnv *, jclass, jlong mrContext, jlong colorHandle) {
    @autoreleasepool {
        id<MTLTexture> color = (__bridge id<MTLTexture>)(void *)colorHandle;
        if (!color || !gFinal || !gInterp || !gMotion[0] || gStreak < 2 || color.width != gFinal.width || color.height != gFinal.height ||
            color.pixelFormat != gFinal.pixelFormat) return false;
        id<MTL4CommandQueue> queue = frameQueueOf(mrContext, color.device);
        if (!queue) return false;
        int cur = gIdx, old = gIdx ^ 1;
        NSArray *textures = @[ color, gFinal, gInterp, gWorld[cur], gWorld[old], gMotion[cur], gMotion[old] ];
        return submitExtra(queue, textures, ^(id<MTL4ComputeCommandEncoder> enc, Frame &f) {
            copy(enc, @[ color ], @[ gFinal ]);
            for (NSUInteger i = 0; i < 6; i++) {
                id<MTLTexture> t = @[ gFinal, gWorld[cur], gWorld[old], gMotion[cur], gMotion[old], gInterp ][i];
                [gTable setTexture:t.gpuResourceID atIndex:i];
            }
            [enc setComputePipelineState:gPipes[@"interpKernel"]];
            [enc setArgumentTable:gTable];
            [enc dispatchThreads:MTLSizeMake(color.width, color.height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            barrier(enc);
            copy(enc, @[ gInterp ], @[ color ]);
        }, &gInterpMs);
    }
}

extern "C" JNIEXPORT void JNICALL JNI(restore)(JNIEnv *, jclass, jlong mrContext, jlong colorHandle) {
    @autoreleasepool {
        id<MTLTexture> color = (__bridge id<MTLTexture>)(void *)colorHandle;
        id<MTL4CommandQueue> queue = color ? frameQueueOf(mrContext, color.device) : nil;
        if (!queue || !gFinal) return;
        submitExtra(queue, @[ color, gFinal ], ^(id<MTL4ComputeCommandEncoder> enc, Frame &f) {
            copy(enc, @[ gFinal ], @[ color ]);
        });
    }
}

// Emergency Mode: give the memory back. Pipelines and queues stay, so switching on again is immediate.
// Exclusive lighting: what record.metal notes per pixel while MetalRender draws the terrain.
static id<MTLBuffer> gRecord;

static id<MTLBuffer> recordFor(id<MTLDevice> device, NSUInteger w, NSUInteger h) {
    if (gRecord.length != w * h * 4) gRecord = [device newBufferWithLength:w * h * 4 options:MTLResourceStorageModeShared];
    return gRecord;
}

extern "C" JNIEXPORT jlong JNICALL JNI(terrainPipeline)(JNIEnv *env, jclass, jlong colorHandle, jstring source) {
    @autoreleasepool {
        id<MTLTexture> color = (__bridge id<MTLTexture>)(void *)colorHandle;
        const char *src = env->GetStringUTFChars(source, nullptr);
        NSError *error = nil;
        id<MTLLibrary> ours = [color.device newLibraryWithSource:@(src) options:nil error:&error];
        env->ReleaseStringUTFChars(source, src);
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [ours newFunctionWithName:@"mrt_vs"];
        d.fragmentFunction = [ours newFunctionWithName:@"mrt_terrain"];
        d.colorAttachments[0].pixelFormat = color.pixelFormat;
        d.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
        id<MTLRenderPipelineState> pipe = d.vertexFunction && d.fragmentFunction
                ? [color.device newRenderPipelineStateWithDescriptor:d error:&error] : nil;
        if (!pipe) fprintf(stderr, "MetalRT: no terrain pipeline: %s\n", error.localizedDescription.UTF8String ?: "function missing");
        return (jlong)(__bridge_retained void *)pipe;  // kept for the life of the game
    }
}

extern "C" JNIEXPORT void JNICALL JNI(bindRecord)(JNIEnv *, jclass, jlong encoder, jlong colorHandle) {
    id<MTLRenderCommandEncoder> enc = (__bridge id<MTLRenderCommandEncoder>)(void *)encoder;
    id<MTLTexture> color = (__bridge id<MTLTexture>)(void *)colorHandle;
    uint32_t size[2] = {(uint32_t)color.width, (uint32_t)color.height};
    [enc setFragmentBuffer:recordFor(color.device, color.width, color.height) offset:0 atIndex:20];
    [enc setFragmentBytes:size length:sizeof(size) atIndex:21];
}

extern "C" JNIEXPORT jboolean JNICALL JNI(release)(JNIEnv *, jclass) {
    @autoreleasepool {
        // Metal 4 retains nothing: wait, without blocking, until the last frame using these is done
        if (gFrameDone && gFrameDone.signaledValue < gFrameValue) return false;
        for (Frame *frames : {gFrames, gExtra})
            for (int i = 0; i < (frames == gFrames ? 3 : 9); i++) {
                frames[i].keep = nil;
                [frames[i].resident removeAllAllocations];
                [frames[i].resident commit];
            }
        gAccel = nil;
        gQuads = nil;
        gUsed = nil;
        gSceneResident = nil;
        gSections.clear();
        gPendingVerts.clear();
        gPendingQuads = {};
        gPendingSections = {};
        gEntityVerts = {};
        gEntityPrev = {};
        gLights = {};
        gFluids = {};
        gPending = false;
        gColor = gDepth = gOut = gShadow = gMat = gField = gFinal = gInterp = nil;
        gTiles = nil;
        for (int i = 0; i < 2; i++) gWave[i] = gCount[i] = gMotion[i] = gWorld[i] = gTaa[i] = gBloom[i] = gGeom[i] = gSpecGeom[i] = nil;
        for (int i = 0; i < 3; i++) gLight[i] = gRefl[i] = nil;
        for (int i = 0; i < 4; i++) gSpec[i] = nil;
        gTrans = gMulti = gSkyView = gSkyMap = gNoise = gWeather = gSkyOut = gCloudShade = gRoof = nil;
        for (int i = 0; i < 2; i++) gCloud[i] = gCloudDist[i] = gFog[i] = nil;
        gStreak = 0;
        gRecord = nil;
        gSun = nil;
        dropDenoiser();
        return true;
    }
}

extern "C" JNIEXPORT jint JNICALL JNI(gpuLoad)(JNIEnv *, jclass) {
    @autoreleasepool {
        int load = -1;
        io_iterator_t found;
        if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &found) != KERN_SUCCESS) return load;
        for (io_object_t gpu; (gpu = IOIteratorNext(found)); IOObjectRelease(gpu)) {
            NSDictionary *stats = CFBridgingRelease(IORegistryEntryCreateCFProperty(gpu, CFSTR("PerformanceStatistics"),
                                                                                    kCFAllocatorDefault, 0));
            NSNumber *used = stats[@"Device Utilization %"];
            if (used) load = MAX(load, used.intValue);
        }
        IOObjectRelease(found);
        return load;
    }
}

extern "C" JNIEXPORT jlong JNICALL JNI(memoryBytes)(JNIEnv *, jclass) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
    return (jlong)info.phys_footprint;
}

// "name median p95 p99 samples" per line, then clears.
extern "C" JNIEXPORT jstring JNICALL JNI(profile)(JNIEnv *env, jclass) {
    std::lock_guard<std::mutex> lock(gSampleLock);
    std::string out = "size " + std::to_string(gWidth) + "x" + std::to_string(gHeight) + "\n";
    for (auto &p : gSamples) {
        std::vector<double> &v = p.second;
        std::sort(v.begin(), v.end());
        char line[160];
        snprintf(line, sizeof(line), "%-24s %9.3f %9.3f %9.3f %5zu\n", p.first.c_str(), v[v.size() / 2], v[v.size() * 95 / 100],
                 v[v.size() * 99 / 100], v.size());
        out += line;
    }
    gSamples.clear();
    return env->NewStringUTF(out.c_str());
}

extern "C" JNIEXPORT void JNICALL JNI(sample)(JNIEnv *env, jclass, jstring name, jdouble ms) {
    if (!gProfile) return;
    const char *text = env->GetStringUTFChars(name, nullptr);
    sample(text, ms);
    env->ReleaseStringUTFChars(name, text);
}

extern "C" JNIEXPORT jfloat JNICALL JNI(interpMillis)(JNIEnv *, jclass) { return gInterpMs; }
extern "C" JNIEXPORT jfloat JNICALL JNI(gpuMillis)(JNIEnv *, jclass) { return gGpuMs + gSkyMs; }

// 0: base M1, 1: the middle, 2: strong enough for everything at once
extern "C" JNIEXPORT jint JNICALL JNI(deviceTier)(JNIEnv *, jclass) {
    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        int tier = [device supportsFamily:MTLGPUFamilyApple9] ? 2 : [device supportsFamily:MTLGPUFamilyApple8] ? 1 : 0;
        for (NSString *big in @[ @"Pro", @"Max", @"Ultra" ]) if ([device.name containsString:big]) tier++;
        if (device.recommendedMaxWorkingSetSize < 6ull << 30) tier = MIN(tier, 1);  // 8 GB machines
        return MIN(tier, 2);
    }
}

// Drawn before the world, on its own command buffer. Null on success, else a message.
extern "C" JNIEXPORT jstring JNICALL JNI(paintSky)(JNIEnv *env, jclass, jlong mrContext, jlong colorHandle,
                                                   jobject cine, jint cloudDiv, jstring shader) {
    @autoreleasepool {
        auto fail = [&](NSString *m) { return env->NewStringUTF(m.UTF8String); };
        id<MTLTexture> color = (__bridge id<MTLTexture>)(void *)colorHandle;
        id<MTL4CommandQueue> queue = color ? frameQueueOf(mrContext, color.device) : nil;
        if (!queue) return fail(@"unsupported MetalRender version (queue)");
        if (!gDevice) {
            const char *src = env->GetStringUTFChars(shader, nullptr);
            NSString *error = setup(color.device, @(src));
            env->ReleaseStringUTFChars(shader, src);
            if (error) return fail(error);
        }
        float k[CINE];
        memcpy(k, env->GetDirectBufferAddress(cine), sizeof(k));
        bool clouds = k[K_CLOUD] > 0.5f, shade = k[K_LIGHT + 3] > 0;

        static float bakedHaze = -1;
        static bool bakedNoise = false;
        if (!gSkyView) {
            gTrans = makeTexture(MTLPixelFormatRGBA16Float, 256, 64);
            gMulti = makeTexture(MTLPixelFormatRGBA16Float, 32, 32);
            gSkyView = makeTexture(MTLPixelFormatRGBA16Float, 256, 128);
            gSkyMap = makeTexture(MTLPixelFormatRGBA16Float, 256, 128);
            MTLTextureDescriptor *d = [MTLTextureDescriptor new];
            d.textureType = MTLTextureType3D;
            d.pixelFormat = MTLPixelFormatRG8Unorm;
            d.width = d.height = d.depth = 128;
            d.storageMode = MTLStorageModePrivate;
            d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            gNoise = [gDevice newTextureWithDescriptor:d];
            gWeather = makeTexture(MTLPixelFormatRG8Unorm, 512, 512);
            bakedHaze = -1, bakedNoise = false;  // Emergency Mode threw the old ones away
            k[K_MOVED + 3] = 1;
        }
        if (!gSkyOut || gSkyOut.width != color.width || gSkyOut.height != color.height || gSkyOut.pixelFormat != color.pixelFormat)
            gSkyOut = makeTexture(color.pixelFormat, color.width, color.height);
        NSUInteger cw = MAX(color.width / cloudDiv, (NSUInteger)1), ch = MAX(color.height / cloudDiv, (NSUInteger)1);
        if (!clouds) gCloud[0] = gCloud[1] = gCloudDist[0] = gCloudDist[1] = nil;
        else if (!gCloud[0] || gCloud[0].width != cw || gCloud[0].height != ch) {
            for (int i = 0; i < 2; i++) {
                gCloud[i] = makeTexture(MTLPixelFormatRGBA16Float, cw, ch);
                gCloudDist[i] = makeTexture(MTLPixelFormatR16Float, cw, ch);
            }
            k[K_MOVED + 3] = 1;
        }
        if (!shade) gCloudShade = nil;
        else if (!gCloudShade) gCloudShade = makeTexture(MTLPixelFormatR8Unorm, 256, 256);
        if (!gTrans || !gMulti || !gSkyView || !gSkyMap || !gNoise || !gWeather || !gSkyOut || (clouds && !gCloudDist[1]))
            return fail(@"not enough memory for the sky");
        k[K_QUALITY + 3] = gDepthFresh && gDepth && gDepth.width == color.width ? 1 : 0;
        gDepthFresh = false;
        gCloudIdx ^= 1;
        id<MTLTexture> cloud = gCloud[gCloudIdx], was = gCloud[gCloudIdx ^ 1];
        id<MTLTexture> dist = gCloudDist[gCloudIdx], wasDist = gCloudDist[gCloudIdx ^ 1];
        id<MTLTexture> depth = gDepth ?: makeTexture(MTLPixelFormatDepth32Float, 1, 1);

        NSMutableArray *textures = [NSMutableArray arrayWithArray:@[ color, gTrans, gMulti, gSkyView, gSkyMap, gNoise, gWeather, gSkyOut, gPlain, depth ]];
        if (clouds) [textures addObjectsFromArray:@[ cloud, was, dist, wasDist ]];
        if (shade) [textures addObject:gCloudShade];
        bool bakeAir = fabsf(k[K_SKY + 1] - bakedHaze) > 0.01f, bakeNoise = !bakedNoise;
        bool sent = submitExtra(queue, textures, ^(id<MTL4ComputeCommandEncoder> enc, Frame &f) {
            stamp(enc, f, "sky.start");
            if (bakeNoise) {
                run(enc, f, @"cloudNoiseKernel", gNoise, @[ gNoise ]);
                run(enc, f, @"weatherKernel", gWeather, @[ gWeather ]);
            }
            if (bakeAir) {
                run(enc, f, @"transmittanceKernel", gTrans, @[ gTrans ]);
                run(enc, f, @"scatterKernel", gMulti, @[ gMulti, gTrans ]);
            }
            run(enc, f, @"skyViewKernel", gSkyView, @[ gSkyView, gTrans, gMulti ]);
            run(enc, f, @"skyMapKernel", gSkyMap, @[ gSkyMap, gNoise, gWeather, gTrans, gSkyView ]);
            if (shade) run(enc, f, @"cloudShadowKernel", gCloudShade, @[ gCloudShade, gNoise, gWeather, gPlain ]);
            if (clouds) run(enc, f, @"cloudKernel", cloud, @[ cloud, dist, was, wasDist, gNoise, gWeather, gTrans, gSkyView, depth ]);
            run(enc, f, @"skyKernel", gSkyOut, @[ gSkyOut, gSkyView, gTrans, clouds ? cloud : gPlain, gSkyMap, gNoise ]);
            copy(enc, @[ gSkyOut ], @[ color ]);
            stamp(enc, f, "sky.copy");
        }, &gSkyMs, k);
        if (!sent) return nullptr;  // the GPU is seconds behind: this frame keeps what was there
        if (bakeAir) bakedHaze = k[K_SKY + 1];
        bakedNoise = true;
        return nullptr;
    }
}

// Returns null on success, else a message.
extern "C" JNIEXPORT jstring JNICALL JNI(render)(JNIEnv *env, jclass, jlong mrContext, jlong colorHandle, jlong depthHandle,
                                                 jobject uniforms, jint uniformBytes, jobject cine, jint div, jint shadowRes,
                                                 jint denoise, jboolean reflDenoise, jboolean bloom, jint aa, jboolean motion, jstring shader, jint sunDiv) {
    @autoreleasepool {
        auto fail = [&](NSString *m) { return env->NewStringUTF(m.UTF8String); };
        id<MTLTexture> color = (__bridge id<MTLTexture>)(void *)colorHandle;
        id<MTLTexture> depth = (__bridge id<MTLTexture>)(void *)depthHandle;
        if (!mrContext || !color || !depth) return fail(@"MetalRender has no render target");

        // MetalRender 2.1.x MRContext starts with {device, queue, ...}. Checked by class name so a layout
        // change in a newer MetalRender disables ray tracing instead of crashing.
        void **slots = (void **)mrContext;
        if (slots[0] != (__bridge void *)color.device) return fail(@"unsupported MetalRender version (context layout)");
        id queue = (__bridge id)slots[1];
        if (![NSStringFromClass([queue class]) isEqualToString:@"MRQueue"])
            return fail(@"unsupported MetalRender version (queue)");
        id<MTL4CommandQueue> frameQueue = [queue valueForKey:@"q4"];

        if (!gDevice) {
            const char *src = env->GetStringUTFChars(shader, nullptr);
            NSString *error = setup(color.device, @(src));
            env->ReleaseStringUTFChars(shader, src);
            if (error) return fail(error);
        }
        float u[256] = {0};
        memcpy(u, env->GetDirectBufferAddress(uniforms), MIN((size_t)uniformBytes, sizeof(u)));
        float k[CINE];
        memcpy(k, env->GetDirectBufferAddress(cine), sizeof(k));
        bool sky = k[K_SKY] > 0.5f && gSkyMap, fog = k[K_FOG] > 0.5f;
        if (!sky) gSkyMs = 0;
        bool camera = k[K_LENS] > 0 || k[K_LENS + 2] > 0 || k[K_LENS + 3] > 0 || k[K_FILM] > 0 || k[K_FILM + 1] > 0 || k[K_GRADE] > 0.5f;
        bool falls = k[K_FALL] > 0 || k[K_FALL + 1] > 0, mirrors = u[76] > 0.5f;  // p2.x: reflections on
        bool moving = aa == 2 || motion || k[K_LENS + 2] > 0;  // TAA, interpolation and motion blur follow the same motion vectors
        bool fresh = resize(color, depth, div, shadowRes, u[111] == 1,  // p10.w: reflection quality
                            {mirrors, moving, aa == 2, (bool)motion, (int)u[73] == 1, camera || falls || motion});
        bool upscale = u[111] == 2 && mirrors;
        if (upscale) makeScaler(gSpec[0], color.width, color.height);
        upscale = upscale && gScaler;
        u[203] = upscale;  // skyLight.w
        static bool mirrored = false;
        if (fresh) u[55] = 1;  // prevCamOff.w: drop history
        if (fresh || gStreak == 0) u[INFO] = 1;
        int shadowMode = (int)u[73];  // p1.y
        NSUInteger fw = MAX(color.width / 4, (NSUInteger)1), fh = MAX(color.height / 4, (NSUInteger)1);
        if (!fog) gFog[0] = gFog[1] = nil;
        else if (!gFog[0] || gFog[0].width != fw || gFog[0].height != fh)
            for (int i = 0; i < 2; i++) gFog[i] = makeTexture(MTLPixelFormatRGBA16Float, fw, fh);

        bool roofed = falls || k[K_SURF] > 0 || k[K_SURF + 1] > 0, roofNew = roofed && !gRoof;
        if (!roofed) gRoof = nil;
        else if (roofNew) gRoof = makeTexture(MTLPixelFormatRGBA32Float, 128, 128);

        bool still = steady(u);
        u[212] = still && u[212] > 0.5f ? 0.75f : 0.5f;  // p12.x: share of frames settled light rests

        // Structures can only be built with the classic API on M1/M2; the Metal 4 queue waits for that work.
        // With nothing to build there is nothing to submit there, and no hand-over between the queues to pay for.
        static bool placeholder = false;  // buildEntities has made its empty structure
        if (gPending && refreshMaterials()) gPending = false;
        bool building = gPending || !gEntityVerts.empty() || !placeholder;
        id<MTLCommandBuffer> build = building ? [gQueue commandBuffer] : nil;
        if (gPending) buildScene(build);
        if (!gAccel) {
            [build commit];
            return nullptr;
        }
        id<MTLAccelerationStructure> entities = buildEntities(build);
        if (gEntityVerts.empty()) placeholder = true;
        u[103] = gGlass;  // p8.w
        if (gLights.empty()) gLights.assign(8, 0.0f);  // never zero length; the uniforms say how many count
        id<MTLBuffer> lights = [gDevice newBufferWithBytes:gLights.data() length:gLights.size() * 4
                                                   options:MTLResourceStorageModeShared];
        if (gEntityPrev.empty()) gEntityPrev.assign(12, 0.0f);
        id<MTLBuffer> before = [gDevice newBufferWithBytes:gEntityPrev.data() length:gEntityPrev.size() * 4
                                                   options:MTLResourceStorageModeShared];
        // still waited for when nothing was built: an earlier frame may have built and then been skipped
        uint64_t built = building ? ++gEventValue : gEventValue;
        [build encodeSignalEvent:gEvent value:built];
        if (gProfile && build)
            [build addCompletedHandler:^(id<MTLCommandBuffer> done) {
                sample("accel.build", (done.GPUEndTime - done.GPUStartTime) * 1000);
            }];
        [build commit];

        Frame &f = gFrames[gFrame = (gFrame + 1) % 3];
        // maxed settings can be very slow: skip the effect for this frame rather than switching it off for good
        {
            Timed timed{"cpu.waitForGpu"};
            if (f.done && ![gFrameDone waitUntilSignaledValue:f.done timeoutMS:4000]) return nullptr;
        }
        Timed encode{"cpu.encode"};
        if (gProfile) collect(f);
        [f.allocator reset];
        memcpy(f.constants.contents, u, sizeof(u));
        memcpy((char *)f.constants.contents + CINE_AT, k, sizeof(k));
        gFluids.resize(kFluidsMax / 4);
        memcpy((char *)f.constants.contents + kFluidsAt, gFluids.data(), kFluidsMax);
        if (!gDropPipe)
            if (NSString *error = makeSplashPipes(color.pixelFormat)) return fail(error);
        gWidth = color.width;
        gHeight = color.height;

        static uint64_t frames = 0;
        if (!gOthers.empty()) gUse = getenv("METALRT_AB_ONLY") ? 1 : (frames / 24) % (gOthers.size() + 1), gWarmUp = frames++ % 24 < 8;  // only: pictures from the first other shader
        gIdx ^= 1;
        int cur = gIdx, old = gIdx ^ 1;
        // just switched on: what the reflection history holds is from before they went off
        id<MTLTexture> pastSpec = mirrored ? gSpec[old] : gPlain, pastSpecGeom = mirrored ? gSpecGeom[old] : gPlain;
        mirrored = mirrors;
        NSMutableArray *keep = [NSMutableArray arrayWithArray:@[ color, depth, gColor, gDepth, gOut, gBloom[0],
            gBloom[1], gMat, entities, before, lights, gCells, gTiles ]];
        for (int i = 0; i < 3; i++) [keep addObjectsFromArray:@[ gLight[i], gRefl[i] ]];
        [keep addObjectsFromArray:@[ gGeom[0], gGeom[1], gWave[0], gWave[1], gField, gCount[0], gCount[1] ]];
        [keep addObjectsFromArray:@[ gWorld[0], gWorld[1] ]];
        for (id<MTLTexture> t : {gSpec[0], gSpec[1], gSpec[2], gSpec[3], gSpecGeom[0], gSpecGeom[1], gMotion[0], gMotion[1],
                                 gTaa[0], gTaa[1], gInterp, gShadow, gFinal}) if (t) [keep addObject:t];
        id<MTLTexture> skyMap = sky ? gSkyMap : gPlain, skyView = sky ? gSkyView : gPlain, shade = gCloudShade ?: gPlain;
        id<MTLTexture> cloud = gCloud[gCloudIdx] ?: gPlain, cloudDist = gCloudDist[gCloudIdx] ?: gPlain;
        id<MTLTexture> roof = gRoof ?: gPlain;
        [keep addObjectsFromArray:@[ gPlain, roof, skyMap, skyView, shade, cloud, cloudDist ]];
        if (fog) [keep addObjectsFromArray:@[ gFog[0], gFog[1] ]];
        if (upscale) [keep addObject:gSpecFull];
        // only worth its rays where it is finer than what the trace pass already does
        NSUInteger sunW = shadowMode == 2 && sunDiv && sunDiv < div ? MAX(color.width / sunDiv, (NSUInteger)1) : 0;
        if (!sunW) gSun = nil;
        else if (gSun.width != sunW || gSun.height != MAX(color.height / sunDiv, (NSUInteger)1))
            gSun = makeTexture(MTLPixelFormatR16Float, sunW, MAX(color.height / sunDiv, (NSUInteger)1));
        if (gSun) [keep addObject:gSun];
        bool mfx = u[216] > 0.5f && makeDenoiser(gLight[2].width, gLight[2].height);  // p13.x
        u[216] = mfx ? 1 : 0;
        if (!mfx) dropDenoiser();
        if (mfx) {
            for (int i = 0; i < 6; i++) [keep addObject:gGuide[i]];
            for (int i = 0; i < 2; i++) [keep addObject:gDenoised[i]], [keep addObject:gMerged[i]];
        }
        id<MTLBuffer> record = recordFor(color.device, color.width, color.height);
        [keep addObject:record];
        [f.resident removeAllAllocations];
        for (id<MTLAllocation> a in keep) [f.resident addAllocation:a];
        [f.resident addAllocation:f.constants];
        [f.resident addAllocation:gQuads];
        [f.resident commit];
        f.keep = @[ keep, gUsed, gAccel, gQuads, gSceneResident, upscale ? gScaler : (id)NSNull.null ];

        [f.cb beginCommandBufferWithAllocator:f.allocator];
        [f.cb useResidencySet:f.resident];
        [f.cb useResidencySet:gSceneResident];
        id<MTL4ComputeCommandEncoder> enc = [f.cb computeCommandEncoder];
        // wait for the world MetalRender has drawn earlier on this same queue
        [enc barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageDispatch | MTLStageBlit
                   visibilityOptions:MTL4VisibilityOptionDevice];
        [gTable setAddress:f.constants.gpuAddress atIndex:0];
        [gTable setResource:gAccel.gpuResourceID atBufferIndex:1];
        [gTable setAddress:gQuads.gpuAddress atIndex:3];
        [gTable setResource:entities.gpuResourceID atBufferIndex:4];
        [gTable setAddress:before.gpuAddress atIndex:5];
        [gTable setAddress:gCells.gpuAddress atIndex:6];
        [gTable setAddress:lights.gpuAddress atIndex:7];
        [gTable setAddress:f.constants.gpuAddress + CINE_AT atIndex:8];
        [gTable setAddress:f.constants.gpuAddress + kFluidsAt atIndex:9];

        stamp(enc, f, "start");
        copy(enc, @[ color, depth ], @[ gColor, gDepth ]);
        stamp(enc, f, "copy.in");
        run(enc, f, @"waveKernel", gWave[0], @[ gWave[old], gWave[cur], gField ]);
        run(enc, f, @"resolveKernel", gField, @[]);  // one thread per cell of the light cache
        if (roofed) run(enc, f, @"roofKernel", gRoof, @[ gRoof ], roofNew ? 1 : 0);
        if (shadowMode == 1) run(enc, f, @"shadowMapKernel", gShadow, @[ gShadow ]);
        run(enc, f, @"traceKernel", gMat, @[ gDepth, gShadow ?: gPlain, gLight[2], gRefl[2], gGeom[cur], gMat, gColor, gField,
            gCount[old], gGeom[old], skyMap, roof ]);
        if (gSun) run(enc, f, @"sunKernel", gSun, @[ gDepth, roof, gSun ]);
        if (mfx) {  // MetalFX reads the raw rays, before our own filters; it brings its own encoder
            run(enc, f, @"guideKernel", gGuide[0], @[ gGeom[cur], gGuide[0], gGuide[1], gGuide[2], gGuide[3], gGuide[4], gGuide[5] ]);
            [enc updateFence:gDenoiseFence afterEncoderStages:MTLStageDispatch];
            [enc endEncoding];
            matrix_float4x4 project;
            memcpy(&project, u + 160, sizeof(project));  // cleanViewProj
            for (int i = 0; i < 2; i++) {
                id<MTL4FXTemporalDenoisedScaler> s = gDenoiser[i];
                s.colorTexture = i ? gRefl[2] : gLight[2];
                s.normalTexture = gGuide[0];
                s.depthTexture = gGuide[1];
                s.motionTexture = gGuide[2];
                s.diffuseAlbedoTexture = gGuide[3];
                s.specularAlbedoTexture = gGuide[4];
                s.roughnessTexture = gGuide[5];
                s.outputTexture = gDenoised[i];
                s.depthReversed = YES;
                s.jitterOffsetX = s.jitterOffsetY = 0;
                s.motionVectorScaleX = gGuide[2].width;
                s.motionVectorScaleY = gGuide[2].height;
                s.worldToViewMatrix = matrix_identity_float4x4;  // the world here is already camera-centred
                s.viewToClipMatrix = project;
                s.shouldResetHistory = gDenoiseReset || fresh || u[55] > 0.5f;
                s.fence = gDenoiseFence;
                [s encodeToCommandBuffer:f.cb];
            }
            gDenoiseReset = false;
            enc = [f.cb computeCommandEncoder];
            [enc waitForFence:gDenoiseFence beforeEncoderStages:MTLStageDispatch | MTLStageBlit];
            stamp(enc, f, "metalfx.denoise");
        }
        run(enc, f, @"temporalKernel", gMat,
            @[ gLight[2], gRefl[2], gGeom[cur], gLight[old], gRefl[old], gGeom[old], gLight[cur], gRefl[cur], gCount[old], gCount[cur] ]);

        // ping-pong through the raw and old slots so the history in `cur` stays unblurred
        id<MTLTexture> l = gLight[cur], r = gRefl[cur];
        for (int i = 0; i < denoise; i++) {
            id<MTLTexture> ol = (i & 1) ? gLight[old] : gLight[2], orf = (i & 1) ? gRefl[old] : gRefl[2];
            run(enc, f, @"denoiseKernel", gMat, @[ l, r, gGeom[cur], ol, orf, gCount[cur] ], 1 << i);
            l = ol;
            r = orf;
        }
        if (mfx) {
            run(enc, f, @"mergeKernel", gMerged[0], @[ gDenoised[0], l, gMerged[0] ]);
            run(enc, f, @"mergeKernel", gMerged[1], @[ gDenoised[1], r, gMerged[1] ]);
            l = gMerged[0];
            r = gMerged[1];
        }
        if (mirrors) {
            glassOnScreen(u, (float *)((char *)f.constants.contents + kGlassAt));
            [gTable setAddress:f.constants.gpuAddress + kGlassAt atIndex:2];
            sortTiles(enc, f, @"reflectTilesKernel", @[ gGeom[cur], gMat, gSpec[2] ], gSpec[2]);
            runTiles(enc, f, @"reflectClearKernel", 1, gSpec[2], @[ gSpecGeom[cur] ]);
            runTiles(enc, f, @"reflectKernel", 0, gSpec[2], @[ gDepth, gColor, gField, gSpec[2], gSpecGeom[cur],
            gGeom[cur], gMat, gWorld[old], pastSpec, pastSpecGeom, skyMap, roof ]);
        }
        bool smoothRefl = reflDenoise && mirrors;
        if (smoothRefl) runTiles(enc, f, @"reflectTemporalKernel", 0, gSpec[2], @[ gSpec[2], gSpecGeom[cur], pastSpec, pastSpecGeom, gSpec[cur] ]);
        id<MTLTexture> spec = smoothRefl ? gSpec[cur] : gSpec[2] ?: gPlain;  // stays unfiltered as next frame's history
        if (denoise > 0 && smoothRefl) {
            runTiles(enc, f, @"reflectBlurKernel", 0, gSpec[2], @[ gSpec[cur], gSpecGeom[cur], gSpec[2] ], 1);
            runTiles(enc, f, @"reflectBlurKernel", 0, gSpec[2], @[ gSpec[2], gSpecGeom[cur], gSpec[3] ], 2);
            spec = gSpec[3];
        }
        if (upscale) {  // MetalFX brings its own encoder: ours ends before it and starts again after
            [enc updateFence:gScalerFence afterEncoderStages:MTLStageDispatch];
            [enc endEncoding];
            gScaler.colorTexture = spec;
            gScaler.outputTexture = gSpecFull;
            gScaler.inputContentWidth = spec.width;
            gScaler.inputContentHeight = spec.height;
            gScaler.fence = gScalerFence;
            [gScaler encodeToCommandBuffer:f.cb];
            enc = [f.cb computeCommandEncoder];
            [enc waitForFence:gScalerFence beforeEncoderStages:MTLStageDispatch | MTLStageBlit];
            stamp(enc, f, "metalfx");
        }
        if (bloom) {
            run(enc, f, @"brightKernel", gBloom[0], @[ gColor, r, gBloom[0], gGeom[cur] ]);
            run(enc, f, @"blurKernel", gBloom[0], @[ gBloom[0], gBloom[1] ], 0);
            run(enc, f, @"blurKernel", gBloom[0], @[ gBloom[1], gBloom[0] ], 1);
        }
        if (fog) run(enc, f, @"fogKernel", gFog[cur], @[ gDepth, gFog[old], gFog[cur], skyMap, shade ]);
        [gTable setAddress:record.gpuAddress atIndex:13];
        sortTiles(enc, f, @"compositeTilesKernel", @[ gGeom[cur], gOut ], gOut);
        NSArray *layers = @[ gColor, l, r, gGeom[cur], gMat, gBloom[0], gOut, gDepth, gField, spec, gSpecGeom[cur] ?: gPlain,
            fog ? gFog[cur] : gPlain, shade, cloud, cloudDist, skyView, roof, skyMap,
            upscale ? gSpecFull : spec, gSun ?: gPlain ];
        runTiles(enc, f, @"compositeKernel", 0, gOut, layers);
        runTiles(enc, f, @"compositeLeanKernel", 1, gOut, layers);
        // next frame's terrain starts from nothing
        [enc barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageBlit
                     visibilityOptions:MTL4VisibilityOptionDevice];
        [enc fillBuffer:record range:NSMakeRange(0, record.length) value:0];
        [enc barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageDispatch
                     visibilityOptions:MTL4VisibilityOptionDevice];
        id<MTLTexture> smooth = camera || falls ? gFinal : gWorld[cur];  // interpolation needs the finished picture in gWorld
        bool usable = moving && !fresh && u[INFO] < 0.5f;
        bool debugInterp = (int)u[DEBUG_VIEW] == 7;
        if (moving) run(enc, f, @"motionKernel", gMotion[cur], @[ gDepth, gGeom[cur], gMotion[cur] ]);
        if (aa == 2) run(enc, f, @"taaKernel", gOut, @[ gOut, gTaa[old], gMotion[cur], gMotion[old], gTaa[cur], smooth ]);
        else if (aa == 1) run(enc, f, @"fxaaKernel", gOut, @[ gOut, smooth ]);
        else {
            copy(enc, @[ gOut ], @[ smooth ]);
            stamp(enc, f, "copy.aa");
        }
        enc = drawSplashes(enc, f, smooth);
        // after anti-aliasing, whose history would smear anything this fast
        if (falls) run(enc, f, @"precipKernel", gFinal, @[ gFinal, gDepth, camera ? gOut : gWorld[cur], roof, skyMap ]);
        if (camera) run(enc, f, @"cameraKernel", gOut, @[ falls ? gOut : gFinal, gDepth, gMotion[cur] ?: gPlain, gWorld[cur] ]);
        gDepthFresh = true;
        if (motion && debugInterp && usable) {  // debug view: show the in-between frame instead
            run(enc, f, @"interpKernel", gOut, @[ gWorld[cur], gWorld[cur], gWorld[old], gMotion[cur], gMotion[old], gInterp ]);
            copy(enc, @[ gInterp ], @[ color ]);
        } else {
            copy(enc, @[ gWorld[cur] ], @[ color ]);
        }
        stamp(enc, f, "copy.out");
        gStreak = usable ? gStreak + 1 : moving ? 1 : 0;
        // later MetalRender work (hand, GUI, present) waits for us
        [enc barrierAfterStages:MTLStageDispatch | MTLStageBlit beforeQueueStages:MTLStageAll
              visibilityOptions:MTL4VisibilityOptionDevice];
        [enc endEncoding];
        [f.cb endCommandBuffer];

        MTL4CommitOptions *options = [MTL4CommitOptions new];
        double committed = now();
        std::string shaders = variant();
        [options addFeedbackHandler:^(id<MTL4CommitFeedback> done) {
            if (gProfile) sample("latency.commit-to-done", now() - committed);  // queueing included
            if (done.error) fprintf(stderr, "MetalRT: %s\n", done.error.localizedDescription.UTF8String);
            gGpuMs = (float)((done.GPUEndTime - done.GPUStartTime) * 1000);
            if (gProfile) {
                static double lastEnd = 0, lastStart = 0;  // seconds, GPU clock
                sample(shaders + "total.commit", gGpuMs);
                sample("mem.metal.MB", gDevice.currentAllocatedSize / 1048576.0);  // the whole game's
                if (lastEnd) sample("gpu.between", (done.GPUStartTime - lastEnd) * 1000), sample("gpu.period", (done.GPUStartTime - lastStart) * 1000);
                lastEnd = done.GPUEndTime;
                lastStart = done.GPUStartTime;
            }
        }];
        [frameQueue waitForEvent:gEvent value:built];
        id<MTL4CommandBuffer> cb = f.cb;
        [frameQueue commit:&cb count:1 options:options];
        f.done = ++gFrameValue;
        [frameQueue signalEvent:gFrameDone value:f.done];
        return nullptr;
    }
}
