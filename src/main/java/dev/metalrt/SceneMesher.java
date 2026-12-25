package dev.metalrt;

import com.pebbles_boon.metalrender.render.far.FarKeys;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Direction;
import net.minecraft.core.SectionPos;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.world.level.block.LeavesBlock;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.chunk.LevelChunkSection;
import net.minecraft.world.level.material.FluidState;
import net.minecraft.world.phys.AABB;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Comparator;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * Turns nearby blocks into quads for the acceleration structure. Full cubes, leaves, water and small glowing
 * blocks only.
 * shortcut: block changes are picked up by rescanning (near: under 1 s, far: a few seconds); hook block
 * updates if that lag shows.
 */
final class SceneMesher {
    private static final int BUDGET = 8; // already-seen sections rechecked per tick
    private static final long FIRST_PASS_NANOS = 6_000_000; // per tick while there are sections never meshed
    private static final int UPLOAD_EVERY = 5; // ticks
    private static final int FAR_UPLOAD_EVERY = 60; // far tiles trickle in, and every upload resends everything
    private static final int MAX_QUADS = 3_000_000; // about 500 MB with the acceleration structures
    // shortcut: every upload resends all quads, so big scenes upload less often; send changed sections only if it stutters

    /** Per quad: 12 position floats (block coords within the section) and 2 data ints, split for bulk copies. */
    record Mesh(int[] positions, int[] data, int quads, int version) {
        static final int STRIDE = 14; // while building, both sit interleaved

        static Mesh of(int[] interleaved, int quads, int version) {
            int[] positions = new int[quads * 12], data = new int[quads * 2];
            for (int q = 0; q < quads; q++) {
                System.arraycopy(interleaved, q * STRIDE, positions, q * 12, 12);
                System.arraycopy(interleaved, q * STRIDE + 12, data, q * 2, 2);
            }
            return new Mesh(positions, data, quads, version);
        }
    }

    private final Map<Long, Mesh> meshes = new HashMap<>();
    private final ArrayDeque<int[]> queue = new ArrayDeque<>();
    private ClientLevel level;
    private int radius, ticks;
    private boolean dirty, farDirty, pack;
    private final int[] versions = new int[1];
    private final FarScene far = new FarScene();
    private int unseen; // sections at the head of the queue that were never meshed
    private long centre = Long.MIN_VALUE;
    int originX, originY, originZ;
    boolean hasScene;
    float reach; // blocks that are really covered
    private int uploaded;
    int sections; // in the last upload
    private long[] offsets = new long[0]; // every section in range, nearest first

    private ByteBuffer vertices = direct(1), data = direct(1), table = direct(1);

    private static ByteBuffer direct(int bytes) {
        return ByteBuffer.allocateDirect(bytes).order(ByteOrder.nativeOrder());
    }

    void tick(ClientLevel world, BlockPos player) {
        if (world != level || radius != wantedRadius() || pack != Config.on("pbrPack")) {
            pack = Config.on("pbrPack");  // materials are baked into the meshes
            level = world;
            radius = wantedRadius();
            offsets = offsets(radius);
            meshes.clear();
            far.tiles.clear();
            queue.clear();
            centre = Long.MIN_VALUE;
            hasScene = false;
            dirty = false;
            Native.setScene(vertices, data, 0, table, 0);
        }
        if (world == null) return;
        ticks++;
        int cx = player.getX() >> 4, cy = player.getY() >> 4, cz = player.getZ() >> 4;
        long here = SectionPos.asLong(cx, cy, cz);
        if (here != centre) {
            centre = here;
            queue.clear();
            meshes.keySet().removeIf(k -> Math.abs(SectionPos.x(k) - cx) > radius
                    || Math.abs(SectionPos.z(k) - cz) > radius || Math.abs(SectionPos.y(k) - cy) > radius);
            dirty = true;
        }
        if (queue.isEmpty()) refill(cx, cy, cz);
        if (ticks % 8 == 0) {
            for (int x = -1; x <= 1; x++)
                for (int y = -1; y <= 1; y++)
                    for (int z = -1; z <= 1; z++) scan(cx + x, cy + y, cz + z);
        }
        long end = System.nanoTime() + FIRST_PASS_NANOS;
        for (int i = 0, meshed = 0; i < 2048 && !queue.isEmpty(); i++) {
            if (unseen > 0 ? System.nanoTime() > end : meshed >= BUDGET) break;
            int[] s = queue.poll();
            unseen--;
            if (scan(s[0], s[1], s[2])) meshed++;
        }
        if (farBlocks() > 0) {
            if (far.update(world, cx, cy, cz, radius, farBlocks(), versions)) farDirty = true;
        } else if (!far.tiles.isEmpty()) {
            far.tiles.clear();
            dirty = true;
        }
        // the first geometry goes up at once; big scenes then resend less often
        if (dirty && ticks % Math.max(hasScene ? UPLOAD_EVERY : 1, uploaded / 100_000) == 0
                || farDirty && ticks % FAR_UPLOAD_EVERY == 0) upload(cx, cy, cz);
    }

