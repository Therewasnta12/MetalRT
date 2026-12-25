package dev.metalrt;

import com.mojang.blaze3d.audio.Channel;
import com.mojang.blaze3d.audio.ListenerTransform;
import net.minecraft.client.Minecraft;
import net.minecraft.client.sounds.ChannelAccess;
import net.minecraft.core.BlockPos;
import net.minecraft.tags.FluidTags;
import net.minecraft.world.phys.Vec3;
import org.lwjgl.openal.AL10;
import org.lwjgl.openal.AL11;
import org.lwjgl.openal.ALC10;
import org.lwjgl.openal.EXTEfx;

import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Comparator;
import java.util.List;
import java.util.stream.Stream;

/**
 * Turns the traced acoustics into OpenAL EFX settings: a low-pass filter per source for the direct path and the
 * reflections, and one EAX reverb for the room the listener is in. OpenAL keeps doing the mixing and the
 * spatialisation on its own thread; nothing here runs on it. Switched off, it does nothing at all.
 */
public final class Acoustics {
    private static final int MAX_SOURCES = 64, HEADER = 8, PER_SOURCE = 12;
    private static final int[] RAYS = { 128, 256, 512 }, SOURCES = { 16, 32, 48 }, INTERVAL = { 4, 2, 1 };

    private static final AcousticGrid GRID = new AcousticGrid();
    private static final ByteBuffer params = direct(16 + 16 + MAX_SOURCES * 16 + AcousticMaterials.COUNT * 48),
            results = direct((HEADER + MAX_SOURCES * PER_SOURCE) * 4);

    private static boolean ready, broken;
    private static int ticks;
    /** Some source or the reverb slot carries our settings. */
    private static volatile boolean applied;

    // everything below belongs to the sound thread
    private static boolean efx, pendingPass;
    private static long context;
    private static int directFilter, sendFilter, reverb, slot;
    private static List<AcousticSource> traced = List.of();
    private static Vec3 listener = Vec3.ZERO;
    private static boolean underwater;
    private static float roomSend; // reflected level at the listener, for sounds that have not been traced yet
    private static Boolean vanillaDirectional; // what Directional Audio was before we changed it
    private static final float[] room = new float[6], sentRoom = new float[6];

    // last pass, for the game test
    static volatile float gpuMillis, rt60, openness, nearestGain, nearestHf;
    static volatile int sources, occluded, passes, errors;

    private static ByteBuffer direct(int bytes) {
        return ByteBuffer.allocateDirect(bytes).order(ByteOrder.nativeOrder());
    }

    private static boolean start() {
        if (ready || broken) return ready;
        try (var in = Acoustics.class.getResourceAsStream("/acoustics.metal")) {
            if (in == null) throw new IOException("acoustics.metal missing from jar");
            String error = AcousticNative.init(new String(in.readAllBytes(), StandardCharsets.UTF_8));
            if (error != null) throw new IOException(error);
            AcousticMaterials.load();
            ready = true;
        } catch (Throwable t) {
            broken = true;
            MetalRT.LOG.error("Ray traced audio disabled", t);
        }
        return ready;
    }

    /** Client thread, every tick: read the world, then hand over to the sound thread. */
    public static void tick(ChannelAccess channels, ListenerTransform ears) {
        boolean on = Config.on("acoustics") && !MetalRT.emergency();
        Minecraft mc = Minecraft.getInstance();
        applySpatial(mc, on ? Config.get("acSpatial") : 0);
        if (on ? !start() : !ready) return;
        var level = on ? mc.level : null;
        GRID.tick(level, ears.position());
        if (!on && !applied) return; // switched off and already cleaned up
        boolean wet = level != null
                && level.getFluidState(BlockPos.containing(ears.position())).is(FluidTags.WATER);
        // a heavy pass runs less often: keep tracing near a tenth of GPU time, the renderer needs the rest
        int interval = Math.max(INTERVAL[Config.get("acQuality")], (int) Math.ceil(gpuMillis / 6));
        if (++ticks % interval != 0 && level != null) return;
        channels.executeOnChannels(stream -> {
            listener = ears.position();
            underwater = wet;
            try {
                update(stream);
            } catch (Throwable t) {
                broken = true;
                ready = false;
                MetalRT.LOG.error("Ray traced audio disabled", t);
            }
        });
    }

