package dev.metalrt;

import net.fabricmc.fabric.api.resource.v1.ResourceLoader;
import net.fabricmc.fabric.api.resource.v1.pack.PackActivationType;
import net.fabricmc.loader.api.FabricLoader;
import com.mojang.blaze3d.pipeline.RenderTarget;
import com.mojang.blaze3d.systems.RenderSystem;
import com.pebbles_boon.metalrender.api.FrameContext;
import com.pebbles_boon.metalrender.api.MetalRenderApi;
import com.pebbles_boon.metalrender.api.ShaderHost;
import net.fabricmc.api.ClientModInitializer;
import net.fabricmc.fabric.api.client.event.lifecycle.v1.ClientTickEvents;
import net.minecraft.client.Minecraft;
import net.minecraft.client.gui.components.debug.DebugScreenEntries;
import net.minecraft.client.gui.components.debug.DebugScreenEntryStatus;
import net.minecraft.client.gui.screens.ConfirmScreen;
import net.minecraft.network.chat.Component;
import net.minecraft.resources.Identifier;
import net.minecraft.client.multiplayer.ClientLevel;
import org.joml.Matrix4f;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;

public class MetalRT implements ClientModInitializer, ShaderHost {
    static final Logger LOG = LoggerFactory.getLogger("MetalRT");

    private final SceneMesher mesher = new SceneMesher();
    private final EntityShadows entities = new EntityShadows();
    private static MetalRT instance;
    private final ByteBuffer uniforms = ByteBuffer.allocateDirect(1024).order(ByteOrder.nativeOrder());
    private final Matrix4f viewProj = new Matrix4f(), prevViewProj = new Matrix4f();
    private final double[] prevCamera = new double[3];
    private FrameContext frame;
    private String shader;
    private boolean failed, historyValid;
    private int frameIndex;
    private long waveX, waveZ, waveTime;
    private final Matrix4f cleanViewProj = new Matrix4f(), prevCleanViewProj = new Matrix4f();
    private float jitterX, jitterY;  // in clip space, applied to the level projection this frame
    private int jitterFrame;
    private long context, colorHandle;
    private boolean rendered, inserted;
    private int generated;

    @Override
    public void onInitializeClient() {
        instance = this;
        Config.load();
        ResourceLoader.registerBuiltinPack(Identifier.fromNamespaceAndPath("metalrt", "pbr"),
                FabricLoader.getInstance().getModContainer("metalrt").orElseThrow(), Component.literal("MetalRT PBR blocks"),
                PackActivationType.NORMAL);
        try {
            Native.load();
            shader = Native.shaderSource();
        } catch (Throwable t) {
            LOG.error("MetalRT disabled: native library did not load (Apple Silicon only)", t);
            return;
        }
        MetalRenderApi.setShaderHost(this);
        var f3 = DebugScreenEntries.register(Identifier.fromNamespaceAndPath("metalrt", "info"), (lines, level, a, b) -> {
            if (!Config.on("f3")) return;
            var group = Identifier.fromNamespaceAndPath("metalrt", "info");
            lines.addToGroup(group, "MetalRT: " + (failed ? "disabled, see log" : !isActive() ? "off"
                    : String.format(java.util.Locale.ROOT, "%.1f ms GPU", Native.gpuMillis())));
            if (!isActive()) return;
            lines.addToGroup(group, "Metal 4 ray tracing, "
                    + new String[] { "full", "half", "quarter" }[Config.get("renderScale")] + " resolution");
            if (Config.on("frameGen")) lines.addToGroup(group, "Frame interpolation: "
                    + (!Minecraft.getInstance().options.enableVsync().get() ? "needs VSync"
                    : String.format(java.util.Locale.ROOT, "%.1f ms", Native.interpMillis())));
            lines.addToGroup(group, mesher.sections + " sections, " + mesher.quads() + " quads, "
                    + Math.round(mesher.reach / 16) + " chunk reach");
        });
        ClientTickEvents.END_CLIENT_TICK.register(mc -> {
            // shown with F3 without hunting for it in the debug options
            if (mc.debugEntries.getStatus(f3) == DebugScreenEntryStatus.NEVER && Config.on("f3")) {
                mc.debugEntries.setStatus(f3, DebugScreenEntryStatus.IN_OVERLAY);
            }
            if (mc.gui.screen() == null) applyPack(mc);
            if (!isActive()) {
                mesher.tick(null, null);
                historyValid = false;
            } else if (mc.player != null) {
                mesher.tick(mc.level, mc.player.blockPosition());
                if (Config.get("farRt") == 0 && mc.gui.screen() == null && FarScene.available()) askFarTerrain(mc);
            }
        });
    }

