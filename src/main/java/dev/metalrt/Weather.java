package dev.metalrt;

import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.core.BlockPos;
import net.minecraft.core.registries.Registries;
import net.minecraft.server.MinecraftServer;
import net.minecraft.world.clock.WorldClocks;
import net.minecraft.world.entity.EntityTypes;
import net.minecraft.world.entity.LightningBolt;
import net.minecraft.world.level.biome.Biome;
import net.minecraft.world.level.levelgen.Heightmap;
import net.minecraft.world.phys.Vec3;

import java.util.Random;

/** The one weather everything reads: clouds, fog, rain, snow, wind, wet ground and light all follow these eased values. */
public final class Weather {
    /** cover: share of the sky; dull: how much daylight the clouds hold back; wind in blocks per second. */
    enum State {
        CLEAR(0.22f, 0, 0, 0, 0, 0, 0, 2), PARTLY(0.48f, 0, 0, 0, 0, 0, 0, 3), OVERCAST(0.92f, 0.7f, 0, 0, 0, 0, 0.1f, 4),
        LIGHT_RAIN(0.85f, 0.65f, 0, 0.35f, 0, 0.1f, 0.2f, 4), HEAVY_RAIN(1, 0.95f, 0.2f, 0.85f, 0, 0.3f, 0.3f, 8),
        THUNDERSTORM(1, 1, 1, 1, 0, 0.3f, 0.2f, 12), LIGHT_SNOW(0.85f, 0.6f, 0, 0, 0.25f, 0.1f, 0.1f, 2),
        HEAVY_SNOW(1, 0.8f, 0, 0, 0.7f, 0.5f, 0, 5), BLIZZARD(1, 0.95f, 0.1f, 0, 1, 1, 0, 16),
        FOG(1, 0.85f, 0, 0, 0, 1, 0.4f, 0.8f), MIST(0.35f, 0.1f, 0, 0, 0, 0.05f, 1, 1);

        final float[] values;

        State(float... values) {
            this.values = values;
        }
    }

    private static final int COVER = 0, DULL = 1, STORM = 2, RAIN = 3, SNOW = 4, FOG = 5, MIST = 6, WIND = 7;
    /** What vanilla is told while the player has chosen the weather; negative leaves it alone. Client side only. */
    public static volatile float vanillaRain = -1, vanillaThunder = -1;
    /** Vanilla's sky light is scaled by this, so overcast land darkens and lamps and caves do not. */
    public static volatile float skyLight = 1, grey;

    /** For tests: every change is complete at once. */
    static boolean instant;

    float cover = 0.45f, dull, storm, rain, snow, fog, mist, windX = 2, windZ = 1;
    /** Of the ground, 0 to 1. */
    float wet, snowCover;
    /** Snow was chosen for a place that is too warm for it: it lies everywhere until it has melted. */
    boolean snowEverywhere;
    /** 1 as lightning strikes, then fading; from strike, a world position. */
    float flash;
    Vec3 strike = Vec3.ZERO;
    /** Clouds have drifted this far; whole repeats of every cloud texture, so wrapping cannot be seen. */
    double driftX, driftZ, rise;

    private final float[] now = State.PARTLY.values.clone();
    private final Random random = new Random();
    private ClientLevel level;
    private LightningBolt seen;
    float untilStrike = 8;
    private volatile int dayMinutes = 20;

    static boolean forced() {
        return Config.get("weather") > 0;
    }