    /** Mode 0 leaves Minecraft's Directional Audio option alone, and gives it back if we had changed it. */
    private static void applySpatial(Minecraft mc, int mode) {
        var option = mc.options.directionalAudio();
        if (mode == 0) {
            if (vanillaDirectional == null) return;
            boolean before = vanillaDirectional;
            vanillaDirectional = null;
            if (option.get() != before) option.set(before);
        } else if (option.get() != (mode == 1)) {
            if (vanillaDirectional == null) vanillaDirectional = option.get();
            option.set(mode == 1);
        }
    }

    /** Sound reload or device change: the old filters and slot died with the old context. */
    public static void forget() {
        context = 0;
        applied = false;
        passes = 0;
    }

    private static boolean openal() {
        long current = ALC10.alcGetCurrentContext();
        if (current == 0) return false;
        if (current == context) return efx;
        context = current;
        efx = ALC10.alcIsExtensionPresent(ALC10.alcGetContextsDevice(current), "ALC_EXT_EFX");
        if (!efx) {
            MetalRT.LOG.warn("This audio device has no OpenAL EFX; ray traced audio cannot filter it");
            return false;
        }
        AL10.alGetError();
        directFilter = lowpass();
        sendFilter = lowpass();
        reverb = EXTEfx.alGenEffects();
        EXTEfx.alEffecti(reverb, EXTEfx.AL_EFFECT_TYPE, EXTEfx.AL_EFFECT_EAXREVERB);
        slot = EXTEfx.alGenAuxiliaryEffectSlots();
        Arrays.fill(sentRoom, -1);
        checkAl();
        MetalRT.LOG.info("Ray traced audio running on OpenAL EFX");
        return true;
    }

    private static int lowpass() {
        int filter = EXTEfx.alGenFilters();
        EXTEfx.alFilteri(filter, EXTEfx.AL_FILTER_TYPE, EXTEfx.AL_FILTER_LOWPASS);
        return filter;
    }

    /** Vanilla checks for AL errors after its own calls; take ours off the queue so it does not blame itself. */
    private static void checkAl() {
        int error = AL10.alGetError();
        if (error != AL10.AL_NO_ERROR && errors++ < 5) MetalRT.LOG.warn("OpenAL error {} in ray traced audio", error);
    }

    private static void update(Stream<Channel> stream) {
        if (!openal()) return;
        List<AcousticSource> live = stream.map(c -> (AcousticSource) (Object) c)
                .filter(s -> s.metalrt$position() != null).toList();
        var grid = GRID.snapshot;
        if (!Config.on("acoustics") || MetalRT.emergency() || grid == null) {
            if (applied) {
                live.forEach(Acoustics::detach);
                applied = false;
                passes = 0;
                checkAl();
            }
            pendingPass = false;
            return;
        }
        applied = true;

        // nearest first; anything beyond the budget keeps what it had
        var nearest = new ArrayList<>(live);
        nearest.sort(Comparator.comparingDouble(s -> s.metalrt$position().distanceToSqr(listener)));
        int count = Math.min(nearest.size(), SOURCES[Config.get("acQuality")]);
        List<AcousticSource> next = new ArrayList<>(nearest.subList(0, count));

        params.clear();
        position(grid, listener);
        int bounces = Config.get("acBounces");
        params.putInt(RAYS[Config.get("acQuality")]).putInt(bounces).putInt(count + 1)
                .putInt(new int[] { 0, Math.min(2, bounces), bounces }[Config.get("acReflections")]);
        position(grid, listener);
        for (AcousticSource s : next) position(grid, grid.open(s.metalrt$position(), listener));
        params.position(32 + MAX_SOURCES * 16);
        AcousticMaterials.write(params, Config.on("acMaterials"));

        // true: the previous pass (for `traced`) is in results and a pass for `next` has started
        if (AcousticNative.trace(grid.voxels(), grid.version(), params, results)) {
            if (pendingPass) apply(live);
            traced = next;
        } else if (!pendingPass) {
            traced = next;
        }
        pendingPass = true;
        checkAl();
    }

    private static void position(AcousticGrid.Snapshot grid, Vec3 at) {
        params.putFloat((float) (at.x - grid.originX())).putFloat((float) (at.y - grid.originY()))
                .putFloat((float) (at.z - grid.originZ())).putFloat(0);
    }

    private static float result(int index) {
        return results.getFloat(index * 4);
    }