    /** Only loaded chunks can be meshed, so the render distance bounds the setting. */
    private static int wantedRadius() {
        return Math.min(Config.get("distance"), net.minecraft.client.Minecraft.getInstance().options.getEffectiveRenderDistance());
    }

    private static long[] offsets(int r) {
        List<int[]> all = new ArrayList<>();
        for (int x = -r; x <= r; x++)
            for (int z = -r; z <= r; z++)
                for (int y = -Math.min(r, 24); y <= Math.min(r, 24); y++) all.add(new int[] { x, y, z });
        all.sort(Comparator.comparingInt(s -> sq(s[0]) + sq(s[1]) + sq(s[2])));
        return all.stream().mapToLong(s -> SectionPos.asLong(s[0], s[1], s[2])).toArray();
    }

    private void refill(int cx, int cy, int cz) {
        List<int[]> seen = new ArrayList<>();
        for (long o : offsets) {
            int sx = cx + SectionPos.x(o), sy = cy + SectionPos.y(o), sz = cz + SectionPos.z(o);
            if (sy < level.getMinSectionY() || sy > level.getMaxSectionY()) continue;
            // unseen sections first
            (meshes.containsKey(SectionPos.asLong(sx, sy, sz)) ? seen : queue).add(new int[] { sx, sy, sz });
        }
        unseen = queue.size();
        queue.addAll(seen);
    }

    private static int farBlocks() {
        return Config.get("farRt") == 1 && FarScene.available() ? Config.get("farDistance") * 16 : 0;
    }

    int quads() {
        return uploaded;
    }

    private static int sq(int v) {
        return v * v;
    }

    private boolean scan(int sx, int sy, int sz) {
        if (sy < level.getMinSectionY() || sy > level.getMaxSectionY() || !level.getChunkSource().hasChunk(sx, sz)) return false;
        LevelChunkSection section = level.getChunk(sx, sz).getSection(level.getSectionIndexFromSectionY(sy));
        Mesh mesh = section.hasOnlyAir() ? Mesh.of(new int[0], 0, 0) : mesh(section, sx << 4, sy << 4, sz << 4);
        long key = SectionPos.asLong(sx, sy, sz);
        Mesh old = meshes.get(key);
        boolean real = !section.hasOnlyAir();
        if (old != null && Arrays.equals(old.positions(), mesh.positions()) && Arrays.equals(old.data(), mesh.data()))
            return real;
        meshes.put(key, mesh);
        if (old != null || mesh.quads() > 0) dirty = true;
        return real;
    }

