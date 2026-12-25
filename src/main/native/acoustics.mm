// Runs acoustics.metal on its own command queue, so it never touches the renderer's. Never waits for the GPU:
// each call collects the previous result if it is ready and starts the next.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <jni.h>
#include <algorithm>
#include <cstring>

namespace {

constexpr int GRID_BYTES = 128 * 64 * 128 * 2, MAX_SOURCES = 64, MAX_RAYS = 1024, HEADER = 8, PER_SOURCE = 12;

struct Float4 { float x, y, z, w; };
struct Material { Float4 absorbScatter, reflect, loss; };
struct Params {
    Float4 listener;
    uint32_t rays, bounces, sources, connectBounces;
    Float4 source[MAX_SOURCES];
    Material material[13];
};
struct RayStat { float length, hits, escapes, first; Float4 absorb; };
struct Connection { Float4 early, late; };
struct Direct { Float4 gain, info; };

id<MTLDevice> device;
id<MTLCommandQueue> queue;
id<MTLComputePipelineState> rayPipeline, directPipeline;
id<MTLBuffer> gridBuffer, paramBuffer, statBuffer, connectionBuffer, directBuffer;
id<MTLCommandBuffer> pending;
int gridVersion = -1;

const char *acInit(NSString *source) {
    static NSString *message;
    if (rayPipeline) return nullptr;
    device = MTLCreateSystemDefaultDevice();
    if (!device) return "no Metal device";
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
    if (library) {
        rayPipeline = [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"traceRays"] error:&error];
        directPipeline = [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"directPaths"] error:&error];
    }
    if (!rayPipeline || !directPipeline) {
        message = error.localizedDescription;
        rayPipeline = nil;
        return message.UTF8String;
    }
    queue = [device newCommandQueue];
    auto buffer = [](size_t size) { return [device newBufferWithLength:size options:MTLResourceStorageModeShared]; };
    gridBuffer = buffer(GRID_BYTES);
    paramBuffer = buffer(sizeof(Params));
    statBuffer = buffer(MAX_RAYS * sizeof(RayStat));
    connectionBuffer = buffer(MAX_RAYS * MAX_SOURCES * sizeof(Connection));
    directBuffer = buffer(MAX_SOURCES * sizeof(Direct));
    return nullptr;
}

/** Sums the per-ray records of the finished pass. */
void reduce(float *out, float millis) {
    const Params &p = *static_cast<Params *>(paramBuffer.contents);
    const RayStat *stats = static_cast<RayStat *>(statBuffer.contents);
    float length = 0, hits = 0, escapes = 0, first = 0, absorb[3] = {0, 0, 0};
    for (uint32_t r = 0; r < p.rays; r++) {
        length += stats[r].length;
        hits += stats[r].hits;
        escapes += stats[r].escapes;
        first += stats[r].first;
        absorb[0] += stats[r].absorb.x;
        absorb[1] += stats[r].absorb.y;
        absorb[2] += stats[r].absorb.z;
    }
    float segments = std::max(hits + escapes, 1.0f);
    out[0] = length / std::max(hits, 1.0f);
    out[1] = escapes / segments;
    // an escaping ray is energy that never returns: fully absorbed
    for (int b = 0; b < 3; b++) out[2 + b] = (absorb[b] + escapes) / segments;
    out[5] = first / p.rays;
    out[6] = millis;
    out[7] = p.sources;
    const Connection *connections = static_cast<Connection *>(connectionBuffer.contents);
    const Direct *direct = static_cast<Direct *>(directBuffer.contents);
    for (uint32_t s = 0; s < p.sources; s++) {
        Connection sum = {};
        for (uint32_t r = 0; r < p.rays; r++) {
            const Connection &c = connections[r * p.sources + s];
            sum.early.x += c.early.x; sum.early.y += c.early.y; sum.early.z += c.early.z; sum.early.w += c.early.w;
            sum.late.x += c.late.x; sum.late.y += c.late.y; sum.late.z += c.late.z;
        }
        float *o = out + HEADER + s * PER_SOURCE, n = p.rays;
        const float values[PER_SOURCE] = {direct[s].gain.x, direct[s].gain.y, direct[s].gain.z, direct[s].gain.w,
                sum.early.x / n, sum.early.y / n, sum.early.z / n, sum.early.y > 0 ? sum.early.w / sum.early.y : 0,
                sum.late.x / n, sum.late.y / n, sum.late.z / n, direct[s].info.x};
        memcpy(o, values, sizeof values);
    }
}

/** True when out holds a finished result. The next pass starts unless one is still running. */
bool acTrace(const void *grid, int version, const Params *params, float *out) {
    if (!rayPipeline) return false;
    bool ready = false;
    if (pending) {
        if (pending.status < MTLCommandBufferStatusCompleted) return false;
        if (pending.status == MTLCommandBufferStatusCompleted) {
            reduce(out, static_cast<float>((pending.GPUEndTime - pending.GPUStartTime) * 1000));
            ready = true;
        }
        pending = nil;
    }
    if (version != gridVersion) {
        memcpy(gridBuffer.contents, grid, GRID_BYTES);
        gridVersion = version;
    }
    Params *p = static_cast<Params *>(paramBuffer.contents);
    *p = *params;
    p->rays = std::clamp<uint32_t>(p->rays, 1, MAX_RAYS);
    p->sources = std::min<uint32_t>(p->sources, MAX_SOURCES);

    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
    [encoder setBuffer:gridBuffer offset:0 atIndex:0];
    [encoder setBuffer:paramBuffer offset:0 atIndex:1];
    [encoder setComputePipelineState:rayPipeline];
    [encoder setBuffer:statBuffer offset:0 atIndex:2];
    [encoder setBuffer:connectionBuffer offset:0 atIndex:3];
    [encoder dispatchThreads:MTLSizeMake(p->rays, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
    if (p->sources > 0) {
        [encoder setComputePipelineState:directPipeline];
        [encoder setBuffer:directBuffer offset:0 atIndex:2];
        [encoder dispatchThreads:MTLSizeMake(p->sources, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    }
    [encoder endEncoding];
    [commands commit];
    pending = commands;
    return ready;
}

}  // namespace

extern "C" {

JNIEXPORT jstring JNICALL Java_dev_metalrt_AcousticNative_init(JNIEnv *env, jclass, jstring source) {
    @autoreleasepool {
        const char *chars = env->GetStringUTFChars(source, nullptr);
        const char *error = acInit([NSString stringWithUTF8String:chars]);
        env->ReleaseStringUTFChars(source, chars);
        return error ? env->NewStringUTF(error) : nullptr;
    }
}

JNIEXPORT jboolean JNICALL Java_dev_metalrt_AcousticNative_trace(JNIEnv *env, jclass, jobject grid, jint version,
        jobject params, jobject out) {
    @autoreleasepool {
        return acTrace(env->GetDirectBufferAddress(grid), version,
                static_cast<const Params *>(env->GetDirectBufferAddress(params)),
                static_cast<float *>(env->GetDirectBufferAddress(out)));
    }
}

}