    private static void apply(List<AcousticSource> live) {
        float meanFreePath = result(0), open = result(1);
        float[] absorb = { result(2), result(3), result(4) };
        float firstHit = result(5);
        gpuMillis = result(6);
        int count = Math.min((int) result(7) - 1, traced.size());
        openness = open;

        boolean reverbOn = Config.on("acReverb");
        float[] decay = new float[3];
        for (int b = 0; b < 3; b++) {
            // Eyring, with a little extra absorption for air and the clutter a block world does not model
            decay[b] = (float) Math.clamp(0.04025 * meanFreePath / -Math.log(1 - Math.min(absorb[b] + 0.06f, 0.99f)),
                    0.1, 20);
        }
        rt60 = decay[1];
        float closed = (1 - open) * (1 - open);
        float[] wanted = {
                decay[1], Math.clamp(decay[2] / decay[1], 0.1f, 2), Math.clamp(decay[0] / decay[1], 0.1f, 2),
                reverbOn ? closed * (1 - absorb[1]) : 0, Math.min(2 * firstHit / 343, 0.3f),
                Math.min(meanFreePath / 343, 0.1f) };
        for (int i = 0; i < wanted.length; i++) room[i] += (wanted[i] - room[i]) * (sentRoom[0] < 0 ? 1 : 0.35f);
        updateReverb(Math.clamp(1 - absorb[2], 0.05f, 1));

        roomSend = reverbOn ? send(HEADER) : 0;
        int blocked = 0;
        for (int i = 0; i < count; i++) {
            AcousticSource source = traced.get(i);
            if (!live.contains(source)) continue; // finished while the GPU was working
            int at = HEADER + (i + 1) * PER_SOURCE;
            float low = result(at), mid = result(at + 1), high = result(at + 2);
            if (result(at + 3) < 0.5f) blocked++;
            if (!Config.on("acOcclusion")) low = mid = high = 1;
            float eMid = result(at + 5) + result(at + 9), eHigh = result(at + 6) + result(at + 10);
            set(source, low, mid, high, reverbOn ? send(at) : 0,
                    eMid > 1e-6f ? Math.clamp(eHigh / eMid, 0, 1) : 0, 0.6f);
            if (i == 0) {
                nearestGain = source.metalrt$filter()[0];
                nearestHf = source.metalrt$filter()[1];
            }
        }
        sources = count;
        occluded = blocked;
        passes++;
    }

    private static float send(int at) {
        float low = result(at + 4) + result(at + 8), mid = result(at + 5) + result(at + 9);
        return (float) Math.min(Math.sqrt(Math.max(low, mid)) * 1.2, 1);
    }

    private static void updateReverb(float reflectedHigh) {
        float changed = 0;
        for (int i = 0; i < room.length; i++)
            changed = Math.max(changed, Math.abs(room[i] - sentRoom[i]) / (Math.abs(sentRoom[i]) + 0.05f));
        if (changed < 0.05f) return; // every change restarts part of the reverb, so leave small ones
        System.arraycopy(room, 0, sentRoom, 0, room.length);
        EXTEfx.alEffectf(reverb, EXTEfx.AL_EAXREVERB_DECAY_TIME, Math.clamp(room[0], 0.1f, 20));
        EXTEfx.alEffectf(reverb, EXTEfx.AL_EAXREVERB_DECAY_HFRATIO, Math.clamp(room[1], 0.1f, 2));
        EXTEfx.alEffectf(reverb, EXTEfx.AL_EAXREVERB_DECAY_LFRATIO, Math.clamp(room[2], 0.1f, 2));
        EXTEfx.alEffectf(reverb, EXTEfx.AL_EAXREVERB_GAIN, 0.32f);
        EXTEfx.alEffectf(reverb, EXTEfx.AL_EAXREVERB_GAINHF, reflectedHigh);
        EXTEfx.alEffectf(reverb, EXTEfx.AL_EAXREVERB_REFLECTIONS_GAIN, Math.clamp(room[3] * 0.8f, 0, 3.16f));
        EXTEfx.alEffectf(reverb, EXTEfx.AL_EAXREVERB_REFLECTIONS_DELAY, Math.clamp(room[4], 0, 0.3f));
        EXTEfx.alEffectf(reverb, EXTEfx.AL_EAXREVERB_LATE_REVERB_GAIN, Math.clamp(room[3] * 1.26f, 0, 10));
        EXTEfx.alEffectf(reverb, EXTEfx.AL_EAXREVERB_LATE_REVERB_DELAY, Math.clamp(room[5], 0, 0.1f));
        EXTEfx.alAuxiliaryEffectSloti(slot, EXTEfx.AL_EFFECTSLOT_EFFECT, reverb);
    }

