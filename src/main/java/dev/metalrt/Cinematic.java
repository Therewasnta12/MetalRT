package dev.metalrt;

import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.renderer.state.level.CameraRenderState;
import net.minecraft.core.BlockPos;
import net.minecraft.world.attribute.EnvironmentAttributes;
import net.minecraft.world.effect.MobEffects;
import net.minecraft.world.entity.LivingEntity;
import net.minecraft.world.level.LightLayer;
import net.minecraft.world.level.dimension.DimensionType;
import net.minecraft.world.level.material.FogType;
import net.minecraft.world.phys.Vec3;
import org.joml.Matrix4f;
import org.joml.Vector4f;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;

/** Fills the shader's Cine struct: sky, weather and camera effects. Once per frame, before the sky is drawn. */
final class Cinematic {
    final ByteBuffer buffer = ByteBuffer.allocateDirect(140 * 4).order(ByteOrder.nativeOrder());
    final Matrix4f projection = new Matrix4f();
    /** Our sky will be drawn this frame, and has been. */
    boolean sky, painted;
    /** The finished picture carries camera effects, so reflections must not reuse it. */
    boolean filmed;
    final Weather weather = new Weather();

    private final Matrix4f viewProj = new Matrix4f(), prevViewProj = new Matrix4f();
    private final double[] prevEye = new double[3];
    private CameraRenderState camera;
    private ClientLevel prevLevel;
    private boolean filled, openAir, overworld, history;
    private float worldEnd, outdoors = 1, focus = 10, frameMillis = 16;
    private double seconds, prevClock;
    /** How far rain and snow have moved: the shader draws them standing still and moves the camera instead. */
    private final double[] rained = new double[3], snowed = new double[3];
    private float sunUp;
    private int frame;
    private long then = System.nanoTime();

    /** Decides what this frame shows, while the fog settings can still be changed. */
    void begin(boolean active, boolean hasScene, CameraRenderState camera) {
        this.camera = camera;
        if (!active) {
            Weather.vanillaRain = Weather.vanillaThunder = -1;
            Weather.skyLight = 1;
            Weather.grey = 0;
        }
        var level = Minecraft.getInstance().level;
        filled = false;
        history = painted;
        painted = false;
        overworld = active && level != null && level.dimensionType().hasSkyLight()
                && level.dimensionType().skybox() == DimensionType.Skybox.OVERWORLD;
        boolean blind = Minecraft.getInstance().gameRenderer.mainCamera().entity() instanceof LivingEntity e
                && (e.hasEffect(MobEffects.BLINDNESS) || e.hasEffect(MobEffects.DARKNESS));
        openAir = overworld && camera.fogType == FogType.NONE && !blind;
        sky = overworld && Config.on("atmosphere");
        // vanilla skips its sky, and so ours, for the blind: their fog must stay as it is
        if (!sky || !openAir || !hasScene || !Config.on("aerial")) return;
        var fog = camera.fogData;
        if (fog.renderDistanceEnd < 1e5f) worldEnd = fog.renderDistanceEnd;
        fog.environmentalStart = fog.renderDistanceStart = 1e6f;
        fog.environmentalEnd = fog.renderDistanceEnd = 2e6f;
    }

