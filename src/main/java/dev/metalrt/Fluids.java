package dev.metalrt;

import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.core.BlockPos;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.tags.FluidTags;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.item.FallingBlockEntity;
import net.minecraft.world.entity.item.ItemEntity;
import net.minecraft.world.item.BlockItem;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.level.LightLayer;
import net.minecraft.world.level.block.Block;
import net.minecraft.world.level.material.FluidState;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

/** Notices things entering water and lava, and hands the resulting impacts to the shader. Pictures only: no gameplay. */
final class Fluids {
    static final int WATER = 0, LAVA = 1, STEAM = 2;
    private static final int MAX = 16, LAVA_RGB = 0xFF5808;
    // by quality: Low, Medium, High, Ultra. Custom takes the particle slider and the rest from High.
    private static final int[] PARTICLES = { 512, 1500, 3000, 6000 }, EVENTS = { 6, 10, 16, 16 }, RANGE = { 32, 48, 64, 96 };

    record Event(double x, double y, double z, int kind, Impact impact, float dirX, float dirZ, float seed, float sky, float block,
                 int drops, float life, long born) {
        float age(long now) {
            return (now - born) / 1e9f;
        }
    }

    /** Where an entity was a tick ago. dry: ticks since it last touched fluid. */
    private static final class Track {
        double x, y, z, dx, dy, dz, fall;
        int dry;
        Entity entity;
    }

    static final List<Event> EVENTS_ALIVE = new ArrayList<>();
    static int total;  // impacts since the start, for the tests
    private static final Map<Integer, Track> TRACKS = new HashMap<>();
    private static final ByteBuffer BUFFER = ByteBuffer.allocateDirect(32 + MAX * 80).order(ByteOrder.nativeOrder());
    private static ClientLevel level;
    private static volatile boolean running;
    private static boolean lavaNear;
    private static double eyeX, eyeY, eyeZ;

    private Fluids() {
    }

    private static int quality() {
        return Config.get("fluidQuality") == 4 ? 2 : Config.get("fluidQuality");
    }

    private static int particles() {
        return Config.get("fluidQuality") == 4 ? Config.get("fluidParticles") : PARTICLES[quality()];
    }

    /** True while our splash replaces vanilla's particles. Also asked from the server thread. */
    static boolean replacesSplash() {
        return running && Config.on("waterImpact") && Config.on("waterSplash");
    }

    static void clear() {
        running = false;
        lavaNear = false;
        level = null;
        TRACKS.clear();
        EVENTS_ALIVE.clear();
    }

    /** Once per game tick while ray tracing is running. */
    static void tick(ClientLevel world, Entity viewer, List<float[]> lamps) {
        if (!Config.on("fluids")) {
            if (running) clear();
            return;
        }
        if (world != level) clear();
        level = world;
        running = true;
        eyeX = viewer.getX();
        eyeY = viewer.getEyeY();
        eyeZ = viewer.getZ();
        lavaNear = false;
        if (Config.on("lavaBubbles") || Config.on("lavaHaze"))
            for (float[] l : lamps) if ((int) l[4] == LAVA_RGB && distance(l[0], l[1], l[2]) < 64) {
                lavaNear = true;
                break;
            }
        if (!Config.on("waterImpact") && !Config.on("lavaImpact")) {
            TRACKS.clear();
            return;
        }
        int range = RANGE[quality()];
        Set<Integer> seen = new HashSet<>();
        for (Entity e : world.entitiesForRendering()) {
            if (e.isSpectator() || e.getVehicle() != null || distance(e.getX(), e.getY(), e.getZ()) > range) continue;
            seen.add(e.getId());
            follow(e);
        }
        TRACKS.entrySet().removeIf(t -> {
            if (seen.contains(t.getKey())) return false;
            vanished(t.getValue());
            return true;
        });
    }

    private static double distance(double x, double y, double z) {
        return Math.sqrt((x - eyeX) * (x - eyeX) + (y - eyeY) * (y - eyeY) + (z - eyeZ) * (z - eyeZ));
    }

    private static void follow(Entity e) {
        Track t = TRACKS.get(e.getId());
        boolean wet = surface(e.getX(), e.getY(), e.getZ()) != null, fresh = t == null;
        if (fresh) TRACKS.put(e.getId(), t = new Track());
        double dx = e.getX() - t.x, dy = e.getY() - t.y, dz = e.getZ() - t.z;
        if (fresh || dx * dx + dy * dy + dz * dz > 36) {  // just appeared, or teleported
            dx = dy = dz = 0;
            t.dry = wet ? 0 : 3;
        } else if (wet) {
            if (t.dry >= 3) {
                // the fluid may already have slowed it this tick: the tick before knows better
                boolean before = Math.hypot(Math.hypot(t.dx, t.dy), t.dz) > Math.hypot(Math.hypot(dx, dy), dz);
                enter(e, e.getX(), e.getY(), e.getZ(), before ? t.dx : dx, before ? t.dy : dy, before ? t.dz : dz, t.fall);
            }
            t.dry = 0;
        } else {
            t.dry++;
        }
        t.entity = e;
        t.x = e.getX();
        t.y = e.getY();
        t.z = e.getZ();
        t.dx = dx;
        t.dy = dy;
        t.dz = dz;
        t.fall = e.fallDistance;
    }

