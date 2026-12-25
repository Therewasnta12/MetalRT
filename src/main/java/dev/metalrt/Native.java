package dev.metalrt;

import java.io.IOException;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;

final class Native {
    static native void setScene(ByteBuffer vertices, ByteBuffer quads, int quadCount, ByteBuffer sections, int sectionCount);

    static native void setEntities(ByteBuffer vertices, ByteBuffer before, int quadCount);

    static native boolean interpolate(long mrContext, long colorTexture);

    static native void restore(long mrContext, long colorTexture);

    static native float gpuMillis();

    static native float interpMillis();

    /** Per-pass GPU times since the last call; empty unless started with METALRT_PROFILE=1. */
    static native String profile();

    static native String render(long mrContext, long colorTexture, long depthTexture, ByteBuffer uniforms, int uniformBytes,
            ByteBuffer cine, int resolutionDivisor, int shadowMapSize, int denoisePasses, boolean denoiseReflections, boolean bloom,
            int antiAlias, boolean motion, String shaderSource);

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

    private static InputStream resource(String name) throws IOException {
        InputStream in = Native.class.getResourceAsStream(name);
        if (in == null) throw new IOException("missing from jar: " + name);
        return in;
    }
}