    /** @param painting whether the sky is about to be drawn; without it nothing may read the sky's textures */
    void fill(boolean painting) {
        if (filled) return;
        filled = true;
        var mc = Minecraft.getInstance();
        var level = mc.level;
        long now = System.nanoTime();
        float dt = Math.min((now - then) / 1e9f, 0.25f), ease = 1 - (float) Math.exp(-dt * 2);
        then = now;
        frameMillis += (dt * 1000 - frameMillis) * 0.05f;
        Config.govern(frameMillis, Native.gpuMillis(), dt);
        float pt = camera.cameraEntityPartialTicks;
        weather.update(level, overworld, camera.pos, sunUp, pt, dt);
        weather.clock();
        float dull = weather.dull;
        seconds = (seconds + dt) % 3600;

        viewProj.set(projection).mul(camera.viewRotationMatrix);
        // view bobbing moves the eye inside the matrix
        var eye = new Matrix4f(viewProj).invert().transform(new Vector4f(0, 0, 1, 0));
        viewProj.translate(eye.x / eye.w, eye.y / eye.w, eye.z / eye.w);
        // rays start at that eye, so what falls and lies must be placed from it too, or it sways as you walk
        double x = camera.pos.x + eye.x / eye.w, y = camera.pos.y + eye.y / eye.w, z = camera.pos.z + eye.z / eye.w;
        BlockPos at = BlockPos.containing(x, y, z);
        // caves and houses hold no mist lit by the sky
        outdoors += (level.getBrightness(LightLayer.SKY, at) / 15f - outdoors) * ease;

        double sunAt = 0;
        float moonLit = 1, moonSide = 1;
        if (overworld) {
            var probe = mc.gameRenderer.mainCamera().attributeProbe();
            sunAt = Math.toRadians(probe.getValue(EnvironmentAttributes.SUN_ANGLE, pt));
            int phase = probe.getValue(EnvironmentAttributes.MOON_PHASE, pt).index();
            moonLit = Math.abs(4 - phase) / 4f;
            moonSide = phase < 4 ? -1 : 1;
        }
        double tilt = Math.toRadians(Config.get("sunAngle"));
        float sx = (float) -Math.sin(sunAt), sy = (float) (Math.cos(sunAt) * Math.cos(tilt)), sz = (float) (Math.cos(sunAt) * Math.sin(tilt));
        sunUp = sy;
        boolean day = sy > 0, clouds = Config.on("clouds") && painting;
        float side = day ? 1 : -1;
        boolean cut = !history || level != prevLevel || Math.abs(Math.IEEEremainder(sunAt - prevClock, Math.PI * 2)) > 0.06
                || Math.abs(x - prevEye[0]) + Math.abs(y - prevEye[1]) + Math.abs(z - prevEye[2]) > 32;
        prevLevel = level;
        prevClock = sunAt;

        buffer.clear();
        put(new Matrix4f(viewProj).invert());
        put(prevViewProj);
        put((float) wrap(x), (float) y, (float) wrap(z), frame++ & 0xffff);
        put((float) (x - prevEye[0]), (float) (y - prevEye[1]), (float) (z - prevEye[2]), cut ? 1 : 0);
        put(sx, sy, sz, Config.get("sunMoon"));
        put(-sx, -sy, -sz, moonLit);
        float shade = clouds && Config.on("cloudShadows") ? Config.pct("cloudShadowStrength") * (1 - 0.8f * dull) : 0;
        if (Config.on("dynamicSun")) put(sx * side, sy * side, sz * side, shade);
        else put(0, (float) Math.cos(tilt), (float) Math.sin(tilt), shade);
        put(painting ? 1 : 0, 1.2f * Config.pct("haze") + 3 * dull * dull + 2 * weather.mist, Config.get("sunGlow"), Config.pct("skyBright"));
        put(clouds ? 1 : 0, weather.cover, Config.get("cloudHeight"), Config.get("cloudDepth"));
        int q = Config.get("cloudQuality");
        put(new int[] {16, 28, 48, 80}[q], new int[] {2, 3, 5, 6}[q], Config.get("stars"), 0);
        put((float) weather.driftX, (float) weather.driftZ, (float) weather.rise, (float) seconds);
        put(dull, weather.storm, weather.flash, 0);
        put(Math.clamp((-0.05f - sy) / 0.2f, 0, 1), (float) Math.cos(sunAt), (float) Math.sin(sunAt), moonSide);
        // thickest while the sun is low, as in the morning
        float mist = 0.0011f * Config.pct("fogDensity") * outdoors * (1 + 2.5f * weather.rain + 3 * weather.snow + 26 * weather.fog + 16 * weather.mist
                + Math.max(0, 1 - Math.abs(sy) / 0.25f));
        put(Config.on("fog") && openAir && mist > 1e-5f ? 1 : 0, mist, Config.get("fogHeight") * (1 + 2 * weather.fog - 0.6f * weather.mist), new int[] {8, 14, 24, 40}[Config.get("fogQuality")]);
        boolean aerial = Config.on("aerial");
        put(Config.get("fogShafts"), aerial ? 0.0005f * Config.pct("aerialStrength") * (1 + 3 * weather.rain + 10 * weather.snow + 45 * weather.fog + 6 * weather.mist) : 0,
                aerial && worldEnd > 0 ? worldEnd : 1e6f, openAir ? 1 : 0);
        if (Config.on("dof")) {
            var hit = mc.gameRenderer.mainCamera().entity().pick(128, pt, false);
            focus += ((float) hit.getLocation().distanceTo(camera.pos) - focus) * (1 - (float) Math.exp(-dt * 6));
        }
        put(Config.on("dof") ? Config.pct("dofStrength") : 0, focus, Config.on("motionBlur") ? Config.pct("motionStrength") : 0,
                Config.pct("fringe") * 0.02f);
        put(Config.pct("grain"), overworld ? Config.get("flare") : 0, Config.pct("highlights"), painting && Config.on("skyLight") ? 1 : 0);
        put(Config.get("grading"), Config.pct("temperature"), Config.pct("tint"), Config.pct("shadowsLift"));

        // the rest: Weather, for the ground and what falls on it
        fall(rained, dt, 0.7f, RAIN_FALL);
        fall(snowed, dt, 1, SNOW_FALL);
        put(overworld ? weather.wet : 0, overworld ? weather.snowCover : 0, !Weather.forced() ? 0 : weather.rain > 0 ? 1 : weather.snow > 0 ? 2 : 0, weather.snowEverywhere ? 1 : 0);
        falling = overworld && (weather.rain > 0 || weather.snow > 0);
        put(openAir ? weather.rain : 0, openAir ? weather.snow : 0, new int[] {6, 10, 14, 20}[Config.get("precipQuality")], 0);
        put(rained, x, y, z);
        put(snowed, x, y, z);
        put(weather.windX, weather.windZ, RAIN_FALL, SNOW_FALL);
        put((float) (weather.strike.x - x), (float) (weather.strike.y - y), (float) (weather.strike.z - z), weather.flash);
        // which 16 x 16 column of the grid below the camera stands in, and how far into it
        put((float) (x - (Math.floorDiv((int) Math.floor(x), 16) - 8) * 16.0), (float) (z - (Math.floorDiv((int) Math.floor(z), 16) - 8) * 16.0), 0, 0);
        if (kinds == null || frame % 32 == 0 || cut || Math.floorDiv((int) Math.floor(x), 16) != kindX || Math.floorDiv((int) Math.floor(z), 16) != kindZ) {
            kindX = Math.floorDiv((int) Math.floor(x), 16);
            kindZ = Math.floorDiv((int) Math.floor(z), 16);
            kinds = weather.kinds(new Vec3(x, y, z));  // the same eye that picked kindX and kindZ
        }
        for (int bits : kinds) buffer.putInt(bits);

        filmed = Config.on("dof") || Config.on("motionBlur") || Config.on("grading") || Config.on("flare")
                || Config.on("grain") || Config.on("fringe");

        prevViewProj.set(viewProj);
        prevEye[0] = x;
        prevEye[1] = y;
        prevEye[2] = z;
    }