    /** A falling block that turned solid, or an item that burned, before it was ever seen inside the fluid. */
    private static void vanished(Track t) {
        if (t.dry < 3 || !(t.entity instanceof FallingBlockEntity || t.entity instanceof ItemEntity) || t.dy > -0.1) return;
        for (double s = 0.25; s <= 1; s += 0.25) {
            double x = t.x + t.dx * s, y = t.y + (t.dy - 0.04) * s, z = t.z + t.dz * s;
            if (surface(x, y, z) == null) continue;
            enter(t.entity, x, y, z, t.dx, t.dy, t.dz, t.fall);
            return;
        }
    }

    /** Kind, surface height and depth of the fluid at a point, null where there is none. */
    private static double[] surface(double x, double y, double z) {
        BlockPos.MutableBlockPos at = new BlockPos.MutableBlockPos().set(BlockPos.containing(x, y, z));
        FluidState f = level.getFluidState(at);
        if (f.isEmpty() || y >= at.getY() + f.getHeight(level, at)) return null;
        var tag = f.is(FluidTags.LAVA) ? FluidTags.LAVA : FluidTags.WATER;
        int start = at.getY(), top = start;
        while (top - start < 16 && level.getFluidState(at.setY(top + 1)).is(tag)) top++;
        double height = top + level.getFluidState(at.setY(top)).getHeight(level, at);
        int bottom = start;
        while (top - bottom < 4 && level.getFluidState(at.setY(bottom - 1)).is(tag)) bottom--;
        return new double[] { tag == FluidTags.LAVA ? LAVA : WATER, height, height - bottom };
    }

    private static void enter(Entity e, double x, double y, double z, double dx, double dy, double dz, double fall) {
        double[] s = surface(x, y, z);
        if (s == null) return;
        int kind = (int) s[0];
        if (!Config.on(kind == LAVA ? "lavaImpact" : "waterImpact")) return;
        double down = Math.max(-dy, 0) * 20, side = Math.hypot(dx, dz) * 20;  // blocks per tick to m/s
        if (Math.hypot(down, side) < 0.3) down = Impact.fallSpeed(e.getGravity() * 400, fall);
        if (Math.hypot(down, side) < 0.3) return;
        double power = Config.pct(kind == LAVA ? "lavaPower" : "splashPower");
        double wide = Math.max(e.getBbWidth(), 0.1), tall = Math.max(e.getBbHeight(), 0.1);
        Impact i = Impact.of(kind == LAVA ? Impact.Fluid.LAVA : Impact.Fluid.WATER, down, side,
                mass(e) * Config.pct("fluidMass"), wide, tall, s[2], power, Config.get("splashMax"));
        total++;
        add(kind, x, s[1], z, i, (float) dx, (float) dz);
    }

    /** Vanilla's fizz: water has just turned lava into stone. */
    static void fizz(BlockPos pos) {
        if (!running || level == null || !Config.on("lavaImpact") || distance(pos.getX(), pos.getY(), pos.getZ()) > RANGE[quality()]) return;
        add(STEAM, pos.getX() + 0.5, pos.getY() + 0.95, pos.getZ() + 0.5, new Impact(0.5, 0.4, 0.5, 0.03, 0, 0, 0), 0, 0);
    }

    private static void add(int kind, double x, double y, double z, Impact i, float dx, float dz) {
        long now = System.nanoTime();
        EVENTS_ALIVE.removeIf(v -> v.age(now) > v.life);
        int max = EVENTS[quality()];
        // full: the one nearest its end makes room
        while (EVENTS_ALIVE.size() >= max) {
            Event weakest = EVENTS_ALIVE.get(0);
            for (Event v : EVENTS_ALIVE)
                if (v.age(now) / v.life - v.impact.radius() > weakest.age(now) / weakest.life - weakest.impact.radius()) weakest = v;
            EVENTS_ALIVE.remove(weakest);
        }
        boolean spray = Config.on(kind == WATER ? "waterSplash" : "lavaSplash") && (kind == STEAM || Config.get("splashStyle") != 1);
        double count = kind == STEAM ? 24 : i.breakup() * 1100 * Math.pow(i.radius(), 1.5) * (kind == LAVA ? 0.5 : 1);
        if (Config.on("fluidLod")) count *= Math.clamp(1.2 - distance(x, y, z) / RANGE[quality()], 0.1, 1);
        count *= particles() / 3000.0;
        int left = particles();
        for (Event v : EVENTS_ALIVE) if (v.age(now) < 4) left -= v.drops;
        int drops = spray ? (int) Math.clamp(count, 0, Math.max(Math.min(left, particles() / 2), 0)) : 0;
        float life = kind == WATER ? Math.max(Config.get("rippleTime"), 4) : kind == LAVA ? 9 : 4, length = (float) Math.hypot(dx, dz);
        BlockPos above = BlockPos.containing(x, y + 0.6, z);
        EVENTS_ALIVE.add(new Event(x, y, z, kind, i, length > 1e-4 ? dx / length : 1, length > 1e-4 ? dz / length : 0,
                (float) Math.random(), level.getBrightness(LightLayer.SKY, above) / 15f, level.getBrightness(LightLayer.BLOCK, above) / 15f,
                drops, life, now));
    }

