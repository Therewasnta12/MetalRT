package dev.metalrt;

import com.google.gson.GsonBuilder;
import com.google.gson.JsonObject;
import net.fabricmc.loader.api.FabricLoader;
import net.minecraft.core.BlockPos;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.world.level.BlockGetter;
import net.minecraft.world.level.block.SoundType;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.BlockStateProperties;
import net.minecraft.world.level.material.FluidState;
import net.minecraft.world.phys.AABB;

import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Locale;

/**
 * How blocks sound, unrelated to how they look. Three bands: 250 Hz, 1 kHz, 4 kHz. The values can be edited in
 * config/metalrt-acoustics.json, which is written on first run.
 */
final class AcousticMaterials {
    static final int AIR = 0, STONE = 1, DEEPSLATE = 2, DIRT = 3, WOOD = 4, WOOL = 5, GLASS = 6, METAL = 7,
            LEAVES = 8, WATER = 9, ICE = 10, SAND = 11, CONCRETE = 12, COUNT = 13;

    record Material(float[] absorption, float[] reflection, float scattering, float[] loss) {
    }

    private static final String[] NAMES = { "air", "stone", "deepslate", "dirt", "wood", "wool", "glass", "metal",
            "leaves", "water", "ice", "sand", "concrete" };
    private static final Material[] TABLE = new Material[COUNT];

    private static void define(int id, float low, float mid, float high, float scattering, float lossLow, float lossMid,
            float lossHigh) {
        TABLE[id] = new Material(new float[] { low, mid, high }, new float[] { 1 - low, 1 - mid, 1 - high },
                scattering, new float[] { lossLow, lossMid, lossHigh });
    }

    static {
        define(AIR, 0, 0, 0, 0, 0, 0, 0);
        define(STONE, .02f, .03f, .05f, .35f, 18, 28, 38);
        define(DEEPSLATE, .02f, .02f, .04f, .4f, 20, 30, 40);
        define(DIRT, .15f, .25f, .45f, .5f, 14, 22, 32);
        define(WOOD, .15f, .10f, .08f, .25f, 8, 14, 20);
        define(WOOL, .25f, .65f, .75f, .6f, 6, 14, 24);
        define(GLASS, .18f, .06f, .03f, .05f, 8, 12, 16);
        define(METAL, .01f, .02f, .03f, .05f, 22, 30, 36);
        define(LEAVES, .20f, .35f, .50f, .8f, 1, 2, 4);
        define(WATER, .01f, .01f, .02f, .05f, 20, 28, 36); // loss per surface crossed
        define(ICE, .01f, .02f, .03f, .05f, 12, 18, 24);
        define(SAND, .25f, .40f, .60f, .6f, 14, 22, 34);
        define(CONCRETE, .01f, .02f, .03f, .15f, 20, 30, 40);
    }

    private static Path file() {
        return FabricLoader.getInstance().getConfigDir().resolve("metalrt-acoustics.json");
    }

    static void load() {
        var gson = new GsonBuilder().setPrettyPrinting().create();
        try {
            if (!Files.exists(file())) {
                var json = new JsonObject();
                for (int i = 1; i < COUNT; i++) json.add(NAMES[i], gson.toJsonTree(TABLE[i]));
                Files.writeString(file(), gson.toJson(json));
                return;
            }
            var json = gson.fromJson(Files.readString(file()), JsonObject.class);
            for (int i = 1; i < COUNT; i++) {
                if (!json.has(NAMES[i])) continue;
                Material m = gson.fromJson(json.get(NAMES[i]), Material.class);
                TABLE[i] = new Material(clamp(m.absorption, 1), clamp(m.reflection, 1),
                        Math.clamp(m.scattering, 0f, 1f), clamp(m.loss, 120));
            }
        } catch (IOException | RuntimeException e) {
            MetalRT.LOG.warn("Bad acoustic material file, keeping the defaults for the rest", e);
        }
    }

    private static float[] clamp(float[] values, float max) {
        return new float[] { Math.clamp(values[0], 0, max), Math.clamp(values[1], 0, max), Math.clamp(values[2], 0, max) };
    }

    /** Appends the table in shader layout: three float4 per material. */
    static void write(ByteBuffer out, boolean perMaterial) {
        for (int i = 0; i < COUNT; i++) {
            Material m = TABLE[perMaterial || i == AIR || i == WATER ? i : STONE];
            for (float f : m.absorption) out.putFloat(f);
            out.putFloat(m.scattering);
            for (float f : m.reflection) out.putFloat(f);
            out.putFloat(0);
            for (float f : m.loss) out.putFloat(f);
            out.putFloat(0);
        }
    }

    static float loss(int material, int band) {
        return TABLE[material].loss[band];
    }

    /** material | coverage x, y, z, four bits each; 0 is air. */
    static short voxel(BlockState state, BlockGetter level, BlockPos pos) {
        if (state.isAir()) return 0;
        FluidState fluid = state.getFluidState();
        var shape = state.getCollisionShape(level, pos);
        // an open door or gate stands aside; treating its thin panel as a block would seal the doorway
        boolean open = state.hasProperty(BlockStateProperties.OPEN) && state.getValue(BlockStateProperties.OPEN);
        float x = 0, y = 0, z = 0;
        if (!open) {
            for (AABB b : shape.toAabbs()) {
                x += (float) (b.getYsize() * b.getZsize());
                y += (float) (b.getXsize() * b.getZsize());
                z += (float) (b.getXsize() * b.getYsize());
            }
        }
        if (x + y + z == 0) return fluid.isEmpty() ? 0 : (short) (WATER | 0xFFF0);
        return (short) (classify(state) | level(x) << 4 | level(y) << 8 | level(z) << 12);
    }

    private static int level(float coverage) {
        return Math.round(Math.min(coverage, 1) * 15);
    }

    private static int classify(BlockState state) {
        String name = BuiltInRegistries.BLOCK.getKey(state.getBlock()).getPath().toLowerCase(Locale.ROOT);
        // names first: these share a sound type with something that behaves quite differently
        if (name.contains("concrete") && !name.contains("powder") || name.contains("terracotta")) return CONCRETE;
        if (name.endsWith("ice")) return ICE;
        if (name.contains("leaves")) return LEAVES;
        if (name.contains("deepslate")) return DEEPSLATE;
        if (name.contains("glass")) return GLASS;
        if (name.contains("wool") || name.contains("carpet") || name.endsWith("_bed")) return WOOL;
        SoundType sound = state.getSoundType();
        if (sound == SoundType.WOOD || name.contains("planks") || name.contains("_log") || name.contains("_wood")
                || name.startsWith("oak_") || name.startsWith("spruce_") || name.startsWith("birch_")) return WOOD;
        if (sound == SoundType.METAL || name.startsWith("iron_") || name.contains("copper") || name.equals("gold_block")
                || name.contains("netherite")) return METAL;
        if (sound == SoundType.WOOL || sound == SoundType.SNOW) return WOOL;
        if (sound == SoundType.SAND || name.endsWith("sand")) return SAND;
        if (sound == SoundType.GRAVEL || sound == SoundType.GRASS || name.contains("dirt") || name.contains("mud"))
            return DIRT;
        return STONE;
    }
}