    /** Sunlight on the ground for a sun this high, brightest channel near 1; the same air as in cinematic.metal. */
    static double[] sunlight(double up) {
        double degrees = Math.toDegrees(Math.asin(Math.clamp(up, 0, 1)));
        double air = 1 / (up + 0.50572 * Math.pow(degrees + 6.07995, -1.6364)) - 1;  // Kasten and Young's air mass
        double mie = 0.0053 * 1.2 * Config.pct("haze"), adapted = Math.pow(2, 1.5 * Math.max(0, 1 - up / 0.35));
        double[] c = { Math.exp(-(0.061 + mie) * air), Math.exp(-(0.150 + mie) * air), Math.exp(-(0.267 + mie) * air) };
        double scale = Math.min(adapted, 1 / c[0]);
        for (int i = 0; i < 3; i++) c[i] *= scale;
        return c;
    }

    private static final float RAIN_FALL = 18, SNOW_FALL = 1.5f;
    private int[] kinds;
    private int kindX, kindZ;
    /** Rain or snow is to be drawn this frame. */
    boolean falling;

    private void fall(double[] moved, float dt, float push, float speed) {
        moved[0] = (moved[0] + weather.windX * push * dt) % 256;
        moved[1] = (moved[1] - speed * dt) % 256;
        moved[2] = (moved[2] + weather.windZ * push * dt) % 256;
    }

    private void put(double[] moved, double x, double y, double z) {
        put(wrap256(x - moved[0]), wrap256(y - moved[1]), wrap256(z - moved[2]), 0);
    }

    private static float wrap256(double v) {
        return (float) (v - Math.floor(v / 256) * 256);
    }

    private static double wrap(double v) {
        return v - Math.floor(v / 8192) * 8192;
    }

    private void put(float a, float b, float c, float d) {
        buffer.putFloat(a).putFloat(b).putFloat(c).putFloat(d);
    }

    private void put(Matrix4f m) {
        m.get(buffer.position(), buffer);
        buffer.position(buffer.position() + 64);
    }
}
