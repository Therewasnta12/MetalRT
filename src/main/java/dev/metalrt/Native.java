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
            int resolutionDivisor, int shadowMapSize, int denoisePasses, boolean bloom,
            int antiAlias, boolean motion, String shaderSource);

    static void load() throws IOException {
        Path lib = Files.createTempFile("libmetalrt", ".dylib");
        lib.toFile().deleteOnExit();
        try (InputStream in = resource("/libmetalrt.dylib")) {
            Files.copy(in, lib, StandardCopyOption.REPLACE_EXISTING);
        }
        System.load(lib.toString());
    }

    static String shaderSource() throws IOException {
        try (InputStream in = resource("/rt.metal")) {
            return new String(in.readAllBytes(), StandardCharsets.UTF_8);
        }
    }

    private static InputStream resource(String name) throws IOException {
        InputStream in = Native.class.getResourceAsStream(name);
        if (in == null) throw new IOException("missing from jar: " + name);
        return in;
    }
}