    /** Glow of fresh melt: x, y, z, strength per lava impact, fading as it cools. */
    static List<float[]> glows() {
        List<float[]> out = new ArrayList<>();
        if (!Config.on("lavaLight")) return out;
        long now = System.nanoTime();
        for (Event v : EVENTS_ALIVE) {
            if (v.kind != LAVA) continue;
            float s = (float) (Math.min(v.impact.radius(), 1.2) * Math.exp(-v.age(now) / 1.2));
            if (s > 0.03) out.add(new float[] { (float) v.x, (float) (v.y + 0.3 + v.impact.height() * 0.5), (float) v.z, s });
        }
        return out;
    }

    /** Mirrors struct Fluids in rt.metal. */
    static void send(int originX, int originY, int originZ) {
        long now = System.nanoTime();
        EVENTS_ALIVE.removeIf(v -> v.age(now) > v.life);
        BUFFER.clear();
        put(EVENTS_ALIVE.size(), lavaNear && Config.on("lavaBubbles") ? quality() == 0 ? 1 : 2 : 0,
                lavaNear && Config.on("lavaHaze") && quality() > 0 ? 1 : 0, Config.pct("lavaDeform"));
        put(Config.on("waterRipples") ? 1 : 0, Config.get("splashStyle"), Config.get("waterSplash"), Config.get("lavaSplash"));
        for (Event v : EVENTS_ALIVE) {
            Impact i = v.impact;
            float r = (float) i.radius(), wave = Math.max(0.35f, 1.2f * r);
            put((float) (v.x - originX), (float) (v.y - originY), (float) (v.z - originZ), r);
            put(v.age(now), (float) i.height(), v.kind, v.seed);
            put(v.dirX, v.dirZ, (float) i.slant(), v.sky);
            put(v.drops, (float) i.drop(), Math.min(0.17f * r, 0.2f), v.life);
            // deep water waves: the speed follows from the length
            put((float) Math.sqrt(Impact.G * wave / (2 * Math.PI)) * Config.pct("rippleSpeed"), wave, (float) i.breakup(), v.block);
        }
        Native.setFluids(BUFFER, BUFFER.position());
    }

    private static void put(float a, float b, float c, float d) {
        BUFFER.putFloat(a).putFloat(b).putFloat(c).putFloat(d);
    }

    /** Kilograms, guessed: Minecraft has no masses. */
    private static double mass(Entity e) {
        double box = e.getBbWidth() * e.getBbWidth() * e.getBbHeight();
        if (e instanceof FallingBlockEntity f) return density(f.getBlockState().getBlock());
        if (e instanceof ItemEntity item) {
            ItemStack stack = item.getItem();
            int n = stack.getCount(), copies = n > 48 ? 5 : n > 32 ? 4 : n > 16 ? 3 : n > 1 ? 2 : 1;  // as many as are drawn
            if (stack.getItem() instanceof BlockItem b) return box * density(b.getBlock()) * copies;
            String name = BuiltInRegistries.ITEM.getKey(stack.getItem()).getPath();
            double one = has(name, "feather", "paper", "string", "membrane", "dust", "powder", "seeds", "map") ? 0.005
                    : name.contains("netherite") || name.contains("gold") ? 4 : name.contains("iron") || name.contains("copper") ? 2
                    : name.contains("bucket") ? 3 : 0.3;
            return one * copies;
        }
        return 120 * box + 0.05;  // a player comes to 78 kg: bodies fill little of their box
    }

    /** kg per cubic metre by what the block is called. */
    private static double density(Block block) {
        String name = BuiltInRegistries.BLOCK.getKey(block).getPath();
        if (has(name, "wool", "carpet", "leaves", "sponge", "cobweb", "hay", "flower", "sapling", "torch", "scaffolding")) return 120;
        if (has(name, "log", "wood", "planks", "oak", "spruce", "birch", "bamboo", "chest", "snow")) return 650;
        if (has(name, "gold_block", "netherite")) return 19300;
        if (has(name, "iron_block", "copper_block", "anvil", "lead")) return 7800;
        if (has(name, "sand", "gravel", "powder", "dirt", "clay")) return 1600;
        return 2600;
    }

    private static boolean has(String name, String... parts) {
        for (String p : parts) if (name.contains(p)) return true;
        return false;
    }
}