    /** The settings switch adds or removes the built-in pack; Minecraft reloads textures only when it changed. */
    private static void applyPack(Minecraft mc) {
        var packs = mc.getResourcePackRepository();
        boolean want = Config.on("pbrPack"), have = packs.getSelectedIds().contains("metalrt:pbr");
        if (want == have || packs.getPack("metalrt:pbr") == null) return;
        if (want) packs.addPack("metalrt:pbr");
        else packs.removePack("metalrt:pbr");
        mc.options.updateResourcePacks(packs);
    }

    /** Asked once, the first time MetalRender's far terrain is running; the answer stays in the settings. */
    private static void askFarTerrain(Minecraft mc) {
        mc.gui.setScreen(new ConfirmScreen(yes -> {
            Config.set("farRt", yes ? 1 : 2);
            Config.save();
            mc.gui.setScreen(null);
        }, Component.literal("Ray trace far terrain too?"), Component.literal(
                "MetalRender's far terrain is on. MetalRT can add ray traced shadows and lighting to it.\n"
                        + "It costs memory and frame rate. You can change this later in the MetalRT settings.")));
    }

    public static boolean castsEntityShadows() {
        var level = Minecraft.getInstance().level;
        return instance != null && instance.mesher.hasScene && instance.isActive() && Config.get("shadows") != 0
                && level.dimensionType().hasSkyLight();
    }

    @Override
    public boolean isActive() {
        return !failed && Config.on("enabled") && Minecraft.getInstance().level != null && MetalRenderApi.isBackendMode();
    }

    private int aaMode() {
        return Config.on("antiAlias") ? Config.get("aaMode") + 1 : 0;
    }

    /** TAA needs each frame sampled at a slightly different sub-pixel position. */
    public static Matrix4f jitter(Matrix4f projection) {
        var self = instance;
        if (self == null) return projection;
        self.jitterX = self.jitterY = 0;
        if (!self.isActive() || !self.mesher.hasScene || self.aaMode() != 2) return projection;
        var target = Minecraft.getInstance().gameRenderer.mainRenderTarget();
        int i = self.jitterFrame++ % 8 + 1;
        self.jitterX = (halton(i, 2) - 0.5f) * 2 / target.width;
        self.jitterY = (halton(i, 3) - 0.5f) * 2 / target.height;
        return new Matrix4f().translation(self.jitterX, self.jitterY, 0).mul(projection);
    }

    private static float halton(int i, int base) {
        float f = 1, r = 0;
        for (; i > 0; i /= base) {
            f /= base;
            r += f * (i % base);
        }
        return r;
    }

    /** Called just before the frame is copied to the screen. */
    public static void beforePresent() {
        var self = instance;
        if (self == null) return;
        Minecraft mc = Minecraft.getInstance();
        boolean ready = self.rendered && Config.on("frameGen") && self.isActive() && mc.gui.screen() == null;
        self.rendered = false;
        // without VSync both frames would be shown at once and the in-between one never seen
        if (!ready || Config.get("debug") == 7 || !mc.options.enableVsync().get()) return;
        try {
            self.flush();
            self.inserted = Native.interpolate(self.context, self.colorHandle);
            if (self.inserted) self.generated++;
        } catch (ReflectiveOperationException e) {
            self.fail(e.toString());
        }
    }