    private Mesh mesh(LevelChunkSection section, int bx, int by, int bz) {
        int[] out = new int[256];
        int quads = 0;
        BlockPos.MutableBlockPos pos = new BlockPos.MutableBlockPos();
        BlockPos.MutableBlockPos next = new BlockPos.MutableBlockPos();
        for (int y = 0; y < 16; y++)
            for (int z = 0; z < 16; z++)
                for (int x = 0; x < 16; x++) {
                    BlockState state = section.getBlockState(x, y, z);
                    if (state.isAir()) continue;
                    FluidState fluid = state.getFluidState();
                    pos.set(bx + x, by + y, bz + z);
                    String name = BuiltInRegistries.BLOCK.getKey(state.getBlock()).getPath();
                    int light = state.getLightEmission();
                    // glass is meshed for reflections only: every other ray passes through it
                    boolean glass = name.contains("glass");
                    // see-through ice: packed and blue ice are solid and need no flag
                    boolean ice = name.equals("ice") || name.equals("frosted_ice");
                    boolean cube = state.isSolidRender() || state.getBlock() instanceof LeavesBlock || ice || (glass && !name.contains("pane"));
                    boolean open = !cube && state.getCollisionShape(level, pos).isEmpty();
                    boolean liquid = open && !fluid.isEmpty();
                    boolean water = liquid && light == 0;
                    // shaped blocks (slabs, stairs, fences, doors, panes...) use their outline
                    List<AABB> boxes = cube || liquid ? List.of()
                            : !open ? state.getShape(level, pos).toAabbs()
                            : light > 0 ? List.of(new AABB(0.35, 0.35, 0.35, 0.65, 0.65, 0.65)) : List.of();
                    if (!cube && !liquid && boxes.isEmpty()) continue;
                    int color = Materials.color(name, state.getMapColor(level, pos).col, light);
                    int props = Materials.props(name, water, light);
                    int count = cube || liquid ? 1 : boxes.size();
                    for (int box = 0; box < count; box++)
                        for (Direction dir : Direction.values()) {
                            float x0 = 0, y0 = 0, z0 = 0, x1 = 1, y1 = 1, z1 = 1;
                            if (cube || liquid) {
                                next.setWithOffset(pos, dir);
                                // an unloaded neighbour reads as air and would wall off the sea at the edge of the world
                                if (liquid && !level.getChunkSource().hasChunk(next.getX() >> 4, next.getZ() >> 4)) continue;
                                BlockState other = level.getBlockState(next);
                                if (other.isSolidRender() || (liquid && !other.getFluidState().isEmpty())
                                        || (cube && other.getBlock() == state.getBlock())) continue;
                                next.setWithOffset(pos, Direction.UP);
                                if (liquid && !level.getBlockState(next).getFluidState().getType().isSame(fluid.getType()))
                                    y1 = fluid.getOwnHeight();
                            } else {
                                AABB b = boxes.get(box);
                                x0 = (float) b.minX;
                                y0 = (float) b.minY;
                                z0 = (float) b.minZ;
                                x1 = (float) b.maxX;
                                y1 = (float) b.maxY;
                                z1 = (float) b.maxZ;
                            }
                            if ((quads + 1) * Mesh.STRIDE > out.length) out = Arrays.copyOf(out, out.length * 2);
                            face(out, quads * Mesh.STRIDE, dir, x + x0, y + y0, z + z0, x + x1, y + y1, z + z1);
                            out[quads * Mesh.STRIDE + 12] = color;
                            out[quads * Mesh.STRIDE + 13] = props | (((water ? 1 : 0) | dir.ordinal() << 1 | (state.getBlock() instanceof LeavesBlock ? 16 : 0) | (glass ? 32 : 0) | (ice ? 64 : 0)) << 24);
                            quads++;
                        }
                }
        return Mesh.of(out, quads, ++versions[0]);
    }

    /** Four corners of one box face; Direction order matches FACE_N in rt.metal. */
    static void face(int[] out, int at, Direction dir, float x0, float y0, float z0, float x1, float y1, float z1) {
        float[][] c = switch (dir) {
            case DOWN -> new float[][] { { x0, y0, z0 }, { x1, y0, z0 }, { x1, y0, z1 }, { x0, y0, z1 } };
            case UP -> new float[][] { { x0, y1, z0 }, { x0, y1, z1 }, { x1, y1, z1 }, { x1, y1, z0 } };
            case NORTH -> new float[][] { { x0, y0, z0 }, { x0, y1, z0 }, { x1, y1, z0 }, { x1, y0, z0 } };
            case SOUTH -> new float[][] { { x0, y0, z1 }, { x1, y0, z1 }, { x1, y1, z1 }, { x0, y1, z1 } };
            case WEST -> new float[][] { { x0, y0, z0 }, { x0, y0, z1 }, { x0, y1, z1 }, { x0, y1, z0 } };
            case EAST -> new float[][] { { x1, y0, z0 }, { x1, y1, z0 }, { x1, y1, z1 }, { x1, y0, z1 } };
        };
        for (int i = 0; i < 4; i++)
            for (int j = 0; j < 3; j++) out[at + i * 3 + j] = Float.floatToRawIntBits(c[i][j]);
    }

