package dev.metalrt;

import java.io.IOException;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;

final class Native {
    /** Vertices only for sections whose table row says where theirs start; the others keep what was sent before. */
    static native void setScene(ByteBuffer vertices, ByteBuffer quads, int quadCount, ByteBuffer sections, int sectionCount);

    static native void setLights(ByteBuffer lights, int count);

    /** Fluid impacts for the next frames; see struct Fluids in rt.metal. */
    static native void setFluids(ByteBuffer data, int bytes);

    static native void setEntities(ByteBuffer vertices, ByteBuffer before, int quadCount);

    static native boolean interpolate(long mrContext, long colorTexture);

    static native void restore(long mrContext, long colorTexture);

    /** Frees textures and ray tracing structures; false while the GPU still uses them, so ask again. */
    static native boolean release();

    /** Whole GPU utilisation in percent, -1 if unknown. */
    static native int gpuLoad();

    /** Memory footprint of the whole game process, as Activity Monitor shows it. */
    static native long memoryBytes();

    /** A pipeline for MetalRender's opaque terrain that also notes each pixel's vanilla light; 0 if it cannot be built. */
    static native long terrainPipeline(long colorTexture, String source);

    static native void bindRecord(long encoder, long colorTexture);

    static native float gpuMillis();

    static native float interpMillis();

    /** Per-pass GPU times since the last call; empty unless started with METALRT_PROFILE=1. */
    static native String profile();

    static final boolean PROFILE = System.getenv("METALRT_PROFILE") != null;

    private static native void sample(String name, double ms);

    /** Adds the CPU time since start (System.nanoTime) to the profile. */
    static void timed(String name, long start) {
        if (PROFILE) sample(name, (System.nanoTime() - start) / 1e6);
    }

    static native String render(long mrContext, long colorTexture, long depthTexture, ByteBuffer uniforms, int uniformBytes,
            ByteBuffer cine, int resolutionDivisor, int shadowMapSize, int denoisePasses, boolean denoiseReflections, boolean bloom,
            int antiAlias, boolean motion, String shaderSource, int sunDiv);

    /** Draws the sky into the world's picture before anything else is drawn. Null on success, else a message. */
    static native String paintSky(long mrContext, long colorTexture, ByteBuffer cine, int cloudDivisor, String shaderSource);

    /** How strong the graphics chip is: 0 basic, 1 medium, 2 strong. */
    static native int deviceTier();

    static void load() throws IOException {
        Path lib = Files.createTempFile("libmetalrt", ".dylib");
        lib.toFile().deleteOnExit();
        try (InputStream in = resource("/libmetalrt.dylib")) {
            Files.copy(in, lib, StandardCopyOption.REPLACE_EXISTING);
        }
        System.load(lib.toString());
    }

    static String shaderSource() throws IOException {
        // one program: the second file uses the first one's types and helpers
        try (InputStream rt = resource("/rt.metal"); InputStream cinematic = resource("/cinematic.metal")) {
            return new String(rt.readAllBytes(), StandardCharsets.UTF_8) + new String(cinematic.readAllBytes(), StandardCharsets.UTF_8);
        }
    }

    /** MetalRender's own terrain headers, then ours. */
    static String recordSource() throws IOException {
        StringBuilder source = new StringBuilder();
        for (String name : new String[] {"/native/shaders/terrain_decode.h", "/native/shaders/terrain_shade.h", "/record.metal"}) {
            try (InputStream in = resource(name)) {
                source.append(new String(in.readAllBytes(), StandardCharsets.UTF_8).replaceAll("(?m)^#include \"terrain_.*$", ""));
            }
        }
        return source.toString();
    }

    private static InputStream resource(String name) throws IOException {
        InputStream in = Native.class.getResourceAsStream(name);
        if (in == null) throw new IOException("missing from jar: " + name);
        return in;
    }
}