    /** True when the in-between frame was just shown and the real one is ready to follow it. */
    public static boolean afterPresent() {
        var self = instance;
        if (self == null || !self.inserted) return false;
        self.inserted = false;
        try {
            self.flush();
            Native.restore(self.context, self.colorHandle);
            return true;
        } catch (ReflectiveOperationException e) {
            self.fail(e.toString());
            return false;
        }
    }

    private void flush() throws ReflectiveOperationException {
        Object device = unwrap(RenderSystem.getDevice(), "MetalDeviceBackend");
        Object encoder = fieldOfType(device, "MetalCommandEncoderBackend");
        call(encoder, "endEncoder");
        call(encoder, "flush");
    }

    public static int generatedFrames() {
        return instance == null ? 0 : instance.generated;
    }

    @Override
    public void onFrameBegin(FrameContext ctx) {
        frame = ctx;
    }

    @Override
    public void onFrameEnd() {
        if (frame == null || !mesher.hasScene) return;
        try {
            render(frame);
        } catch (Throwable t) {
            fail(t.toString());
            LOG.error("MetalRT render failed", t);
        }
        frame = null;
    }

    private void fail(String why) {
        failed = true;
        LOG.error("MetalRT disabled: {}", why);
        var player = Minecraft.getInstance().player;
        if (player != null) {
            player.sendSystemMessage(net.minecraft.network.chat.Component.literal("MetalRT disabled: " + why));
        }
    }

    private void render(FrameContext ctx) throws ReflectiveOperationException {
        Minecraft mc = Minecraft.getInstance();
        RenderTarget target = mc.gameRenderer.mainRenderTarget();
        Object color = unwrap(target.getColorTexture(), "MetalTexture");
        Object depth = unwrap(target.getDepthTexture(), "MetalTexture");

        Object device = unwrap(RenderSystem.getDevice(), "MetalDeviceBackend");
        Object encoder = fieldOfType(device, "MetalCommandEncoderBackend");
        // Submit the world so our queue can read it.
        call(encoder, "flushPendingClears", color);
        call(encoder, "flushPendingClears", depth);
        call(encoder, "endEncoder");
        call(encoder, "flush");
        long context = (long) call(encoder, "ctx");

        fillUniforms(ctx, mc.level);
        entities.collect(ctx.partialTick(), mesher.originX, mesher.originY, mesher.originZ);
        String error = Native.render(context, (long) call(color, "handle"), (long) call(depth, "handle"), uniforms,
                uniforms.position(), 1 << Config.get("renderScale"), 1024 << Config.get("shadowRes"),
                Config.on("denoiser") ? Config.get("denoise") : 0, Config.on("bloom"), aaMode(), Config.on("frameGen") || Config.get("debug") == 7, shader);
        this.context = context;
        colorHandle = (long) call(color, "handle");
        rendered = true;
        call(encoder, "invalidateBindings");
        if (error != null) fail(error);
    }

