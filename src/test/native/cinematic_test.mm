// Renders the sky at several times of day and checks what must hold for each. ./gradlew testCinematic
#include <CoreGraphics/CoreGraphics.h>
#include <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#include <cmath>
#include <cstdio>
#include <vector>

#define CHECK(c) do { if (!(c)) { printf("FAILED line %d, %s: %s\n", __LINE__, shot.name, #c); failures++; } } while (0)

namespace {

const int W = 480, H = 270, COLUMNS = 3;

struct Cine {  // mirrors rt.metal
    float inv[16], prev[16], cam[4], moved[4], sun[4], moon[4], light[4], sky[4], cloud[4], quality[4], wind[4], weather[4],
        night[4], fog[4], haze[4], lens[4], film[4], grade[4],
        surf[4], fall[4], rainAt[4], snowAt[4], gust[4], bolt[4], air[4];
    uint32_t kinds[16];
};

struct Shot {
    const char *name;
    float sunDegrees;  // above the horizon
    float pitch, yaw;  // of the camera; yaw 0 looks at the sun's side
    float rain;
    bool clouds;
    float altitude;
};

id<MTLDevice> device;
NSMutableDictionary<NSString *, id<MTLComputePipelineState>> *pipes;

id<MTLTexture> texture(MTLPixelFormat f, int w, int h, int d = 1, bool shared = false) {
    MTLTextureDescriptor *t = [MTLTextureDescriptor new];
    t.textureType = d > 1 ? MTLTextureType3D : MTLTextureType2D;
    t.pixelFormat = f;
    t.width = w;
    t.height = h;
    t.depth = d;
    t.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    t.storageMode = shared ? MTLStorageModeShared : MTLStorageModePrivate;
    return [device newTextureWithDescriptor:t];
}

void run(id<MTLComputeCommandEncoder> enc, NSString *name, id<MTLTexture> size, NSArray<id<MTLTexture>> *textures, const Cine &k) {
    [enc setComputePipelineState:pipes[name]];
    for (NSUInteger i = 0; i < textures.count; i++) [enc setTexture:textures[i] atIndex:i];
    [enc setBytes:&k length:sizeof(k) atIndex:8];
    [enc dispatchThreads:MTLSizeMake(size.width, size.height, size.depth) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
}

Cine cine(const Shot &s, int frame) {
    Cine k = {};
    float p = s.pitch * M_PI / 180, y = s.yaw * M_PI / 180, wide = 0.75f * W / H, tall = 0.75f;
    // the camera looks along f; ndc * 0.5 depth goes straight to a direction
    float f[3] = {-cosf(p) * cosf(y), sinf(p), cosf(p) * sinf(y)}, r[3] = {-sinf(y), 0, -cosf(y)};
    float u[3] = {r[1] * f[2] - r[2] * f[1], r[2] * f[0] - r[0] * f[2], r[0] * f[1] - r[1] * f[0]};
    for (int i = 0; i < 3; i++) {
        k.inv[i] = r[i] * wide;
        k.inv[4 + i] = -u[i] * tall;
        k.inv[12 + i] = f[i];
    }
    k.inv[15] = 1;
    k.cam[1] = s.altitude;
    k.cam[3] = frame;
    k.moved[3] = 1;
    float a = s.sunDegrees * M_PI / 180;
    k.sun[0] = -cosf(a), k.sun[1] = sinf(a) * 0.985f, k.sun[2] = sinf(a) * 0.17f, k.sun[3] = 1;
    for (int i = 0; i < 3; i++) k.moon[i] = -k.sun[i];
    k.moon[3] = 1;
    for (int i = 0; i < 3; i++) k.light[i] = k.sun[1] > 0 ? k.sun[i] : k.moon[i];
    k.light[3] = 1;
    k.sky[0] = 1, k.sky[1] = 1.2f + 3 * s.rain, k.sky[2] = 1, k.sky[3] = 1;
    k.cloud[0] = s.clouds, k.cloud[1] = 0.45f + 0.5f * s.rain, k.cloud[2] = 210, k.cloud[3] = 150;
    k.quality[0] = 48, k.quality[1] = 5, k.quality[2] = 1;
    k.weather[0] = s.rain;
    k.night[0] = fminf(fmaxf((-0.05f - k.sun[1]) / 0.2f, 0), 1), k.night[1] = 1, k.night[3] = 1;
    return k;
}

}  // namespace

int main(int argc, char **argv) {
    @autoreleasepool {
        int failures = 0;
        device = MTLCreateSystemDefaultDevice();
        NSError *err = nil;
        NSString *source = @"";
        for (int i = 1; i < 3; i++) source = [source stringByAppendingString:[NSString stringWithContentsOfFile:@(argv[i]) encoding:NSUTF8StringEncoding error:&err] ?: @""];
        MTLCompileOptions *options = [MTLCompileOptions new];
        options.languageVersion = (MTLLanguageVersion)((4 << 16) | 1);
        id<MTLLibrary> library = [device newLibraryWithSource:source options:options error:&err];
        if (!library) return printf("%s\n", err.localizedDescription.UTF8String), 1;
        pipes = [NSMutableDictionary new];
        for (NSString *n in @[ @"cloudNoiseKernel", @"weatherKernel", @"transmittanceKernel", @"scatterKernel", @"skyViewKernel",
                               @"skyMapKernel", @"cloudKernel", @"cloudShadowKernel", @"skyKernel" ])
            if (!(pipes[n] = [device newComputePipelineStateWithFunction:[library newFunctionWithName:n] error:&err]))
                return printf("%s\n", err.localizedDescription.UTF8String), 1;
        id<MTLCommandQueue> queue = [device newCommandQueue];

        Shot shots[] = {{"noon", 70, 20, 0, 0, true, 80},      {"afternoon", 25, 15, 40, 0, true, 80}, {"golden", 7, 12, 0, 0, true, 80},
                        {"sunset", 1, 10, 0, 0, true, 80},     {"sunset clear", 1, 10, 0, 0, false, 80}, {"sunset away", 1, 12, 180, 0, true, 80},
                        {"dusk", -4, 10, 0, 0, true, 80},      {"twilight", -9, 12, 0, 0, true, 80},   {"night", -50, 20, 180, 0, true, 80},
                        {"night clear", -60, 60, 180, 0, false, 80}, {"rain", 50, 15, 0, 1, true, 80}, {"above", 20, -12, 20, 0, true, 480}};
        const int count = sizeof(shots) / sizeof(*shots), rows = (count + COLUMNS - 1) / COLUMNS;
        std::vector<uint8_t> sheet(W * COLUMNS * H * rows * 4);
        id<MTLTexture> noise = texture(MTLPixelFormatRG8Unorm, 128, 128, 128), weather = texture(MTLPixelFormatRG8Unorm, 512, 512);
        id<MTLTexture> plain = texture(MTLPixelFormatRGBA8Unorm, 1, 1), depth = texture(MTLPixelFormatDepth32Float, 1, 1);
        float light[count][3], corner[count][3];
        for (int n = 0; n < count; n++) {
            const Shot &shot = shots[n];
            id<MTLTexture> trans = texture(MTLPixelFormatRGBA16Float, 256, 64), multi = texture(MTLPixelFormatRGBA16Float, 32, 32);
            id<MTLTexture> view = texture(MTLPixelFormatRGBA16Float, 256, 128), map = texture(MTLPixelFormatRGBA16Float, 256, 128);
            id<MTLTexture> cloud = texture(MTLPixelFormatRGBA16Float, W, H, 1, true), dist = texture(MTLPixelFormatR16Float, W, H);
            id<MTLTexture> out = texture(MTLPixelFormatRGBA8Unorm, W, H, 1, true), shade = texture(MTLPixelFormatR8Unorm, 256, 256, 1, true);
            Cine k = cine(shot, n);
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
            if (n == 0) {
                run(enc, @"cloudNoiseKernel", noise, @[ noise ], k);
                run(enc, @"weatherKernel", weather, @[ weather ], k);
            }
            run(enc, @"transmittanceKernel", trans, @[ trans ], k);
            run(enc, @"scatterKernel", multi, @[ multi, trans ], k);
            run(enc, @"skyViewKernel", view, @[ view, trans, multi ], k);
            run(enc, @"skyMapKernel", map, @[ map, noise, weather, trans, view ], k);
            run(enc, @"cloudShadowKernel", shade, @[ shade, noise, weather, plain ], k);
            if (shot.clouds) run(enc, @"cloudKernel", cloud, @[ cloud, dist, cloud, dist, noise, weather, trans, view, depth ], k);
            run(enc, @"skyKernel", out, @[ out, view, trans, cloud, map, noise ], k);
            [enc endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            if (cb.error) return printf("%s: %s\n", shot.name, cb.error.localizedDescription.UTF8String), 1;

            std::vector<uint8_t> px(W * H * 4);
            [out getBytes:px.data() bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
            std::vector<__fp16> cl(W * H * 4);
            [cloud getBytes:cl.data() bytesPerRow:W * 8 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
            double sum[3] = {}, low[3] = {}, covered = 0;
            bool finite = true;
            for (int i = 0; i < W * H; i++) {
                for (int c = 0; c < 3; c++) sum[c] += px[i * 4 + c];
                for (int c = 0; c < 4; c++) finite &= std::isfinite((float)cl[i * 4 + c]);
                covered += 1 - (float)cl[i * 4 + 3];
            }
            for (int i = 0; i < W * 30; i++)  // the 30 rows above the middle of the picture's lower third: near the horizon
                for (int c = 0; c < 3; c++) low[c] += px[(W * (H - 80) + i) * 4 + c];
            for (int c = 0; c < 3; c++) light[n][c] = sum[c] / (W * H), corner[n][c] = low[c] / (W * 30);
            covered /= W * H;
            printf("%-13s sky %3.0f %3.0f %3.0f  horizon %3.0f %3.0f %3.0f  cloud %2.0f%%  %.2f ms\n", shot.name, light[n][0], light[n][1],
                   light[n][2], corner[n][0], corner[n][1], corner[n][2], covered * 100, (cb.GPUEndTime - cb.GPUStartTime) * 1000);
            CHECK(finite);
            if (shot.clouds) CHECK(covered > 0.02 && covered <= 1);
            for (int y = 0; y < H; y++)
                memcpy(&sheet[((n / COLUMNS * H + y) * COLUMNS + n % COLUMNS) * W * 4], &px[y * W * 4], W * 4);
        }
        Shot shot = {"all"};
        CHECK(light[0][2] > light[0][0] * 1.1f);                   // noon is blue
        CHECK(corner[4][0] > corner[4][2] * 1.2f);                 // towards the setting sun the horizon is warm
        CHECK(light[9][1] < 55 && light[9][2] > 4);                // night is dark, but not black
        CHECK(fabsf(light[10][2] - light[10][0]) < 30);            // rain is grey
        CHECK(light[10][1] < light[0][1]);

        if (argc > 3) {
            CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            CGContextRef ctx = CGBitmapContextCreate(sheet.data(), W * COLUMNS, H * rows, 8, W * COLUMNS * 4, space, (uint32_t)kCGImageAlphaNoneSkipLast);
            CGImageRef image = CGBitmapContextCreateImage(ctx);
            CGImageDestinationRef file = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:@(argv[3])], CFSTR("public.png"), 1, nil);
            CGImageDestinationAddImage(file, image, nil);
            if (!CGImageDestinationFinalize(file)) printf("could not write %s\n", argv[3]);
        }
        printf(failures ? "%d failed\n" : "all passed\n", failures);
        return failures != 0;
    }
}