    private void upload(int cx, int cy, int cz) {
        dirty = farDirty = false;
        List<Map.Entry<Long, Mesh>> sorted = new ArrayList<>(); // most sections are empty: leave them out of the sort
        for (var e : meshes.entrySet()) if (e.getValue().quads() > 0) sorted.add(e);
        sorted.sort(Comparator.comparingInt(e -> sq(SectionPos.x(e.getKey()) - cx) + sq(SectionPos.y(e.getKey()) - cy)
                + sq(SectionPos.z(e.getKey()) - cz)));
        int total = 0, used = 0;
        for (var e : sorted) {
            if (total + e.getValue().quads() > MAX_QUADS) break;
            total += e.getValue().quads();
            used++;
        }
        List<Map.Entry<Long, FarScene.Tile>> distant = new ArrayList<>(far.tiles.entrySet());
        distant.sort(Comparator.comparingDouble(e -> Math.hypot(FarKeys.originX(e.getKey()) - (cx << 4), FarKeys.originZ(e.getKey()) - (cz << 4))));
        int farQuads = 0, farUsed = 0;
        for (var e : distant) {
            int q = e.getValue().mesh().quads();
            if (total + farQuads + q > MAX_QUADS) break;
            farQuads += q;
            farUsed++;
        }
        uploaded = total + farQuads;
        reach = radius * 16f;
        if (used < sorted.size()) {
            long k = sorted.get(used).getKey();
            reach = (float) Math.sqrt(sq(SectionPos.x(k) - cx) + sq(SectionPos.y(k) - cy) + sq(SectionPos.z(k) - cz)) * 16;
        }
        if (farUsed > 0) reach = Math.max(reach, farBlocks());
        if (vertices.capacity() < uploaded * 48) {
            vertices = direct(uploaded * 60);
            data = direct(uploaded * 10);
        }
        if (table.capacity() < (used + farUsed) * 32) table = direct((used + farUsed) * 40);
        vertices.clear(); // position 0 and full limit, so the int views cover the whole buffer
        data.clear();
        table.clear();
        int first = 0, sections = 0;
        originX = cx << 4;
        originY = cy << 4;
        originZ = cz << 4;
        for (var e : sorted.subList(0, used)) {
            float ox = (SectionPos.x(e.getKey()) - cx) << 4;
            float oy = (SectionPos.y(e.getKey()) - cy) << 4;
            float oz = (SectionPos.z(e.getKey()) - cz) << 4;
            first = put(e.getKey(), e.getValue(), first, ox, oy, oz);
            sections++;
        }
        for (var e : distant.subList(0, farUsed)) {
            Mesh mesh = e.getValue().mesh();
            if (mesh.quads() == 0) continue;
            first = put(e.getKey(), mesh, first, FarKeys.originX(e.getKey()) - originX, level.getMinY() - originY,
                    FarKeys.originZ(e.getKey()) - originZ);
            sections++;
        }
        this.sections = sections;
        Native.setScene(vertices, data, uploaded, table, sections);
        hasScene = uploaded > 0;
    }

    private int put(long key, Mesh mesh, int first, float ox, float oy, float oz) {
        table.putInt((int) (key >>> 32)).putInt((int) key).putInt(mesh.version()).putInt(first)
                .putInt(mesh.quads()).putFloat(ox).putFloat(oy).putFloat(oz);
        int at = first * 48;
        vertices.asIntBuffer().put(at / 4, mesh.positions()); // the view starts at byte 0: nothing moves its position
        data.asIntBuffer().put(first * 2, mesh.data());
        return first + mesh.quads();
    }
}
