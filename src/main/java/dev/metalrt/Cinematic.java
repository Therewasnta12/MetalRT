package dev.metalrt;

import dev.metalrt.mixin.FlashAccessor;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.renderer.state.level.CameraRenderState;
import net.minecraft.core.BlockPos;
import net.minecraft.world.attribute.EnvironmentAttributes;
import net.minecraft.world.effect.MobEffects;
import net.minecraft.world.entity.LivingEntity;
import net.minecraft.world.level.LightLayer;
import net.minecraft.world.level.biome.Biome;
import net.minecraft.world.level.dimension.DimensionType;
import net.minecraft.world.level.material.FogType;
import org.joml.Matrix4f;
import org.joml.Vector4f;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;

/** Fills the shader's Cine struct: sky, weather and camera effects. Once per frame, before the sky is drawn. */
final class Cinematic {
    final ByteBuffer buffer = ByteBuffer.allocateDirect(96 * 4).order(ByteOrder.nativeOrder());
    final Matrix4f projection = new Matrix4f();
    /** Our sky will be drawn this frame, and has been. */
    boolean sky, painted;
    /** The finished picture carries camera effects, so reflections must not reuse it. */
    boolean filmed;
    float wet;

    private final Matrix4f viewProj = new Matrix4f(), prevViewProj = new Matrix4f();
    private final double[] prevEye = new double[3];
    private CameraRenderState camera;
    private ClientLevel prevLevel;
    private boolean filled, openAir, overworld, history;
    private float worldEnd, outdoors = 1, focus = 10, frameMillis = 16;
    private double drift, seconds, prevClock;
    private int frame;
    private long then = System.nanoTime();

    /** Decides what this frame shows, while the fog settings can still be changed. */
    void begin(boolean active, boolean hasScene, CameraRenderState camera) {
        this.camera = camera;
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
        float pt = camera.cameraEntityPartialTicks, rain = level.getRainLevel(pt), thunder = level.getThunderLevel(pt);
        seconds = (seconds + dt) % 3600;
        drift = (drift + dt * 3 * Config.pct("cloudSpeed")) % 8192;  // whole repeats of every cloud texture

        viewProj.set(projection).mul(camera.viewRotationMatrix);
        // view bobbing moves the eye inside the matrix
        var eye = new Matrix4f(viewProj).invert().transform(new Vector4f(0, 0, 1, 0));
        viewProj.translate(eye.x / eye.w, eye.y / eye.w, eye.z / eye.w);
        double x = camera.pos.x, y = camera.pos.y, z = camera.pos.z;
        BlockPos at = BlockPos.containing(x, y, z);
        // caves and houses hold no mist lit by the sky
        outdoors += (level.getBrightness(LightLayer.SKY, at) / 15f - outdoors) * ease;
        boolean rains = level.getBiome(at).value().getPrecipitationAt(at, level.getSeaLevel()) == Biome.Precipitation.RAIN;
        float wetter = Config.on("wet") && overworld && rains ? rain : 0;
        wet += (wetter - wet) * (wetter > wet ? ease : ease * 0.1f);  // puddles take a while to dry
        if (wet < 0.01f || !Config.on("wet")) wet = 0;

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
        put(sx, sy, sz, 0);
        put(-sx, -sy, -sz, moonLit);
        float shade = clouds && Config.on("cloudShadows") ? Config.pct("cloudShadowStrength") * (1 - 0.8f * rain) : 0;
        if (Config.on("dynamicSun")) put(sx * side, sy * side, sz * side, shade);
        else put(0, (float) Math.cos(tilt), (float) Math.sin(tilt), shade);
        put(painting ? 1 : 0, 1.2f * Config.pct("haze") + 3 * rain, Config.get("sunGlow"), Config.pct("skyBright"));
        put(clouds ? 1 : 0, Math.min(1, Config.pct("cloudCover") + 0.5f * rain), Config.get("cloudHeight"), Config.get("cloudDepth"));
        int q = Config.get("cloudQuality");
        put(new int[] {16, 28, 48, 80}[q], new int[] {2, 3, 5, 6}[q], 0, 0);
        put((float) drift, (float) (drift * 0.5), (float) (drift * 0.25), (float) seconds);
        put(rain, thunder, level instanceof FlashAccessor f && f.metalrt$flash() > 0 ? 1 : 0, 0);
        put(Config.on("stars") ? Math.clamp((-0.05f - sy) / 0.2f, 0, 1) : 0, (float) Math.cos(sunAt), (float) Math.sin(sunAt), moonSide);
        // thickest while the sun is low, as in the morning
        float mist = 0.0011f * Config.pct("fogDensity") * outdoors * (1 + 2.5f * rain + Math.max(0, 1 - Math.abs(sy) / 0.25f));
        put(Config.on("fog") && openAir && mist > 1e-5f ? 1 : 0, mist, Config.get("fogHeight"), new int[] {8, 14, 24, 40}[Config.get("fogQuality")]);
        boolean aerial = Config.on("aerial");
        put(Config.get("fogShafts"), aerial ? 0.0005f * Config.pct("aerialStrength") * (1 + 3 * rain) : 0,
                aerial && worldEnd > 0 ? worldEnd : 1e6f, openAir ? 1 : 0);
        if (Config.on("dof")) {
            var hit = mc.gameRenderer.mainCamera().entity().pick(128, pt, false);
            focus += ((float) hit.getLocation().distanceTo(camera.pos) - focus) * (1 - (float) Math.exp(-dt * 6));
        }
        put(Config.on("dof") ? Config.pct("dofStrength") : 0, focus, Config.on("motionBlur") ? Config.pct("motionStrength") : 0,
                Config.pct("fringe") * 0.02f);
        put(Config.pct("grain"), overworld ? Config.get("flare") : 0, Config.pct("highlights"), painting && Config.on("skyLight") ? 1 : 0);
        put(Config.get("grading"), Config.pct("temperature"), Config.pct("tint"), Config.pct("shadowsLift"));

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
