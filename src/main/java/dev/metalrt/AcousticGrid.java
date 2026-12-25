package dev.metalrt;

import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.core.BlockPos;
import net.minecraft.core.SectionPos;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.chunk.LevelChunkSection;
import net.minecraft.world.phys.Vec3;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.Arrays;
import java.util.HashMap;
import java.util.IdentityHashMap;
import java.util.Map;

/**
 * Voxels around the listener, built on the client thread (the only one allowed to read the world) and published
 * as snapshots for the sound thread.
 * shortcut: block changes are found by rescanning (next to the listener under half a second, the far corners
 * about 7 s); hook block updates if that lag is heard.
 */
final class AcousticGrid {
    static final int X = 128, Y = 64, Z = 128;
    private static final int SX = X / 16, SY = Y / 16, SZ = Z / 16;

    record Snapshot(ByteBuffer voxels, int originX, int originY, int originZ, int version) {
        int material(int x, int y, int z) {
            if (x < 0 || y < 0 || z < 0 || x >= X || y >= Y || z >= Z) return 0;
            return voxels.getShort((x + X * (z + Z * y)) * 2) & 15;
        }
    }

    private final Map<Long, short[]> sections = new HashMap<>();
    // shortcut: shape is cached per state, so the few position-dependent shapes use the first one seen
    private final Map<BlockState, Short> states = new IdentityHashMap<>();
    // rotated, so the sound thread can still be reading the previous one
    private final ByteBuffer[] buffers = new ByteBuffer[4];
    private ClientLevel level;
    private int ox, oy, oz, cursor, ticks, version;
    private boolean dirty;
    volatile Snapshot snapshot;

    void tick(ClientLevel world, Vec3 listener) {
        if (world != level) {
            level = world;
            sections.clear();
            states.clear();
            snapshot = null;
        }
        if (world == null) return;
        ticks++;
        // recentre only after walking half a section past the middle, or a boundary would thrash
        int cx = (int) Math.floor(listener.x), cy = (int) Math.floor(listener.y), cz = (int) Math.floor(listener.z);
        if (Math.abs(cx - (ox * 16 + X / 2)) > 16 || Math.abs(cy - (oy * 16 + Y / 2)) > 12
                || Math.abs(cz - (oz * 16 + Z / 2)) > 16 || sections.isEmpty()) {
            ox = Math.floorDiv(cx - X / 2 + 8, 16);
            oy = Math.floorDiv(cy - Y / 2 + 8, 16);
            oz = Math.floorDiv(cz - Z / 2 + 8, 16);
            sections.keySet().removeIf(k -> SectionPos.x(k) < ox || SectionPos.x(k) >= ox + SX || SectionPos.y(k) < oy
                    || SectionPos.y(k) >= oy + SY || SectionPos.z(k) < oz || SectionPos.z(k) >= oz + SZ);
            dirty = true;
        }
        int lx = cx >> 4, ly = cy >> 4, lz = cz >> 4;
        if (ticks % 8 == 1) {
            for (int x = -1; x <= 1; x++)
                for (int y = -1; y <= 1; y++)
                    for (int z = -1; z <= 1; z++) scan(lx + x, ly + y, lz + z);
        }
        // unseen sections for up to 4 ms, then two old ones per tick
        long end = System.nanoTime() + 4_000_000;
        int old = 0;
        for (int i = 0; i < SX * SY * SZ && old < 2 && System.nanoTime() < end; i++) {
            cursor = (cursor + 1) % (SX * SY * SZ);
            int x = ox + cursor % SX, z = oz + cursor / SX % SZ, y = oy + cursor / (SX * SZ);
            if (sections.containsKey(SectionPos.asLong(x, y, z))) old++;
            scan(x, y, z);
        }
        if (dirty) publish();
    }

    private void scan(int sx, int sy, int sz) {
        if (sx < ox || sx >= ox + SX || sy < oy || sy >= oy + SY || sz < oz || sz >= oz + SZ) return;
        if (sy < level.getMinSectionY() || sy > level.getMaxSectionY() || !level.getChunkSource().hasChunk(sx, sz)) return;
        LevelChunkSection section = level.getChunk(sx, sz).getSection(level.getSectionIndexFromSectionY(sy));
        short[] voxels = new short[4096];
        if (!section.hasOnlyAir()) {
            var pos = new BlockPos.MutableBlockPos();
            for (int i = 0; i < 4096; i++) {
                BlockState state = section.getBlockState(i & 15, i >> 8, i >> 4 & 15);
                if (state.isAir()) continue;
                pos.set((sx << 4) + (i & 15), (sy << 4) + (i >> 8), (sz << 4) + (i >> 4 & 15));
                voxels[i] = states.computeIfAbsent(state, s -> AcousticMaterials.voxel(s, level, pos));
            }
        }
        short[] previous = sections.put(SectionPos.asLong(sx, sy, sz), voxels);
        if (previous == null || !Arrays.equals(previous, voxels)) dirty = true;
    }

    private void publish() {
        dirty = false;
        version++;
        ByteBuffer out = buffers[version & 3];
        if (out == null) out = buffers[version & 3] = ByteBuffer.allocateDirect(X * Y * Z * 2).order(ByteOrder.nativeOrder());
        var shorts = out.asShortBuffer();
        short[] air = new short[4096];
        for (int sx = 0; sx < SX; sx++)
            for (int sy = 0; sy < SY; sy++)
                for (int sz = 0; sz < SZ; sz++) {
                    short[] s = sections.getOrDefault(SectionPos.asLong(ox + sx, oy + sy, oz + sz), air);
                    for (int y = 0; y < 16; y++)
                        for (int z = 0; z < 16; z++)
                            shorts.put(sx * 16 + X * (sz * 16 + z + Z * (sy * 16 + y)), s, y << 8 | z << 4, 16);
                }
        snapshot = new Snapshot(out, ox << 4, oy << 4, oz << 4, version);
    }
}
