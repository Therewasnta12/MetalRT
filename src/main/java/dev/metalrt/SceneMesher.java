package dev.metalrt;

import com.pebbles_boon.metalrender.render.far.FarKeys;
import it.unimi.dsi.fastutil.longs.LongLinkedOpenHashSet;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Direction;
import net.minecraft.core.SectionPos;
import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.block.dispatch.BlockStateModelPart;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import net.minecraft.util.RandomSource;
import net.minecraft.world.level.block.*;
import net.minecraft.world.phys.Vec3;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.world.level.LightLayer;
import net.minecraft.world.level.block.state.BlockState;
import java.util.HashSet;
import java.util.Set;
import net.minecraft.world.level.chunk.LevelChunkSection;
import net.minecraft.world.level.material.Fluid;
import net.minecraft.world.level.material.FluidState;
import net.minecraft.world.phys.AABB;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Comparator;
import java.util.HashMap;
import java.util.IdentityHashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Turns nearby blocks into quads for the acceleration structure. Full cubes, leaves, water and small glowing
 * blocks only.
 * Sections are meshed again when Minecraft reports a change in them; a slow rescan catches anything it did not.
 */
final class SceneMesher {
    private static final Direction[] DIRECTIONS = Direction.values();
    private static final int BUDGET = 1; // already-seen sections rechecked per tick, in case a change went unreported
    private static final long CHANGED_NANOS = 3_000_000; // per tick for sections reported as changed
    private static final long FIRST_PASS_NANOS = 6_000_000; // per tick while there are sections never meshed
    private static final int UPLOAD_EVERY = 5; // ticks
    private static final int FAR_UPLOAD_EVERY = 60; // far tiles trickle in, and every upload resends the materials
    // shortcut: every upload resends the materials (8 bytes a quad), so big scenes upload less often

    /**
     * Per quad: 12 position floats (block coords within the section) and 2 data ints, split for bulk copies.
     * Sorted by kind: solid, then glass, then water. The version follows the shape only, not the data.
     * lamps: x, y, z in the section, emitted light 0..1, packed rgb; five floats each.
     */
    record Mesh(int[] positions, int[] data, float[] lamps, int quads, int solid, int glass, int version) {
        static final int STRIDE = 14; // while building, both sit interleaved

        static Mesh of(int[] interleaved, int quads, float[] lamps, int version) {
            int[] positions = new int[quads * 12], data = new int[quads * 2], start = new int[4];
            for (int q = 0; q < quads; q++) start[kind(interleaved, q) + 1]++;
            int solid = start[1], glass = start[2];
            start[2] += solid;
            for (int q = 0; q < quads; q++) {
                int to = start[kind(interleaved, q)]++;
                System.arraycopy(interleaved, q * STRIDE, positions, to * 12, 12);
                System.arraycopy(interleaved, q * STRIDE + 12, data, to * 2, 2);
            }
            return new Mesh(positions, data, lamps, quads, solid, glass, version);
        }

        private static int kind(int[] interleaved, int q) {
            int flags = interleaved[q * STRIDE + 13] >>> 24;
            return (flags & 1) != 0 ? 2 : (flags & 32) != 0 ? 1 : 0;
        }

        boolean sameShape(Mesh o) {
            return solid == o.solid && glass == o.glass && Arrays.equals(positions, o.positions);
        }
    }

    private static final int ROW = 44; // bytes per section in the table
    /** Block light sources of the uploaded scene, world position: x, y, z, strength, rgb. */
    final List<float[]> lamps = new ArrayList<>();
    private Map<Long, Integer> sent = new HashMap<>(); // shape versions the native side holds
    private final Map<Long, Mesh> meshes = new HashMap<>();
    private final ArrayDeque<int[]> queue = new ArrayDeque<>();
    private final List<int[]> waiting = new ArrayList<>(); // in range, but their chunk has not arrived
    private final LongLinkedOpenHashSet stale = new LongLinkedOpenHashSet(); // meshed sections that have changed since
    private static final int PLANT_CHUNKS = 8; // further out plant shadows and unlit cave faces are not seen, and cost faces and rays
    private final Set<Long> bare = new HashSet<>(); // sections meshed without their plants or cave faces
    private final Map<BlockState, Look> looks = new IdentityHashMap<>();
    private final BlockState[] states = new BlockState[4096]; // the section being meshed
    private ClientLevel level;