    /** Band gains to low-pass pairs, smoothed, attached only when audibly different. */
    private static void set(AcousticSource source, float low, float mid, float high, float send, float sendHigh,
            float blend) {
        float gain = (float) Math.sqrt(Math.max(low, mid) * mid);
        float hf = gain > 1e-5f ? Math.min(high / gain, 1) : 0, sendHf = sendHigh;
        if (underwater) {
            gain *= 0.7f;
            hf *= 0.08f;
            sendHf *= 0.08f;
        }
        float[] target = { Math.clamp(gain, 0, 1), Math.clamp(hf, 0, 1), send, Math.clamp(sendHf, 0, 1) };
        float[] now = source.metalrt$filter(), out = target;
        if (now != null) {
            out = new float[4];
            float changed = 0;
            for (int i = 0; i < 4; i++) {
                out[i] = now[i] + (target[i] - now[i]) * blend;
                changed = Math.max(changed, Math.abs(out[i] - now[i]));
            }
            if (changed < 0.004f) return;
        }
        source.metalrt$filter(out);
        int id = source.metalrt$source();
        EXTEfx.alFilterf(directFilter, EXTEfx.AL_LOWPASS_GAIN, out[0]);
        EXTEfx.alFilterf(directFilter, EXTEfx.AL_LOWPASS_GAINHF, out[1]);
        AL10.alSourcei(id, EXTEfx.AL_DIRECT_FILTER, directFilter);
        EXTEfx.alFilterf(sendFilter, EXTEfx.AL_LOWPASS_GAIN, out[2]);
        EXTEfx.alFilterf(sendFilter, EXTEfx.AL_LOWPASS_GAINHF, out[3]);
        AL11.alSource3i(id, EXTEfx.AL_AUXILIARY_SEND_FILTER, slot, 0, sendFilter);
    }

    private static void detach(AcousticSource source) {
        if (source.metalrt$filter() == null) return;
        source.metalrt$filter(null);
        AL10.alSourcei(source.metalrt$source(), EXTEfx.AL_DIRECT_FILTER, EXTEfx.AL_FILTER_NULL);
        AL11.alSource3i(source.metalrt$source(), EXTEfx.AL_AUXILIARY_SEND_FILTER, EXTEfx.AL_EFFECTSLOT_NULL, 0,
                EXTEfx.AL_FILTER_NULL);
    }

    /**
     * Sound thread, just before a source starts: most sounds are over in a few hundred milliseconds, so they get
     * a straight-line estimate at once instead of waiting for the next GPU pass.
     */
    public static void starting(AcousticSource source) {
        var grid = GRID.snapshot;
        Vec3 at = source.metalrt$position();
        if (!ready || at == null || grid == null || !Config.on("acoustics") || !openal()) return;
        float[] gain = { 1, 1, 1 };
        if (Config.on("acOcclusion")) {
            at = grid.open(at, listener);
            Vec3 ray = at.subtract(listener);
            double manhattan = (Math.abs(ray.x) + Math.abs(ray.y) + Math.abs(ray.z)) / ray.length();
            double stride = ray.length() / Math.max(1, Math.min((int) (ray.length() * 4), 400));
            int steps = (int) Math.min(ray.length() * 4, 400);
            float[] db = new float[3];
            for (int i = 1; i < steps; i++) {
                Vec3 p = listener.add(ray.scale(i / (double) steps));
                int x = (int) Math.floor(p.x) - grid.originX(), y = (int) Math.floor(p.y) - grid.originY(),
                        z = (int) Math.floor(p.z) - grid.originZ();
                int cell = x + AcousticGrid.X * (z + AcousticGrid.Z * y);
                int voxel = grid.voxel(x, y, z), material = voxel & 15;
                if (material == AcousticMaterials.AIR || material == AcousticMaterials.WATER
                        || p.distanceToSqr(at) < 0.8 || p.distanceToSqr(listener) < 0.8) continue;
                // loss per block travelled, scaled by how much of this block is in the way, as the kernel does
                double covered = (Math.abs(ray.x) * (voxel >> 4 & 15) + Math.abs(ray.y) * (voxel >> 8 & 15)
                        + Math.abs(ray.z) * (voxel >> 12)) / (15 * manhattan * ray.length());
                for (int b = 0; b < 3; b++) db[b] += (float) (AcousticMaterials.loss(material, b) * stride * covered);
            }
            for (int b = 0; b < 3; b++) gain[b] = (float) Math.pow(10, -db[b] / 20);
        }
        applied = true;
        set(source, gain[0], gain[1], gain[2], Config.on("acReverb") ? roomSend * gain[1] : 0, 0.7f, 1);
        checkAl();
    }
}