    void update(ClientLevel level, boolean overworld, Vec3 eye, float sunUp, float partialTick, float dt) {
        double hours = (level.getGameTime() % 24_000_000L + partialTick) / 1200.0;  // minutes of play
        boolean arrived = level != this.level;
        this.level = level;
        float[] to = overworld ? target(level, hours) : State.CLEAR.values;
        // about 20 seconds from one weather to the next; straight there on joining a world
        float ease = arrived || instant ? 1 : 1 - (float) Math.exp(-dt / 7);
        for (int i = 0; i < now.length; i++) now[i] += (to[i] - now[i]) * ease;
        float strength = Config.pct("weatherIntensity");
        cover = Math.min(1, now[COVER] + (Config.pct("cloudCover") - 0.45f) * (1 - now[DULL]));
        dull = now[DULL];
        storm = now[STORM];
        rain = Config.on("rain") ? fade(now[RAIN]) * strength : 0;
        snow = Config.on("snow") ? fade(now[SNOW]) * strength : 0;
        fog = now[FOG];
        mist = now[MIST];

        // direction turns and strength breathes slowly, with gusts on top
        double angle = 0.6 + noise(hours * 0.35, 3) * 2.2;
        float gust = 1 + 0.35f * (float) noise(hours * 9, 7) + 0.2f * (float) noise(hours * 31, 11);
        float wind = Config.on("windFx") ? now[WIND] * gust * Config.pct("windStrength") : 0;
        float turn = arrived || instant ? 1 : 1 - (float) Math.exp(-dt);
        windX += ((float) Math.cos(angle) * wind - windX) * turn;
        windZ += ((float) Math.sin(angle) * wind - windZ) * turn;
        if (Config.on("cloudAnim")) {
            // clouds keep moving in still air: the wind up there never quite stops
            float up = Config.pct("cloudSpeed");
            driftX = (driftX + (Math.cos(angle) * 6 + windX * 3) * up * dt + 8192) % 8192;
            driftZ = (driftZ + (Math.sin(angle) * 6 + windZ * 3) * up * dt + 8192) % 8192;
            rise = (rise + 0.75 * up * dt) % 128;
        }
        ground(level, eye, Math.max(0, sunUp) * (1 - 0.8f * dull), dt);
        lightning(level, eye, dt);
        if (instant) {
            wet = Config.on("wet") && rain > 0 ? 1 : 0;
            snowCover = Config.on("snowCover") && snow > 0 ? 1 : 0;
        }

        vanillaRain = forced() && overworld ? now[RAIN] : -1;
        vanillaThunder = forced() && overworld ? now[STORM] : -1;
        // vanilla already darkens for its own rain
        float extra = overworld && Config.on("atmosphere") ? Math.max(0, dull - level.getRainLevel(partialTick)) : 0;
        skyLight = 1 - 0.35f * extra;
        grey = overworld && Config.on("atmosphere") ? dull : 0;
    }

    private float[] target(ClientLevel level, double minutes) {
        if (forced()) return State.values()[Config.get("weather") - 1].values;
        if (level.getRainLevel(1) > 0.2f) {
            if (level.getThunderLevel(1) > 0.5f) return blend(State.THUNDERSTORM, State.BLIZZARD);
            return noise(minutes * 0.4, 17) > 0 ? blend(State.HEAVY_RAIN, State.HEAVY_SNOW) : blend(State.LIGHT_RAIN, State.LIGHT_SNOW);
        }
        // 36: a new world starts partly cloudy, not in the grey
        double n = noise(36 + minutes * 0.13, 23), morning = Math.cos((level.getOverworldClockTime() % 24000 - 23500) / 24000.0 * Math.PI * 2);
        if (morning > 0.92 && noise(minutes * 0.05, 29) > 0.1) return n > 0.25 ? State.FOG.values : State.MIST.values;
        return n < -0.25 ? State.CLEAR.values : n < 0.4 ? State.PARTLY.values : State.OVERCAST.values;
    }

    /** Vanilla's rain falls as snow in cold places: one weather with both, and the shader picks per column. */
    private static float[] blend(State wet, State cold) {
        float[] v = wet.values.clone();
        v[SNOW] = cold.values[SNOW];
        return v;
    }

    private static float fade(float v) {
        return v < 0.02f ? 0 : v;
    }

    private void ground(ClientLevel level, Vec3 eye, float sun, float dt) {
        var biome = level.getBiome(BlockPos.containing(eye)).value();
        boolean cold = biome.coldEnoughToSnow(BlockPos.containing(eye), level.getSeaLevel());
        if (forced() && snow > 0) snowEverywhere = true;
        float melting = snowEverywhere && !cold ? 0.012f + 0.03f * sun : 0.0015f * sun;
        // left over from a chosen snowfall in a warm place: it melts even though vanilla rains
        boolean stray = snowEverywhere && !cold && !forced();
        if (snow > 0 && !stray) snowCover += dt * snow / 45;
        else snowCover -= dt * melting * (rain > 0 && !cold ? 3 : 1);
        snowCover = Config.on("snowCover") ? Math.clamp(snowCover, 0, 1) : 0;
        if (snowCover == 0 && (snow == 0 || stray)) snowEverywhere = false;
        if (rain > 0) wet += dt * (0.02f + rain / 14);
        else wet += dt * (snowEverywhere && snowCover > 0 && snow == 0 ? 0.03f : -0.012f - 0.03f * sun);  // thaw wets the ground
        wet = Config.on("wet") ? Math.clamp(wet, 0, rain > 0 ? Math.min(1, 0.45f + rain) : 1) : 0;
    }