    /** What a block state is made of. The same for every block of that state, and slow to find out from its name. */
    private record Look(String name, boolean glass, boolean ice, boolean leaves, boolean cube, int light, int color,
            int props, int waterProps, boolean plant, float[] shape, int[] faces) {
        static Look of(ClientLevel level, BlockState state, BlockPos pos) {
            String name = BuiltInRegistries.BLOCK.getKey(state.getBlock()).getPath();
            int light = state.getLightEmission();
            // glass is meshed for reflections and coloured shadows: every other ray passes through it
            boolean glass = name.contains("glass"), leaves = state.getBlock() instanceof LeavesBlock;
            // see-through ice: packed and blue ice are solid and need no flag
            boolean ice = name.equals("ice") || name.equals("frosted_ice");
            Block block = state.getBlock();
            // their outline is a filled box; the model has the gaps light goes through
            boolean plant = (block instanceof VegetationBlock || block instanceof SugarCaneBlock)
                    && state.getFluidState().isEmpty() && light == 0 && state.getCollisionShape(level, pos).isEmpty();
            boolean modelled = plant || block instanceof FenceBlock || block instanceof FenceGateBlock
                    || block instanceof DoorBlock || block instanceof TrapDoorBlock
                    || block instanceof IronBarsBlock && !glass;
            List<float[]> shape = new ArrayList<>(); // corners, and the face each rectangle belongs to
            List<Integer> faces = new ArrayList<>();
            if (modelled) model(state, block instanceof VegetationBlock && (name.contains("grass") || name.contains("fern")) ? 4 : 2,
                    plant, shape, faces);
            float[] corners = new float[shape.size() * 12];
            for (int i = 0; i < shape.size(); i++) System.arraycopy(shape.get(i), 0, corners, i * 12, 12);
            return new Look(name, glass, ice, leaves,
                    state.isSolidRender() || leaves || ice || (glass && !name.contains("pane")), light,
                    Materials.color(name, state.getMapColor(level, pos).col, light),
                    Materials.props(name, false, light), Materials.props(name, true, light), plant,
                    modelled ? corners : null, faces.stream().mapToInt(Integer::intValue).toArray());
        }

        /** Cut-out rectangles of the baked model. both: front and back of a flat plant are one surface to a ray. */
        private static void model(BlockState state, int step, boolean both, List<float[]> out, List<Integer> faces) {
            List<BlockStateModelPart> parts = new ArrayList<>();
            Minecraft.getInstance().getModelManager().getBlockStateModelSet().get(state)
                    .collectParts(RandomSource.create(42), parts);
            Set<Long> seen = new HashSet<>();
            for (BlockStateModelPart part : parts)
                for (int side = -1; side < 6; side++)
                    for (BakedQuad q : part.getQuads(side < 0 ? null : DIRECTIONS[side])) {
                        float[] c = Cutout.of(q, step);
                        for (int i = 0; i < c.length; i += 12) {
                            float[] r = Arrays.copyOfRange(c, i, i + 12);
                            long key = 0; // order-free: the same four corners
                            for (int k = 0; k < 12; k += 3)
                                key += Long.hashCode(Math.round(r[k] * 64) * 73856093L ^ Math.round(r[k + 1] * 64) * 19349663L
                                        ^ Math.round(r[k + 2] * 64) * 83492791L) * 0x9E3779B97F4A7C15L;
                            if (both && !seen.add(key)) continue;
                            out.add(r);
                            faces.add(q.direction().ordinal());
                        }
                    }
        }
    }

