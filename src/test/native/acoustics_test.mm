// Builds small scenes in the voxel grid and checks what the acoustic kernel says about them. ./gradlew testAcoustics
#include "../../main/native/acoustics.mm"
#include <cmath>
#include <cstdio>
#include <unistd.h>
#include <vector>

#define CHECK(c) do { if (!(c)) { printf("FAILED line %d: %s\n", __LINE__, #c); failures++; } } while (0)

namespace {

// ids match AcousticMaterials.java
enum { AIR, STONE, DEEPSLATE, DIRT, WOOD, WOOL, GLASS, METAL, LEAVES, WATER_, ICE, SAND, CONCRETE };

std::vector<uint16_t> grid(128 * 64 * 128);
int version = 0, failures = 0;
Params params;
float out[HEADER + MAX_SOURCES * PER_SOURCE];

uint16_t cell(int material) { return material == AIR ? 0 : static_cast<uint16_t>(material | 0xFFF0); }

void set(int x, int y, int z, uint16_t v) { grid[x + 128 * (z + 128 * y)] = v; }

void fill(int x0, int y0, int z0, int x1, int y1, int z1, int material) {
    for (int y = y0; y <= y1; y++)
        for (int z = z0; z <= z1; z++)
            for (int x = x0; x <= x1; x++) set(x, y, z, cell(material));
    version++;
}

void clear() { fill(0, 0, 0, 127, 63, 127, AIR); }

/** Shell of the material around an inner air space centred on the listener. */
void room(int half, int height, int material) {
    clear();
    fill(64 - half - 1, 19, 64 - half - 1, 64 + half + 1, 20 + height, 64 + half + 1, material);
    fill(64 - half, 20, 64 - half, 64 + half, 19 + height, 64 + half, AIR);
}

void listen(float x, float y, float z) { params.listener = {x, y, z, 0}; }

void sources(std::initializer_list<Float4> list) {
    params.sources = 0;
    for (Float4 s : list) params.source[params.sources++] = s;
}

void run() {
    // the first pass may collect the previous scene's result; the second is certainly this one
    for (int pass = 0; pass < 2; pass++)
        while (!acTrace(grid.data(), version, &params, out)) usleep(200);
}

const float *source(int i) { return out + HEADER + i * PER_SOURCE; }

float rt60() { return 0.04025f * out[0] / -std::log(1 - std::min(out[3] + 0.06f, 0.99f)); }

float send(int i) { return source(i)[5] + source(i)[9]; }

void material(int id, float low, float mid, float high, float scatter, float lossLow, float lossMid, float lossHigh) {
    params.material[id] = {{low, mid, high, scatter}, {1 - low, 1 - mid, 1 - high, 0}, {lossLow, lossMid, lossHigh, 0}};
}

}  // namespace

