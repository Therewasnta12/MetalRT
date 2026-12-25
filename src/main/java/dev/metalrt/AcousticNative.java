package dev.metalrt;

import java.nio.ByteBuffer;

/** acoustics.mm, in the same dylib as the renderer (loaded by Native.load). */
final class AcousticNative {
    /** null on success, else why the shader did not build. */
    static native String init(String shaderSource);

    /** Never blocks. True when results holds a finished pass; starts the next unless one is still running. */
    static native boolean trace(ByteBuffer grid, int gridVersion, ByteBuffer params, ByteBuffer results);
}