    private void lightning(ClientLevel level, Vec3 eye, float dt) {
        flash *= (float) Math.exp(-dt * 7);
        if (flash < 0.01f) flash = 0;
        boolean on = Config.on("lightning"), hidden = Minecraft.getInstance().options.hideLightningFlash().get();
        LightningBolt bolt = null;
        for (var e : level.entitiesForRendering()) if (e instanceof LightningBolt b && b != seen) bolt = b;
        if (bolt != null) {
            seen = bolt;
            strike = bolt.position();
            if (on && !hidden) flash = 1;
        } else if (flash > 0.25f && flash < 0.5f && random.nextFloat() < dt * 8) flash = 0.8f;  // it flickers
        // a chosen thunderstorm has no server behind it to throw lightning
        if (!on || !forced() || storm < 0.7f || Minecraft.getInstance().isPaused() || (untilStrike -= dt) > 0) return;
        untilStrike = 5 + random.nextFloat() * 16;
        double angle = random.nextDouble() * Math.PI * 2, far = 40 + random.nextDouble() * 110;
        int x = (int) (eye.x + Math.cos(angle) * far), z = (int) (eye.z + Math.sin(angle) * far);
        var made = new LightningBolt(EntityTypes.LIGHTNING_BOLT, level);
        made.setId(-1 - random.nextInt(1 << 30));  // never one of the server's
        made.setVisualOnly(true);
        made.setPos(x + 0.5, level.getHeight(Heightmap.Types.MOTION_BLOCKING, x, z), z + 0.5);
        level.addEntity(made);
    }

    /** 16 x 16 columns of 16 blocks around the camera, two bits each: 0 dry, 1 rain, 2 snow. */
    int[] kinds(Vec3 eye) {
        int[] bits = new int[16];
        int x0 = (Math.floorDiv((int) Math.floor(eye.x), 16) - 8) * 16, z0 = (Math.floorDiv((int) Math.floor(eye.z), 16) - 8) * 16;
        var at = new BlockPos.MutableBlockPos();
        for (int i = 0; i < 256; i++) {
            int x = x0 + (i & 15) * 16 + 8, z = z0 + (i >> 4) * 16 + 8;
            at.set(x, level.getHeight(Heightmap.Types.MOTION_BLOCKING, x, z), z);
            if (!level.hasChunkAt(at)) at.set((int) eye.x, (int) eye.y, (int) eye.z);
            var kind = level.getBiome(at).value().getPrecipitationAt(at, level.getSeaLevel());
            bits[i >> 4] |= (kind == Biome.Precipitation.RAIN ? 1 : kind == Biome.Precipitation.SNOW ? 2 : 0) << (i & 15) * 2;
        }
        return bits;
    }

    /** Runs the real clock of a single player world faster or slower, so mobs, crops and light all agree with the sky. */
    void clock() {
        int minutes = Config.get("dayLength");
        var server = Minecraft.getInstance().getSingleplayerServer();
        if (server == null) {
            dayMinutes = 20;  // the next world starts at its own pace
            return;
        }
        if (minutes == dayMinutes) return;
        dayMinutes = minutes;
        server.execute(() -> pace(server, minutes));
    }

    /** The clock's speed is saved with the world, so a closing world gets Minecraft's own back. */
    void restoreClock(MinecraftServer server) {
        if (dayMinutes != 20) pace(server, 20);
        dayMinutes = 20;  // the next world is told afresh
    }

    private static void pace(MinecraftServer server, int minutes) {
        server.clockManager().setRate(server.registryAccess().lookupOrThrow(Registries.WORLD_CLOCK).getOrThrow(WorldClocks.OVERWORLD), 20f / minutes);
    }

    /** Smooth, -1 to 1, and the same for everyone at the same game time. */
    private static double noise(double x, int salt) {
        long i = (long) Math.floor(x);
        double f = x - i, w = f * f * (3 - 2 * f);
        return lattice(i, salt) * (1 - w) + lattice(i + 1, salt) * w;
    }

    private static double lattice(long i, int salt) {
        long h = (i * 0x9E3779B97F4A7C15L) ^ (salt * 0xC2B2AE3D27D4EB4FL);
        h = (h ^ (h >>> 31)) * 0xBF58476D1CE4E5B9L;
        return ((h ^ (h >>> 29)) >>> 11) * 0x1p-52 - 1;
    }
}