    private void fillUniforms(FrameContext ctx, ClientLevel level) {
        viewProj.set(ctx.projection()).mul(new Matrix4f().set(ctx.modelView()));
        uniforms.clear();
        // View bobbing moves the eye inside the matrix: find where the rays really start, or effects slide as you walk.
        var eye = new Matrix4f(viewProj).invert().transform(new org.joml.Vector4f(0, 0, 1, 0));
        float ex = eye.x / eye.w, ey = eye.y / eye.w, ez = eye.z / eye.w;
        viewProj.translate(ex, ey, ez);
        double eyeX = ctx.cameraX() + ex, eyeY = ctx.cameraY() + ey, eyeZ = ctx.cameraZ() + ez;
        put(new Matrix4f(viewProj).invert());
        put(viewProj);
        put(prevViewProj);

        double camX = eyeX - mesher.originX, camY = eyeY - mesher.originY, camZ = eyeZ - mesher.originZ;
        put((float) camX, (float) camY, (float) camZ, frameIndex++ & 0xffff);
        put((float) (prevCamera[0] - mesher.originX), (float) (prevCamera[1] - mesher.originY),
                (float) (prevCamera[2] - mesher.originZ), historyValid ? 0 : 1);

        boolean hasSky = level.dimensionType().hasSkyLight();
        // Vanilla's sun curve, so shadows point away from the sun you can see (noon at 6000, rises in +X).
        double day01 = ((level.getOverworldClockTime() / 24000.0 - 0.25) % 1 + 1) % 1;
        double eased = 0.5 - Math.cos(day01 * Math.PI) / 2;
        double angle = (day01 * 2 + eased) / 3 * Math.PI * 2;
        double tilt = Math.toRadians(Config.get("sunAngle"));
        double sx = -Math.sin(angle), sy = Math.cos(angle) * Math.cos(tilt), sz = Math.cos(angle) * Math.sin(tilt);
        boolean night = sy < 0;
        if (night) { // the moon sits opposite
            sx = -sx;
            sy = -sy;
            sz = -sz;
        }
        float day = (float) Math.clamp(sy * 3, 0, 1) * (1 - 0.7f * level.getRainLevel(ctx.partialTick()));
        float warm = (float) Math.clamp(1 - sy * 2.5, 0, 1);
        put((float) sx, (float) sy, (float) sz, 0);
        if (!hasSky) {
            put(0, 0, 0, 0);
            put(0.12f, 0.08f, 0.07f, Config.pct("sky"));
        } else if (night) {
            put(0.08f * day, 0.11f * day, 0.18f * day, 1);
            put(0.03f, 0.05f, 0.10f, Config.pct("sky"));
        } else {
            put(1.0f * day, (0.95f - 0.35f * warm) * day, (0.88f - 0.6f * warm) * day, 1);
            put(0.45f * day + 0.03f, 0.62f * day + 0.05f, 0.95f * day + 0.10f, Config.pct("sky"));
        }

        put(Config.get("lightBounces"), Config.get("rays"), Config.get("aoRadius"), Config.pct("ao"));
        put(Config.pct("gi") * 0.7f, Config.get("shadows"), Config.pct("sunSoftness"), Config.pct("shadowStrength"));
        put(Config.get("reflections"), Config.pct("reflStrength"), Config.get("pbr"),
                Config.on("bloom") ? Config.pct("bloomStrength") : 0);
        put(Config.pct("bloomThreshold"), Config.pct("exposure"), Config.pct("saturation"), Config.get("tonemap"));
        put(Config.get("debug"), Config.pct("emissive"), Config.on("denoiser") ? Config.pct("temporal") : 0, mesher.reach);
        put(Config.get("water"), Config.pct("contrast"), Config.pct("vignette"), level.getFluidState(net.minecraft.core.BlockPos.containing(ctx.cameraX(), ctx.cameraY(),
                ctx.cameraZ())).is(net.minecraft.tags.FluidTags.WATER) ? 1 : 0);
        // wave phase (world position, wrapped to stay precise), and a shadow map that stays sharp at long range
        put(Math.floorMod(mesher.originX, 512), Math.floorMod(mesher.originZ, 512),
                (System.currentTimeMillis() % 3_600_000) / 1000f, Math.min(mesher.reach, 128));
        put(Config.pct("waves"), Config.pct("caustics"), Config.pct("godrays"), Config.pct("sss"));
        put(Config.pct("emissiveBloom"), Config.pct("waveHeight"), 0, 0);
        putWater(level, eyeX, eyeZ);
        // the same matrix without this frame's jitter, for motion vectors
        cleanViewProj.translation(-jitterX, -jitterY, 0).mul(viewProj);
        boolean cut = !historyValid || Math.abs(eyeX - prevCamera[0]) + Math.abs(eyeY - prevCamera[1])
                + Math.abs(eyeZ - prevCamera[2]) > 8;  // teleports have no motion to follow
        put(cleanViewProj);
        put(prevCleanViewProj);
        put(cut ? 1 : 0, 0, 0, 0);
        prevCleanViewProj.set(cleanViewProj);

        prevViewProj.set(viewProj);
        prevCamera[0] = eyeX;
        prevCamera[1] = eyeY;
        prevCamera[2] = eyeZ;
        historyValid = true;
    }