int main(int argc, char **argv) {
    @autoreleasepool {
        NSString *shader = [NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:nil];
        const char *error = acInit(shader);
        if (error) { fprintf(stderr, "%s\n", error); return 1; }
        params.rays = 512;
        params.bounces = params.connectBounces = 8;
        material(STONE, .02f, .03f, .05f, .35f, 18, 28, 38);
        material(WOOD, .15f, .10f, .08f, .25f, 8, 14, 20);
        material(WOOL, .25f, .65f, .75f, .6f, 6, 14, 24);
        material(WATER_, .01f, .01f, .02f, .05f, 20, 28, 36);

        room(2, 4, STONE);
        listen(63.5f, 21.6f, 63.5f);
        sources({{65.5f, 21.5f, 65.5f}});
        run();
        float smallTime = rt60(), smallSend = send(0);
        printf("small stone room  rt60 %.2f s  send %.3f\n", smallTime, smallSend);
        CHECK(out[1] < 0.01f);
        CHECK(source(0)[1] > 0.99f);

        float previous = 0;
        for (int bounces : {2, 8, 16}) {
            params.bounces = params.connectBounces = bounces;
            run();
            printf("%2d bounces        send %.3f\n", bounces, send(0));
            CHECK(send(0) > previous);
            previous = send(0);
        }
        params.bounces = params.connectBounces = 8;

        room(20, 16, STONE);
        run();
        float caveTime = rt60();
        printf("large cave        rt60 %.2f s\n", caveTime);
        CHECK(caveTime > smallTime * 2);

        room(2, 4, WOOL);
        run();
        printf("wool room         rt60 %.2f s  send %.3f\n", rt60(), send(0));
        CHECK(rt60() < smallTime * 0.4f);
        CHECK(send(0) < smallSend * 0.3f);

        room(2, 4, WOOD);
        run();
        printf("wood room         rt60 %.2f s\n", rt60());
        CHECK(rt60() < smallTime && rt60() > 0.2f);

        clear();
        fill(0, 0, 0, 127, 19, 127, STONE);
        run();
        printf("open field        rt60 %.2f s  openness %.2f  send %.3f\n", rt60(), out[1], send(0));
        CHECK(out[1] > 0.45f && rt60() < 0.3f);
        CHECK(send(0) < smallSend * 0.3f);

        // one wall, two walls, and a wall with the source hidden past its edge
        clear();
        listen(60.5f, 21.5f, 64.5f);
        sources({{68.5f, 21.5f, 64.5f}});
        fill(64, 0, 0, 64, 63, 127, STONE);
        run();
        float one = source(0)[1], oneHigh = source(0)[2], oneLow = source(0)[0];
        printf("one stone wall    low %.4f mid %.4f high %.4f\n", oneLow, one, oneHigh);
        CHECK(one < 0.1f && oneLow > one && one > oneHigh);
        fill(66, 0, 0, 66, 63, 127, STONE);
        run();
        printf("two stone walls   mid %.5f\n", source(0)[1]);
        CHECK(source(0)[1] < one * 0.2f);

        clear();
        fill(64, 0, 0, 64, 40, 64, STONE);  // wall ending level with the listener
        run();
        printf("around a corner   low %.3f mid %.3f high %.3f diffracted %.0f\n", source(0)[0], source(0)[1],
                source(0)[2], source(0)[11]);
        CHECK(source(0)[1] > one * 2 && source(0)[1] < 0.9f);
        CHECK(source(0)[0] > source(0)[2]);

        // a door: full across the way it faces, thin in the others
        clear();
        fill(64, 0, 0, 64, 63, 127, STONE);
        fill(64, 21, 64, 64, 21, 64, AIR);
        run();
        float doorOpen = source(0)[1];
        set(64, 21, 64, static_cast<uint16_t>(WOOD | (15 << 4) | (3 << 8) | (3 << 12)));
        version++;
        run();
        printf("door              open %.3f closed %.3f\n", doorOpen, source(0)[1]);
        CHECK(source(0)[1] < doorOpen * 0.6f);

        clear();
        fill(0, 0, 0, 127, 25, 127, WATER_);
        fill(0, 0, 0, 127, 15, 127, STONE);
        listen(60.5f, 30.5f, 64.5f);
        sources({{64.5f, 22.5f, 64.5f}, {64.5f, 30.5f, 64.5f}});
        run();
        printf("through water     mid %.3f, in air %.3f\n", source(0)[1], source(1)[1]);
        CHECK(source(0)[1] < 0.3f && source(1)[1] > 0.99f);

        // the most the game asks for: 64 sources, all hidden, in a big room
        room(30, 20, STONE);
        fill(64, 20, 40, 64, 39, 88, STONE);
        listen(50.5f, 24.5f, 64.5f);
        params.sources = MAX_SOURCES;
        for (int i = 0; i < MAX_SOURCES; i++)
            params.source[i] = {70.5f + i % 8, 21.5f + i / 16, 50.5f + i % 29, 0};
        run();
        printf("64 hidden sources, 512 rays, 8 bounces: %.1f ms GPU\n", out[6]);
        params.sources = 32;
        run();
        printf("32 hidden sources, 256 rays, 8 bounces: ");
        params.rays = 256;
        run();
        printf("%.1f ms GPU\n", out[6]);
        CHECK(out[6] < 50);
        printf(failures ? "acoustics: %d checks failed\n" : "acoustics: all scenes passed\n", failures);
    }
    return failures != 0;
}
