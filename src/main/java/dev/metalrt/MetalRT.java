package dev.metalrt;

import net.fabricmc.fabric.api.event.lifecycle.v1.ServerLifecycleEvents;
import net.fabricmc.fabric.api.resource.v1.ResourceLoader;
import net.fabricmc.fabric.api.resource.v1.pack.PackActivationType;
import net.fabricmc.loader.api.FabricLoader;
import com.mojang.blaze3d.pipeline.RenderTarget;
import com.mojang.blaze3d.systems.RenderSystem;
import com.mojang.blaze3d.platform.FramerateLimitTracker;
import com.pebbles_boon.metalrender.api.FrameContext;
import com.sun.management.OperatingSystemMXBean;
import com.pebbles_boon.metalrender.api.MetalRenderApi;
import com.pebbles_boon.metalrender.api.ShaderHost;
import com.mojang.blaze3d.platform.InputConstants;
import net.fabricmc.api.ClientModInitializer;
import net.fabricmc.fabric.api.client.keymapping.v1.KeyMappingHelper;
import net.minecraft.client.KeyMapping;
import net.fabricmc.fabric.api.client.event.lifecycle.v1.ClientTickEvents;
import net.minecraft.client.Minecraft;
import net.minecraft.client.gui.components.debug.DebugScreenEntries;
import net.minecraft.client.gui.components.debug.DebugScreenEntryStatus;
import net.minecraft.client.gui.screens.ConfirmScreen;
import net.minecraft.network.chat.Component;
import net.minecraft.resources.Identifier;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.renderer.state.level.CameraRenderState;
import net.minecraft.world.attribute.EnvironmentAttributes;
import net.minecraft.world.level.dimension.DimensionType;
import org.joml.Matrix4f;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import java.lang.management.ManagementFactory;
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
    private Long terrainPipeline;
    private boolean recorded, wasRecorded;
    private String shader;
    private boolean failed, historyValid;
    private int frameIndex;
    private long lastFrame;
    private long waveX, waveZ, waveTime;
    private final Matrix4f cleanViewProj = new Matrix4f(), prevCleanViewProj = new Matrix4f();
    private float jitterX, jitterY;  // in clip space, applied to the level projection this frame
    private int jitterFrame;
    private final Cinematic cine = new Cinematic();
    private long context, colorHandle;
    private boolean rendered, inserted;
    private int generated;
    static final Emergency AUTO = new Emergency();
    private static String autoReason = "";
    private boolean released;
    private int frames;
    private long sampleStart, settleUntil;
    private ClientLevel sampledLevel;

    static boolean emergency() {
        return Config.on("emergency") || AUTO.engaged;
    }

    static void toggleEmergency() {
        boolean on = !emergency();
        Config.set("emergency", on ? 1 : 0);
        if (!on) AUTO.dismiss();
        Config.save();
    }

    /** Once a second: feed the automatic trigger with what the machine is doing. */
    private void watch(Minecraft mc) {
        if (!Config.on("emAuto")) AUTO.reset();
        long now = System.nanoTime();
        var limiter = mc.getFramerateLimitTracker();
        // menus, throttling and world loading say nothing about the load of playing
        if (mc.level != sampledLevel) settleUntil = now + 15_000_000_000L;
        sampledLevel = mc.level;
        if (!Config.on("emAuto") || !Config.on("enabled") || Config.on("emergency") || failed || mc.level == null
                || mc.gui.screen() != null || mc.isPaused() || !mc.isWindowActive() || now < settleUntil
                || limiter.getThrottleReason() != FramerateLimitTracker.FramerateThrottleReason.NONE) {
            sampleStart = now;
            frames = 0;
            return;
        }
        double seconds = (now - sampleStart) / 1e9;
        if (seconds < 1) return;
        double frameMs = seconds * 1000 / Math.max(frames, 1);
        sampleStart = now;
        frames = 0;
        // a frame cap the player chose must not look like slowness
        double slow = Math.max(Config.get("emFrameMs"), 1500.0 / Math.max(limiter.getFramerateLimit(), 1));
        int gpu = Native.gpuLoad();
        double cpu = ManagementFactory.getOperatingSystemMXBean() instanceof OperatingSystemMXBean os
                ? os.getCpuLoad() * 100 : -1;
        double gb = Native.memoryBytes() / (double) (1L << 30);
        boolean was = AUTO.engaged;
        // only what the player feels counts: a GPU at 100% that keeps up is doing its job
        AUTO.step(seconds, frameMs > slow, frameMs < slow * 0.75, Config.get("emSustain"), Config.get("emRecover"));
        if (AUTO.engaged == was) return;
        settleUntil = now + 10_000_000_000L; // switching itself costs time: chunks are meshed again
        autoReason = String.format(java.util.Locale.ROOT, "%.0f ms frames, GPU %d%%, CPU %.0f%%, %.1f GB",
                frameMs, gpu, cpu, gb);
        String text = !AUTO.engaged ? "MetalRT: load is back to normal, Emergency Mode off"
                : "MetalRT Emergency Mode on (" + autoReason + ")" + (AUTO.latched ? ", stays on until switched off" : "");
        LOG.info(text);
        if (mc.player != null) mc.player.sendSystemMessage(Component.literal(text));
    }

    @Override
    public void onInitializeClient() {
        instance = this;
        Throwable missing = null;
        try {
            Native.load();
            shader = Native.shaderSource();
        } catch (Throwable t) {
            missing = t;
        }
        Config.load();  // after the library: first-time defaults depend on the graphics chip
        ResourceLoader.registerBuiltinPack(Identifier.fromNamespaceAndPath("metalrt", "pbr"),
                FabricLoader.getInstance().getModContainer("metalrt").orElseThrow(), Component.literal("MetalRT PBR blocks"),
                PackActivationType.NORMAL);
        if (missing != null) {
            LOG.error("MetalRT disabled: native library did not load (Apple Silicon only)", missing);
            return;
        }
        MetalRenderApi.setShaderHost(this);
        var f3 = DebugScreenEntries.register(Identifier.fromNamespaceAndPath("metalrt", "info"), (lines, level, a, b) -> {
            if (!Config.on("f3")) return;
            var group = Identifier.fromNamespaceAndPath("metalrt", "info");
            lines.addToGroup(group, "MetalRT: " + (failed ? "disabled, see log" : Config.on("emergency") ? "Emergency Mode (manual)"
                    : AUTO.engaged ? "Emergency Mode (auto: " + autoReason + ")" : !isActive() ? "off"
                    : String.format(java.util.Locale.ROOT, "%.1f ms GPU", Native.gpuMillis())));
            if (!isActive()) return;
            lines.addToGroup(group, "Metal 4 ray tracing, "
                    + "1/" + rayDivisor() + " ray resolution");
            if (Config.on("frameGen")) lines.addToGroup(group, "Frame interpolation: "
                    + String.format(java.util.Locale.ROOT, "%.1f ms", Native.interpMillis()));
            lines.addToGroup(group, mesher.sections + " sections, " + mesher.quads() + " quads, "
                    + Math.round(mesher.reach / 16) + " chunk reach (set to " + Config.get("distance") + ", render distance "
                    + net.minecraft.client.Minecraft.getInstance().options.getEffectiveRenderDistance() + ")");
        });
        ServerLifecycleEvents.SERVER_STOPPING.register(server -> cine.weather.restoreClock(server));
        var key = KeyMappingHelper.registerKeyMapping(
                new KeyMapping("key.metalrt.emergency", InputConstants.KEY_F8, KeyMapping.Category.MISC));
        var menuKey = KeyMappingHelper.registerKeyMapping(
                new KeyMapping("key.metalrt.settings", InputConstants.KEY_O, KeyMapping.Category.MISC));
        ClientTickEvents.END_CLIENT_TICK.register(mc -> {
            while (menuKey.consumeClick()) {
                if (mc.gui.screen() == null) mc.gui.setScreen(new SettingsScreen(null));
            }
            while (key.consumeClick()) {
                toggleEmergency();
                if (mc.player != null) mc.player.sendSystemMessage(
                        Component.literal("MetalRT Emergency Mode " + (emergency() ? "on" : "off")));
            }
            // shown with F3 without hunting for it in the debug options
            if (mc.debugEntries.getStatus(f3) == DebugScreenEntryStatus.NEVER && Config.on("f3")) {
                mc.debugEntries.setStatus(f3, DebugScreenEntryStatus.IN_OVERLAY);
            }
            if (mc.gui.screen() == null) applyPack(mc);
            watch(mc);
            if (!emergency()) released = false;
            if (!isActive()) {
                mesher.tick(null, null);
                Fluids.clear();
                historyValid = false;
                if (emergency() && !released) released = Native.release();
            } else if (mc.player != null) {
                long start = System.nanoTime();
                mesher.tick(mc.level, mc.player.blockPosition());
                Native.timed("cpu.mesher.tick", start);
                start = System.nanoTime();
                Fluids.tick(mc.level, mc.player, mesher.lamps);
                Native.timed("cpu.fluids.tick", start);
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
        return !failed && Config.on("enabled") && !emergency() && Minecraft.getInstance().level != null && MetalRenderApi.isBackendMode();
    }

    private int aaMode() {
        return Config.on("antiAlias") ? Config.get("aaMode") + 1 : 0;
    }

    /** TAA needs each frame sampled at a slightly different sub-pixel position. */
    public static Matrix4f jitter(CameraRenderState camera) {
        Matrix4f projection = camera.projectionMatrix;
        var self = instance;
        if (self == null) return projection;
        self.cine.begin(self.isActive(), self.mesher.hasScene, camera);
        self.jitterX = self.jitterY = 0;
        if (!self.isActive() || !self.mesher.hasScene || self.aaMode() != 2) return projection;
        var target = Minecraft.getInstance().gameRenderer.mainRenderTarget();
        int i = self.jitterFrame++ % 8 + 1;
        self.jitterX = (halton(i, 2) - 0.5f) * 2 / target.width;
        self.jitterY = (halton(i, 3) - 0.5f) * 2 / target.height;
        return new Matrix4f().translation(self.jitterX, self.jitterY, 0).mul(projection);
    }

    /** The finished projection, with view bobbing and nausea, that the sky has to match. */
    public static Matrix4f projection(Matrix4f m) {
        if (instance != null) instance.cine.projection.set(m);
        return m;
    }

    /** True while our sky replaces vanilla's: the old clouds are not drawn then. */
    public static boolean ownsSky() {
        return instance != null && instance.cine.sky && instance.isActive();
    }

    /** True while we draw rain and snow, so the old curtains are not drawn. */
    public static boolean ownsWeather() {
        return instance != null && instance.isActive() && instance.mesher.hasScene && instance.cine.falling;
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
        self.frames++;
        boolean ready = self.rendered && interpolating();
        self.rendered = false;
        if (!ready || Config.get("debug") == 7) return;
        try {
            self.flush();
            self.inserted = Native.interpolate(self.context, self.colorHandle);
            if (self.inserted) self.generated++;
        } catch (ReflectiveOperationException e) {
            self.fail(e.toString());
        }
    }

    /** MetalRender drops about half of the extra frames without VSync, so it keeps it on while they are made. */
    public static boolean interpolating() {
        return instance != null && Config.on("frameGen") && instance.isActive() && Minecraft.getInstance().gui.screen() == null;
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
        recorded = false;
    }

    /** Exclusive lighting: the terrain is drawn by a pipeline that lets the composite take vanilla's light out. */
    @Override
    public long terrainPipelineOverride(int pass) {
        if (pass != PASS_OPAQUE || !Config.on("exclusive") || !Config.on("lamps") || !Config.on("giOn")
                || Config.get("shadows") == 0
                || !mesher.hasScene || !isActive()) return 0;
        try {
            if (terrainPipeline == null) terrainPipeline = Native.terrainPipeline(colorTexture(), Native.recordSource());
            return terrainPipeline;
        } catch (Throwable t) {
            terrainPipeline = 0L;  // MetalRender's own pipeline stays in use
            LOG.error("MetalRT exclusive lighting unavailable", t);
            return 0;
        }
    }

    @Override
    public void onTerrainEncoder(long encoder, int pass, int width, int height) {
        if (pass != PASS_OPAQUE || terrainPipelineOverride(pass) == 0) return;
        try {
            Native.bindRecord(encoder, colorTexture());
            recorded = true;
        } catch (ReflectiveOperationException e) {
            fail(e.toString());
        }
    }

    private static long colorTexture() throws ReflectiveOperationException {
        Object color = unwrap(Minecraft.getInstance().gameRenderer.mainRenderTarget().getColorTexture(), "MetalTexture");
        return (long) call(color, "handle");
    }

    @Override
    public void onFrameEnd() {
        if (frame == null || !mesher.hasScene || !isActive()) return;
        try {
            render(frame);
        } catch (Throwable t) {
            fail(t.toString());
            LOG.error("MetalRT render failed", t);
        }
        frame = null;
    }

    public static void sectionChanged(int x, int y, int z) {
        if (instance != null) instance.mesher.changed(x, y, z);
    }

    static Weather weather() {
        return instance.cine.weather;
    }

    public static boolean replacesSplash() {
        return Fluids.replacesSplash();
    }

    public static void fizz(net.minecraft.core.BlockPos pos) {
        Fluids.fizz(pos);
    }

    static boolean hasFailed() {
        return instance == null || instance.failed;
    }

    /** True when our sky is in the picture, so vanilla's must not be drawn. */
    public static boolean paintSky() {
        var self = instance;
        if (self == null || !ownsSky()) return false;
        try {
            self.cine.fill(true);
            Object color = unwrap(Minecraft.getInstance().gameRenderer.mainRenderTarget().getColorTexture(), "MetalTexture");
            Object encoder = fieldOfType(unwrap(RenderSystem.getDevice(), "MetalDeviceBackend"), "MetalCommandEncoderBackend");
            call(encoder, "flushPendingClears", color);
            call(encoder, "endEncoder");
            call(encoder, "flush");
            String error = Native.paintSky((long) call(encoder, "ctx"), (long) call(color, "handle"), self.cine.buffer,
                    Config.get("cloudRes") == 0 ? 4 : 2, self.shader);
            call(encoder, "invalidateBindings");
            if (error == null) return self.cine.painted = true;
            self.fail(error);
        } catch (Throwable t) {
            self.fail(t.toString());
            LOG.error("MetalRT sky failed", t);
        }
        return false;
    }

    private void fail(String why) {
        failed = true;
        cine.sky = false;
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

        long start = System.nanoTime();
        if (lastFrame != 0) Native.timed("frame.interval", lastFrame);
        lastFrame = start;
        cine.fill(false);
        fillUniforms(ctx, mc.level);
        Native.timed("cpu.uniforms", start);
        start = System.nanoTime();
        entities.collect(ctx.partialTick(), mesher.originX, mesher.originY, mesher.originZ);
        Native.timed("cpu.entities", start);
        Fluids.send(mesher.originX, mesher.originY, mesher.originZ);
        String error = Native.render(context, (long) call(color, "handle"), (long) call(depth, "handle"), uniforms,
                uniforms.position(), cine.buffer, rayDivisor(), 1024 << Config.get("shadowRes"),
                Config.on("denoiser") ? Config.get("denoise") : 0, Config.on("reflDenoise"),
                Config.on("bloom"), aaMode(), Config.on("frameGen") || Config.get("debug") == 7, shader,
                new int[] {0, 2, 1}[Config.get("sunRes")]);
        this.context = context;
        colorHandle = (long) call(color, "handle");
        rendered = true;
        call(encoder, "invalidateBindings");
        if (error != null) fail(error);
    }

    /** Ray cost grows with the window: past about 1440p a step coarser keeps it in hand. */
    private static int rayDivisor() {
        int scale = Config.get("renderScale");
        var target = Minecraft.getInstance().gameRenderer.mainRenderTarget();
        boolean large = Config.on("autoScale") && (long) target.width * target.height > 3_800_000;
        return large ? new int[] {2, 3, 6}[scale] : 1 << scale;
    }

    private ClientLevel prevLevel;
    private double prevSun;

    private void fillUniforms(FrameContext ctx, ClientLevel level) {
        // not ctx.projection(): that lacks bobbing, hurt tilt and jitter, which the terrain is drawn with
        viewProj.set(cine.projection).mul(new Matrix4f().set(ctx.modelView()));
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
        Sun sun = sun(level, ctx.partialTick());
        // sleeping, /time or a portal: shadows from another sun must not be blended in
        // the clock angle, not the light direction: that flips at every dusk and matches between noon and midnight
        if (level != prevLevel || Math.abs(Math.IEEEremainder(sun.clock - prevSun, Math.PI * 2)) > 0.06) historyValid = false;
        if (recorded != wasRecorded) historyValid = false;  // never blend the two kinds of lighting
        wasRecorded = recorded;
        prevLevel = level;
        prevSun = sun.clock;

        put((float) camX, (float) camY, (float) camZ, frameIndex++ & 0xffff);
        put((float) (prevCamera[0] - mesher.originX), (float) (prevCamera[1] - mesher.originY),
                (float) (prevCamera[2] - mesher.originZ), historyValid ? 0 : 1);

        put((float) sun.x, (float) sun.y, (float) sun.z, sun.night ? 1 : 0);
        put(sun.r, sun.g, sun.b, sun.present ? 1 : 0);
        put(sun.skyR, sun.skyG, sun.skyB, Config.pct("sky"));

        boolean gi = Config.on("giOn"), soft = Config.on("softShadows");
        put(gi ? Config.get("lightBounces") : 0, Config.get("rays"), Config.get("aoRadius"), Config.on("aoOn") ? Config.pct("ao") : 0);
        put(gi ? Config.pct("gi") * 0.7f : 0, Config.get("shadows"), soft ? Config.pct("sunSize") : 0, Config.pct("shadowStrength"));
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
        put(Config.pct("emissiveBloom"), Config.pct("waveHeight"),
                soft ? new int[] {1, 4, 8}[Config.get("shadowQuality")] : 1, 0);
        putWater(level, eyeX, eyeZ);
        // the same matrix without this frame's jitter, for motion vectors
        cleanViewProj.translation(-jitterX, -jitterY, 0).mul(viewProj);
        boolean cut = !historyValid || Math.abs(eyeX - prevCamera[0]) + Math.abs(eyeY - prevCamera[1])
                + Math.abs(eyeZ - prevCamera[2]) > 8;  // teleports have no motion to follow
        put(cleanViewProj);
        put(prevCleanViewProj);
        put(cut ? 1 : 0, Math.floorMod(mesher.originX, 1024), mesher.originY, Math.floorMod(mesher.originZ, 1024));
        int lamps = Config.on("lamps") ? Lamps.update(level, mesher.lamps, ctx.partialTick(), eyeX, eyeY, eyeZ,
                mesher.originX, mesher.originY, mesher.originZ) : 0;
        // reflections reuse last frame's picture, unless grading it twice would add up
        boolean ungraded = Config.get("exposure") == 100 && Config.get("saturation") == 100 && Config.get("contrast") == 100
                && Config.get("vignette") == 0 && !cine.filmed;
        put(lamps, Config.get("lampShadows"), Lamps.reach, ungraded ? 1 : 0);
        var probe = Minecraft.getInstance().gameRenderer.mainCamera().attributeProbe();
        put(probe.getValue(EnvironmentAttributes.SKY_LIGHT_COLOR, ctx.partialTick()),
                probe.getValue(EnvironmentAttributes.SKY_LIGHT_FACTOR, ctx.partialTick()));
        put(probe.getValue(EnvironmentAttributes.BLOCK_LIGHT_TINT, ctx.partialTick()), 1);
        put(probe.getValue(EnvironmentAttributes.AMBIENT_LIGHT_COLOR, ctx.partialTick()), 1);
        put(Config.get("restLight"), Config.get("glassRefl"), Config.pct("waterDepth"), Config.get("reflDenoise"));
        put(Config.on("mfxDenoise") ? 1 : 0, recorded ? 1 : 0, 0, 0);
        prevCleanViewProj.set(cleanViewProj);

        prevViewProj.set(viewProj);
        prevCamera[0] = eyeX;
        prevCamera[1] = eyeY;
        prevCamera[2] = eyeZ;
        historyValid = true;
    }

    /** The light in the sky: sun or moon direction and colour, and what rays that escape the world see. */
    private record Sun(double x, double y, double z, double clock, boolean night, boolean present, float r, float g, float b,
                       float skyR, float skyG, float skyB) {
    }

    private Sun sun(ClientLevel level, float partialTick) {
        var probe = Minecraft.getInstance().gameRenderer.mainCamera().attributeProbe();
        var type = level.dimensionType();
        // Nether and End have no sun or moon: escaping rays see their fog colour
        if (!type.hasSkyLight() || type.skybox() != DimensionType.Skybox.OVERWORLD) {
            var fog = probe.getValue(EnvironmentAttributes.FOG_COLOR, partialTick);
            return new Sun(0, 1, 0, 0, false, false, 0, 0, 0, fog.x(), fog.y(), fog.z());
        }
        // the angles vanilla draws the sun and moon with: -sin is east (+X), cos is up
        double sunAt = Math.toRadians(probe.getValue(EnvironmentAttributes.SUN_ANGLE, partialTick));
        boolean night = Math.cos(sunAt) <= 0;
        double angle = night ? Math.toRadians(probe.getValue(EnvironmentAttributes.MOON_ANGLE, partialTick)) : sunAt;
        double tilt = Math.toRadians(Config.get("sunAngle"));
        double x = -Math.sin(angle), y = Math.cos(angle) * Math.cos(tilt), z = Math.cos(angle) * Math.sin(tilt);

        double up = Math.max(y, 0);
        if (!Config.on("dynamicSun")) {  // overhead light; colour and strength still follow the clock
            x = 0;
            y = Math.cos(tilt);
            z = Math.sin(tilt);
        }
        double clear = (1 - 0.8 * cine.weather.dull) * (1 - 0.5 * cine.weather.storm);
        // nothing at the horizon, so the hand-over from sun to moon has no jump
        double rise = Math.clamp(up / 0.05, 0, 1);
        float r, g, b;
        if (night) {
            int phase = probe.getValue(EnvironmentAttributes.MOON_PHASE, partialTick).index();
            double lit = Math.abs(4 - phase) / 4.0;  // 1 full, 0 new
            double i = rise * clear * (0.25 + 0.75 * lit) * Config.pct("moonLight");
            r = (float) (0.08 * i);
            g = (float) (0.11 * i);
            b = (float) (0.18 * i);
        } else {
            // the longer the path through the air, the more blue and green are lost: orange near the horizon
            double air = 1 / (up + 0.06) - 1 / 1.06;
            double i = rise * clear * Config.pct("sunLight");
            r = (float) (Math.exp(-0.03 * air) * i);
            g = (float) (0.95 * Math.exp(-0.08 * air) * i);
            b = (float) (0.88 * Math.exp(-0.16 * air) * i);
            if (cine.painted) {  // the same air the sky is made of, and the same adapted eye
                double[] c = Cinematic.sunlight(up);
                r = (float) (c[0] * i);
                g = (float) (c[1] * i);
                b = (float) (c[2] * i);
            }
        }
        var sky = probe.getValue(EnvironmentAttributes.SKY_COLOR, partialTick);
        // a floor of night glow, or escaping rays see pure black
        return new Sun(x, y, z, sunAt, night, true, r, g, b,
                Math.max(sky.x(), 0.03f), Math.max(sky.y(), 0.05f), Math.max(sky.z(), 0.10f));
    }

    /** The water simulation grid follows the camera in whole cells; swimmers and boats push on it. */
    private void putWater(ClientLevel level, double eyeX, double eyeZ) {
        double cell = 0.5;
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

    private void put(org.joml.Vector3fc color, float scale) {
        put(color.x() * scale, color.y() * scale, color.z() * scale, 0);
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

    /** o == null calls one of MetalRender's native functions. */
    static Object call(Object o, String name, Object... args) throws ReflectiveOperationException {
        Class<?> type = o != null ? o.getClass() : Class.forName("com.pebbles_boon.metalrender.backend.metal.MetalNative");
        for (Method m : type.getDeclaredMethods()) {
            if (m.getName().equals(name) && m.getParameterCount() == args.length) {
                m.setAccessible(true);
                return m.invoke(o, args);
            }
        }
        throw new NoSuchMethodException(type.getName() + "." + name);
    }
}
