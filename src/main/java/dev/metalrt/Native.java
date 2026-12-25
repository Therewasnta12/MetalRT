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