    void changed(int x, int y, int z) {
        long key = SectionPos.asLong(x, y, z);
        if (meshes.containsKey(key)) stale.add(key);
    }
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
            waiting.clear();
            centre = Long.MIN_VALUE;
            hasScene = false;
            dirty = false;
            sent.clear();
            stale.clear();
            bare.clear();
            looks.clear();
            Cutout.clear(); // a resource reload brings new models
            lamps.clear();
            Native.setScene(vertices, data, 0, table, 0);
        }
        if (world == null) return;
        ticks++;
        int cx = player.getX() >> 4, cy = player.getY() >> 4, cz = player.getZ() >> 4;
        long here = SectionPos.asLong(cx, cy, cz);
        if (here != centre) {
            centre = here;
            queue.clear();
            waiting.clear();
            // whole columns stay: dropping by height emptied the scene for anyone flying
            meshes.keySet().removeIf(k -> Math.abs(SectionPos.x(k) - cx) > radius || Math.abs(SectionPos.z(k) - cz) > radius);
            bare.retainAll(meshes.keySet());
            // ahead of everything else waiting, nearest first: these are the grass at the player's feet
            bare.stream().filter(k -> near(SectionPos.x(k), SectionPos.z(k), PLANT_CHUNKS))
                    .sorted(Comparator.comparingInt((Long k) -> -(sq(SectionPos.x(k) - cx) + sq(SectionPos.y(k) - cy) + sq(SectionPos.z(k) - cz))))
                    .forEach(k -> stale.addAndMoveToFirst(k));
            dirty = true;
        }
        if (queue.isEmpty()) {
            waiting.clear();
            refill(cx, cy, cz);
        } else if (ticks % 10 == 0) { // chunks that have arrived since go to the head of the queue
            for (var i = waiting.iterator(); i.hasNext(); ) {
                int[] s = i.next();
                if (!level.getChunkSource().hasChunk(s[0], s[2])) continue;
                i.remove();
                queue.addFirst(s);
                unseen = Math.max(unseen, 0) + 1;
            }
        }
        for (long end = System.nanoTime() + CHANGED_NANOS; !stale.isEmpty() && System.nanoTime() < end; ) {
            long k = stale.removeFirstLong();
            if (meshes.containsKey(k)) scan(SectionPos.x(k), SectionPos.y(k), SectionPos.z(k));
        }
        // a world that is mostly missing is worth a little frame rate: fill it twice as fast
        long end = System.nanoTime() + (unseen > Math.max(512, meshes.size() / 4) ? 2 : 1) * FIRST_PASS_NANOS;
        for (int i = 0, meshed = 0; i < (unseen > 0 ? 2048 : 64) && !queue.isEmpty(); i++) {
            if (unseen > 0 ? System.nanoTime() > end : meshed >= BUDGET) break;
            int[] s = queue.poll();
            unseen--;
            if (!world.getChunkSource().hasChunk(s[0], s[2])) {
                waiting.add(s);
                continue;
            }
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
                || farDirty && ticks % FAR_UPLOAD_EVERY == 0) {
            long start = System.nanoTime();
            upload(cx, cy, cz);
            Native.timed("cpu.mesher.upload", start);
        }
    }

    /** Only loaded chunks can be meshed, so the render distance bounds the setting. */
    private static int wantedRadius() {
        return Math.min(Config.get("distance"), net.minecraft.client.Minecraft.getInstance().options.getEffectiveRenderDistance());
    }

    private static long[] offsets(int r) {
        List<int[]> all = new ArrayList<>();
        for (int x = -r; x <= r; x++)
            for (int z = -r; z <= r; z++)
                // any world height; refill drops what is outside
                for (int y = -24; y <= 24; y++) all.add(new int[] { x, y, z });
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
        Mesh mesh = section.hasOnlyAir() ? Mesh.of(new int[0], 0, new float[0], 0) : mesh(section, sx << 4, sy << 4, sz << 4);
        long key = SectionPos.asLong(sx, sy, sz);
        Mesh old = meshes.get(key);
        boolean real = !section.hasOnlyAir();
        if (old != null && old.sameShape(mesh)) {
            if (Arrays.equals(old.data(), mesh.data()) && Arrays.equals(old.lamps(), mesh.lamps())) return real;
            // only light or colour changed: the acceleration structure can stay
            mesh = new Mesh(mesh.positions(), mesh.data(), mesh.lamps(), mesh.quads(), mesh.solid(), mesh.glass(), old.version());
        }
        meshes.put(key, mesh);
        if (old != null || mesh.quads() > 0) dirty = true;
        return real;
    }

    /** The state at a position in or next to the section; outside it the level is asked, which is far slower. */
    private BlockState stateAt(int x, int y, int z, BlockPos at) {
        return ((x | y | z) & ~15) == 0 ? states[y << 8 | z << 4 | x] : level.getBlockState(at);
    }

    private boolean near(int sx, int sz, int chunks) {
        return Math.max(Math.abs(sx - SectionPos.x(centre)), Math.abs(sz - SectionPos.z(centre))) <= chunks;
    }

    private Mesh mesh(LevelChunkSection section, int bx, int by, int bz) {
        long start = System.nanoTime(), here = SectionPos.asLong(bx >> 4, by >> 4, bz >> 4);
        // a section that has its plants keeps them a little past the edge, or walking to and fro rebuilds it
        boolean plants = near(bx >> 4, bz >> 4, PLANT_CHUNKS)
                || meshes.containsKey(here) && !bare.contains(here) && near(bx >> 4, bz >> 4, PLANT_CHUNKS + 3);
        bare.remove(here);
        for (int i = 0; i < 4096; i++) states[i] = section.getBlockState(i & 15, i >> 8, i >> 4 & 15);
        int[] out = new int[256];
        int quads = 0;
        // neighbouring sources of one colour merge per 4x4x4 cell: a lava lake is not thousands of lights
        Map<Long, float[]> cells = new LinkedHashMap<>();  // x, y, z sums, light, rgb, count
        BlockPos.MutableBlockPos pos = new BlockPos.MutableBlockPos();
        BlockPos.MutableBlockPos next = new BlockPos.MutableBlockPos();
        for (int y = 0; y < 16; y++)
            for (int z = 0; z < 16; z++)
                for (int x = 0; x < 16; x++) {
                    BlockState state = states[y << 8 | z << 4 | x];
                    if (state.isAir()) continue;
                    FluidState fluid = state.getFluidState();
                    pos.set(bx + x, by + y, bz + z);
                    Look look = looks.get(state);
                    if (look == null) looks.put(state, look = Look.of(level, state, pos));
                    String name = look.name();
                    int light = look.light(), color = look.color();
                    boolean glass = look.glass(), ice = look.ice(), cube = look.cube();
                    boolean open = !cube && state.getCollisionShape(level, pos).isEmpty();
                    boolean liquid = open && !fluid.isEmpty();
                    boolean water = liquid && light == 0;
                    // shaped blocks (slabs, stairs, fences, doors, panes...) use their outline
                    float[] shape = look.shape();
                    List<AABB> boxes = cube || liquid || shape != null ? List.of()
                            : !open ? state.getShape(level, pos).toAabbs()
                            : light > 0 ? List.of(new AABB(0.35, 0.35, 0.35, 0.65, 0.65, 0.65)) : List.of();
                    if (!cube && !liquid && boxes.isEmpty() && shape == null) continue;
                    int props = water ? look.waterProps() : look.props();
                    int count = cube || liquid ? 1 : boxes.size(), before = quads;
                    float[] corners = liquid ? fluidCorners(fluid.getType(), x, y, z, pos) : null;
                    if (shape != null && look.plant() && !plants) bare.add(here);
                    else if (shape != null) {
                        Vec3 at = state.getOffset(pos);
                        float ox = x + (float) at.x, oy = y + (float) at.y, oz = z + (float) at.z;
                        color = lit(color, pos);
                        for (int r = 0; r < look.faces().length; r++) {
                            if ((quads + 1) * Mesh.STRIDE > out.length) out = Arrays.copyOf(out, out.length * 2);
                            int to = quads * Mesh.STRIDE;
                            for (int k = 0; k < 12; k += 3) {
                                out[to + k] = Float.floatToRawIntBits(shape[r * 12 + k] + ox);
                                out[to + k + 1] = Float.floatToRawIntBits(shape[r * 12 + k + 1] + oy);
                                out[to + k + 2] = Float.floatToRawIntBits(shape[r * 12 + k + 2] + oz);
                            }
                            out[to + 12] = color;
                            // plants are lit like leaves: evenly, their crossed planes have no useful normal
                            out[to + 13] = props | ((look.plant() ? 6 : look.faces()[r]) << 1 | (look.plant() ? 16 : 0)) << 24; // face 6: a plant
                            quads++;
                        }
                    }
                    for (int box = 0; box < count; box++)
                        for (Direction dir : DIRECTIONS) {
                            float x0 = 0, y0 = 0, z0 = 0, x1 = 1, y1 = 1, z1 = 1;
                            if (cube || liquid) {
                                next.setWithOffset(pos, dir);
                                // an unloaded neighbour reads as air and would wall off the sea at the edge of the world
                                if (liquid && !level.getChunkSource().hasChunk(next.getX() >> 4, next.getZ() >> 4)) continue;
                                BlockState other = stateAt(x + dir.getStepX(), y + dir.getStepY(), z + dir.getStepZ(), next);
                                if (other.isSolidRender() || (liquid && !other.getFluidState().isEmpty())
                                        || (cube && other.getBlock() == state.getBlock())) continue;
                                color = lit(color, next);
                                // far off, a face in total darkness is a cave nobody sees: leaving it out covers more ground
                                if (cube && !plants && level.dimensionType().hasSkyLight() && color >>> 24 == 0 && other.getFluidState().isEmpty()) {
                                    bare.add(here);
                                    continue;
                                }
                            } else {
                                AABB b = boxes.get(box);
                                color = lit(color, pos);
                                x0 = (float) b.minX;
                                y0 = (float) b.minY;
                                z0 = (float) b.minZ;
                                x1 = (float) b.maxX;
                                y1 = (float) b.maxY;
                                z1 = (float) b.maxZ;
                            }
                            if ((quads + 1) * Mesh.STRIDE > out.length) out = Arrays.copyOf(out, out.length * 2);
                            face(out, quads * Mesh.STRIDE, dir, x + x0, y + y0, z + z0, x + x1, y + y1, z + z1);
                            if (corners != null) slope(out, quads * Mesh.STRIDE, x, y, z, corners);
                            out[quads * Mesh.STRIDE + 12] = color;
                            int material = water ? sloped(props, dir == Direction.UP ? corners : null) : props;
                            out[quads * Mesh.STRIDE + 13] = material | (((water ? 1 : 0) | dir.ordinal() << 1 | (look.leaves() ? 16 : 0) | (glass ? 32 : 0) | (ice ? 64 : 0) | (light > 0 ? 128 : 0)) << 24);
                            quads++;
                        }
                    if (light > 0 && quads > before) {  // only sources with a visible face
                        int rgb = Materials.lightColor(name);
                        float[] c = cells.computeIfAbsent((long) rgb << 12 | (x >> 2) << 8 | (y >> 2) << 4 | z >> 2,
                                k -> new float[6]);
                        c[0] += x + 0.5f;
                        c[1] += y + (boxes.isEmpty() ? 0.5f : (float) Math.min(boxes.get(0).maxY + 0.05, 0.7));
                        c[2] += z + 0.5f;
                        c[3] = Math.max(c[3], light / 15f);
                        c[4] = rgb;
                        c[5]++;
                    }
                }
        float[] lamps = new float[cells.size() * 5];
        int at = 0;
        for (float[] c : cells.values()) {
            lamps[at++] = c[0] / c[5];
            lamps[at++] = c[1] / c[5];
            lamps[at++] = c[2] / c[5];
            lamps[at++] = c[3] * Math.min((float) Math.sqrt(c[5]), 2);
            lamps[at++] = c[4];
        }
        Native.timed("cpu.mesher.section", start);
        return Mesh.of(out, quads, lamps, ++versions[0]);
    }

    /** The surface height at each corner of a fluid block, as vanilla draws it: index x + 2z. */
    private float[] fluidCorners(Fluid type, int x, int y, int z, BlockPos pos) {
        BlockPos.MutableBlockPos at = new BlockPos.MutableBlockPos();
        float self = height(type, x, y, z, pos, at);
        float[] out = new float[4];
        for (int i = 0; i < 4; i++) {
            int dx = (i & 1) * 2 - 1, dz = (i >> 1) * 2 - 1;
            float a = height(type, x + dx, y, z, pos, at), b = height(type, x, y, z + dz, pos, at);
            if (self >= 1 || a >= 1 || b >= 1) {
                out[i] = 1;
                continue;
            }
            float sum = 0, weight = 0;
            float d = a > 0 || b > 0 ? height(type, x + dx, y, z + dz, pos, at) : -1;
            if (d >= 1) {
                out[i] = 1;
                continue;
            }
            for (float h : new float[] { self, a, b, d }) {
                if (h < 0) continue; // solid blocks do not pull the surface down
                float w = h >= 0.8f ? 10 : 1; // a nearly full neighbour dominates, or lakes would dent at the shore
                sum += h * w;
                weight += w;
            }
            out[i] = sum / weight;
        }
        return out;
    }

    /** 1 for a column of the fluid, its own height, 0 for an opening, -1 for a solid block. */
    private float height(Fluid type, int x, int y, int z, BlockPos pos, BlockPos.MutableBlockPos at) {
        at.set((pos.getX() & ~15) + x, (pos.getY() & ~15) + y, (pos.getZ() & ~15) + z);
        // an unloaded column reads as air and would tilt the water at the border: leave it out, like a wall
        if (((x | z) & ~15) != 0 && !level.getChunkSource().hasChunk(at.getX() >> 4, at.getZ() >> 4)) return -1;
        BlockState state = stateAt(x, y, z, at);
        FluidState fluid = state.getFluidState();
        if (!fluid.getType().isSame(type)) return state.isSolid() ? -1 : 0;
        float own = fluid.getOwnHeight();
        at.move(Direction.UP);
        return stateAt(x, y + 1, z, at).getFluidState().getType().isSame(type) ? 1 : own;
    }

    /** Lowers the top corners of a fluid face, so flowing water and lava run downhill instead of in steps. */
    private static void slope(int[] out, int at, int x, int y, int z, float[] corners) {
        for (int i = 0; i < 4; i++) {
            float px = Float.intBitsToFloat(out[at + i * 3]), py = Float.intBitsToFloat(out[at + i * 3 + 1]),
                    pz = Float.intBitsToFloat(out[at + i * 3 + 2]);
            if (py > y + 0.5f) out[at + i * 3 + 1] = Float.floatToRawIntBits(y + corners[(px > x + 0.5f ? 1 : 0) + (pz > z + 0.5f ? 2 : 0)]);
        }
    }

    /** Water's roughness and F0 are constants, so their two bytes carry the surface's x and z slope: 127 is level. */
    static int sloped(int props, float[] c) {
        float x = c == null ? 0 : (c[1] + c[3] - c[0] - c[2]) / 2, z = c == null ? 0 : (c[2] + c[3] - c[0] - c[1]) / 2;
        // no steeper than 0.8, or the tagged normal in rt.metal stops reading as water
        float shrink = Math.min(1, 0.8f / Math.max((float) Math.hypot(x, z), 1e-3f));
        return props & 0xFFFF0000 | 127 + Math.round(x * shrink * 127) | 127 + Math.round(z * shrink * 127) << 8;
    }

    /** Vanilla's light in front of a face goes in the colour's top byte. */
    private int lit(int color, BlockPos at) {
        return color & 0xFFFFFF | level.getBrightness(LightLayer.SKY, at) << 28 | level.getBrightness(LightLayer.BLOCK, at) << 24;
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
        // by ground distance: reach and the fade are measured that way
        sorted.sort(Comparator.comparingInt(e -> sq(SectionPos.x(e.getKey()) - cx) + sq(SectionPos.z(e.getKey()) - cz)));
        // about 500 MB with the acceleration structures; past 16 chunks the player has asked for more, about 850 MB
        int limit = Config.get("distance") > 16 ? 5_000_000 : 3_000_000;
        int total = 0, used = 0;
        for (var e : sorted) {
            if (total + e.getValue().quads() > limit) break;
            total += e.getValue().quads();
            used++;
        }
        List<Map.Entry<Long, FarScene.Tile>> distant = new ArrayList<>(far.tiles.entrySet());
        distant.sort(Comparator.comparingDouble(e -> Math.hypot(FarKeys.originX(e.getKey()) - (cx << 4), FarKeys.originZ(e.getKey()) - (cz << 4))));
        int farQuads = 0, farUsed = 0;
        for (var e : distant) {
            int q = e.getValue().mesh().quads();
            if (total + farQuads + q > limit) break;
            farQuads += q;
            farUsed++;
        }
        uploaded = total + farQuads;
        reach = radius * 16f;
        if (used < sorted.size()) {
            long k = sorted.get(used).getKey();
            reach = (float) Math.hypot(SectionPos.x(k) - cx, SectionPos.z(k) - cz) * 16;
        }
        if (farUsed > 0) reach = Math.max(reach, farBlocks());
        // corners are nearly all of the data and rarely change: send them only for sections that did
        int fresh = 0;
        for (var e : sorted.subList(0, used)) if (changed(e.getKey(), e.getValue())) fresh += e.getValue().quads();
        for (var e : distant.subList(0, farUsed)) if (changed(e.getKey(), e.getValue().mesh())) fresh += e.getValue().mesh().quads();
        if (vertices.capacity() < fresh * 48) vertices = direct(fresh * 60);
        if (data.capacity() < uploaded * 8) data = direct(uploaded * 10);
        if (table.capacity() < (used + farUsed) * ROW) table = direct((used + farUsed) * ROW * 5 / 4);
        Map<Long, Integer> next = new HashMap<>();
        vertices.clear(); // position 0 and full limit, so the int views cover the whole buffer
        data.clear();
        table.clear();
        int first = 0, sections = 0;
        originX = cx << 4;
        originY = cy << 4;
        originZ = cz << 4;
        lamps.clear();
        for (var e : sorted.subList(0, used)) {
            float[] l = e.getValue().lamps();
            for (int i = 0; i < l.length; i += 5)
                lamps.add(new float[] { (SectionPos.x(e.getKey()) << 4) + l[i], (SectionPos.y(e.getKey()) << 4) + l[i + 1],
                        (SectionPos.z(e.getKey()) << 4) + l[i + 2], l[i + 3], l[i + 4] });
            next.put(e.getKey(), e.getValue().version());
            float ox = (SectionPos.x(e.getKey()) - cx) << 4;
            float oy = (SectionPos.y(e.getKey()) - cy) << 4;
            float oz = (SectionPos.z(e.getKey()) - cz) << 4;
            first = put(e.getKey(), e.getValue(), first, ox, oy, oz);
            sections++;
        }
        for (var e : distant.subList(0, farUsed)) {
            Mesh mesh = e.getValue().mesh();
            if (mesh.quads() == 0) continue;
            next.put(e.getKey(), mesh.version());
            first = put(e.getKey(), mesh, first, FarKeys.originX(e.getKey()) - originX, level.getMinY() - originY,
                    FarKeys.originZ(e.getKey()) - originZ);
            sections++;
        }
        this.sections = sections;
        Native.setScene(vertices, data, uploaded, table, sections);
        sent = next;
        hasScene = uploaded > 0;
    }

    private boolean changed(long key, Mesh mesh) {
        Integer version = sent.get(key);
        return version == null || version != mesh.version();
    }

    private int put(long key, Mesh mesh, int first, float ox, float oy, float oz) {
        boolean changed = changed(key, mesh);
        table.putInt((int) (key >>> 32)).putInt((int) key).putInt(mesh.version()).putInt(first)
                .putInt(mesh.quads()).putFloat(ox).putFloat(oy).putFloat(oz)
                .putInt(mesh.solid()).putInt(mesh.glass()).putInt(changed ? vertices.position() / 48 : -1);
        if (changed) {
            vertices.asIntBuffer().put(mesh.positions());
            vertices.position(vertices.position() + mesh.quads() * 48);
        }
        data.asIntBuffer().put(first * 2, mesh.data()); // the view starts at byte 0: nothing moves its position
        return first + mesh.quads();
    }
}