    /** The water simulation grid follows the camera in whole cells; swimmers and boats push on it. */
    private void putWater(ClientLevel level, double eyeX, double eyeZ) {
        double cell = 0.375;
        long x = (long) Math.floor(eyeX / cell) - 256, z = (long) Math.floor(eyeZ / cell) - 256, now = System.nanoTime();
        put((float) (x * cell - eyeX), (float) (z * cell - eyeZ), Math.clamp(x - waveX, -512, 512), Math.clamp(z - waveZ, -512, 512));
        float dt = Math.min((now - waveTime) / 1e9f, 1 / 30f);
        waveX = x;
        waveZ = z;
        waveTime = now;
        float[] pushes = new float[48];
        int count = 0;
        for (var e : level.entitiesForRendering()) {
            float speed = (float) Math.hypot(e.getX() - e.xOld, e.getZ() - e.zOld) + (float) Math.abs(e.getY() - e.yOld);
            if (count == 12 || !e.isInWater() || speed < 0.02f || Math.abs(e.getY() - 62.5) > 2
                    || Math.abs(e.getX() - eyeX) > 90 || Math.abs(e.getZ() - eyeZ) > 90) continue;
            pushes[count * 4] = (float) (e.getX() - eyeX);
            pushes[count * 4 + 1] = (float) (e.getZ() - eyeZ);
            pushes[count * 4 + 2] = Math.min(speed * 2, 0.5f);
            pushes[count * 4 + 3] = Math.max(e.getBbWidth(), 0.6f);
            count++;
        }
        put(dt, 63.5f - mesher.originY, count, Config.get("reflQuality"));
        for (float f : pushes) uniforms.putFloat(f);
    }

    private void put(float a, float b, float c, float d) {
        uniforms.putFloat(a).putFloat(b).putFloat(c).putFloat(d);
    }

    private void put(Matrix4f m) {
        m.get(uniforms.position(), uniforms);
        uniforms.position(uniforms.position() + 64);
    }

    // MetalRender exposes no public way to reach its textures or command buffer, hence the reflection.

    /** Follows wrapper fields (validation/frontend layers) until the object's class has the wanted name. */
    private static Object unwrap(Object o, String simpleName) throws ReflectiveOperationException {
        for (int depth = 0; o != null && depth < 4; depth++) {
            if (o.getClass().getSimpleName().equals(simpleName)) return o;
            Object inner = null;
            for (Class<?> c = o.getClass(); c != null && inner == null; c = c.getSuperclass()) {
                for (Field f : c.getDeclaredFields()) {
                    if (f.getName().equals("backend") || f.getName().equals("delegate")) {
                        f.setAccessible(true);
                        inner = f.get(o);
                        break;
                    }
                }
            }
            o = inner;
        }
        throw new IllegalStateException("MetalRender " + simpleName + " not found");
    }

    private static Object fieldOfType(Object o, String simpleName) throws ReflectiveOperationException {
        for (Field f : o.getClass().getDeclaredFields()) {
            f.setAccessible(true);
            Object value = f.get(o);
            if (value != null && value.getClass().getSimpleName().equals(simpleName)) return value;
        }
        throw new IllegalStateException("MetalRender " + simpleName + " not found");
    }

    private static Object call(Object o, String name, Object... args) throws ReflectiveOperationException {
        for (Method m : o.getClass().getDeclaredMethods()) {
            if (m.getName().equals(name) && m.getParameterCount() == args.length) {
                m.setAccessible(true);
                return m.invoke(o, args);
            }
        }
        throw new NoSuchMethodException(o.getClass().getName() + "." + name);
    }
}
