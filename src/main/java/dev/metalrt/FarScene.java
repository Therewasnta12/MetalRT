package dev.metalrt;

import com.pebbles_boon.metalrender.render.far.FarKeys;
import com.pebbles_boon.metalrender.render.far.FarStateIds;
import com.pebbles_boon.metalrender.render.far.FarStore;
import com.pebbles_boon.metalrender.render.far.FarTerrainManager;
import com.pebbles_boon.metalrender.render.far.FarTileData;
import it.unimi.dsi.fastutil.longs.LongOpenHashSet;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Direction;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.world.level.block.state.BlockState;

import java.lang.reflect.Field;
import java.util.Arrays;
import java.util.HashMap;
import java.util.Map;

/**
 * Stand-in geometry for MetalRender's far terrain: one box top and its walls per stored column.
 * shortcut: only the highest span of a column, so caves and overhang undersides cast nothing far away.
 */
final class FarScene {
    static final int N = 32;
    private static final int NONE = Integer.MIN_VALUE;

    record Tile(long dataVersion, int near, SceneMesher.Mesh mesh) {}

    final Map<Long, Tile> tiles = new HashMap<>();

    static boolean available() {
        return FarTerrainManager.get().active();
    }

    /** Meshes new or changed live tiles for at most a few ms; true when the geometry changed. */
    boolean update(ClientLevel level, int cx, int cy, int cz, int nearRadius, int farBlocks, int[] versions) {
        LongOpenHashSet live;
        FarStore store;
        try {
            live = (LongOpenHashSet) field("live");
            store = (FarStore) field("store");
        } catch (ReflectiveOperationException e) {
            MetalRT.LOG.warn("MetalRender far terrain changed, no ray tracing for it", e);
            return false;
        }
        if (store == null) return false;
        boolean changed = tiles.keySet().removeIf(k -> !live.contains((long) k));
        long end = System.nanoTime() + 4_000_000;
        for (long key : live) {
            int size = FarKeys.size(FarKeys.level(key)), x = FarKeys.originX(key), z = FarKeys.originZ(key);
            double dx = Math.max(0, Math.max(x - (cx * 16), cx * 16 - x - size));
            double dz = Math.max(0, Math.max(z - (cz * 16), cz * 16 - z - size));
            if (dx * dx + dz * dz > (double) farBlocks * farBlocks) {
                changed |= tiles.remove(key) != null;
                continue;
            }
            FarTileData data = store.peek(key);
            if (data == null) continue;
            // tiles touching the block-exact area are cut again when the player changes chunk
            int reach = (nearRadius + 1) * 16;
            int near = dx <= reach && dz <= reach
                    ? signature(level, x, z, size, cx, cy, cz, nearRadius) : NONE;
            Tile old = tiles.get(key);
            if (old != null && old.dataVersion() == data.version && old.near() == near) continue;
            tiles.put(key, new Tile(data.version, near, mesh(level, data, cx, cy, cz, nearRadius, ++versions[0])));
            changed = true;
            if (System.nanoTime() > end) break;
        }
        return changed;
    }

    /** Changes only when the player changes section or a near chunk under this tile loads or unloads. */
    private static int signature(ClientLevel level, int x, int z, int size, int cx, int cy, int cz, int r) {
        int h = java.util.Objects.hash(cx, cy, cz);
        for (int i = Math.max(x >> 4, cx - r); i <= Math.min((x + size - 1) >> 4, cx + r); i++)
            for (int k = Math.max(z >> 4, cz - r); k <= Math.min((z + size - 1) >> 4, cz + r); k++)
                h = h * 31 + (level.getChunkSource().hasChunk(i, k) ? 1 : 0);
        return h;
    }

    private static Object field(String name) throws ReflectiveOperationException {
        Field f = FarTerrainManager.class.getDeclaredField(name);
        f.setAccessible(true);
        return f.get(FarTerrainManager.get());
    }

    private static SceneMesher.Mesh mesh(ClientLevel level, FarTileData data, int cx, int cy, int cz, int nearRadius, int version) {
        int lod = FarKeys.level(data.key), width = 1 << lod, unit = FarKeys.vunit(lod);
        int ox = FarKeys.originX(data.key), oz = FarKeys.originZ(data.key);
        float[] top = new float[N * N];
        int[] state = new int[N * N];
        Arrays.fill(top, NONE);
        for (int i = 0; i < N * N; i++) {
            int[] spans = data.column(i); // triples: span, block state id, tint
            if (spans == null) continue;
            for (int s = 0; s + 2 < spans.length; s += 3) {
                float t = (FarTileData.y0(spans[s]) + FarTileData.len(spans[s])) * unit;
                if (t > top[i]) {
                    top[i] = t;
                    state[i] = spans[s + 1];
                }
            }
        }
        int[] out = new int[N * N * SceneMesher.Mesh.STRIDE];
        int quads = 0;
        for (int z = 0; z < N; z++)
            for (int x = 0; x < N; x++) {
                int i = z * N + x;
                if (top[i] == NONE) continue;
                // columns the block-exact scene already covers
                int sx = ox + x * width >> 4, sz = oz + z * width >> 4, sy = level.getMinY() + (int) top[i] - 1 >> 4;
                if (Math.abs(sx - cx) <= nearRadius && Math.abs(sz - cz) <= nearRadius && Math.abs(sy - cy) <= nearRadius
                        && level.getChunkSource().hasChunk(sx, sz)) continue;
                boolean water = state[i] == FarStateIds.WATER;
                BlockState block = FarStateIds.state(state[i]);
                if (block == null) continue;
                String name = BuiltInRegistries.BLOCK.getKey(block.getBlock()).getPath();
                int light = block.getLightEmission();
                int color = Materials.color(name, block.getMapColor(level, BlockPos.ZERO).col, light);
                int props = Materials.props(name, water, light);
                if (water) props = SceneMesher.sloped(props, null);  // far water is level
                float y = top[i] - (water ? 0.11f : 0);
                for (Direction dir : Direction.values()) {
                    if (dir == Direction.DOWN || water && dir != Direction.UP) continue; // water is a surface, never a wall
                    float low = y;
                    if (dir != Direction.UP) {
                        int nx = x + dir.getStepX(), nz = z + dir.getStepZ();
                        // past the tile edge the neighbour is unknown: hang a short skirt
                        low = nx < 0 || nz < 0 || nx >= N || nz >= N || top[nz * N + nx] == NONE ? y - 24 : top[nz * N + nx];
                        if (low >= y) continue;
                    }
                    if ((quads + 1) * SceneMesher.Mesh.STRIDE > out.length) out = Arrays.copyOf(out, out.length * 2);
                    int at = quads * SceneMesher.Mesh.STRIDE;
                    SceneMesher.face(out, at, dir, x * width, low, z * width, (x + 1) * width, y, (z + 1) * width);
                    out[at + 12] = color;
                    out[at + 13] = props | (((water ? 1 : 0) | dir.ordinal() << 1) << 24);
                    quads++;
                }
            }
        return SceneMesher.Mesh.of(out, quads, new float[0], version);
    }
}
