package dev.metalrt;

import com.google.gson.Gson;
import com.google.gson.JsonObject;
import net.fabricmc.loader.api.FabricLoader;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/** Every setting is an int; the table below drives the file, the screen and the shader values. */
final class Config {
    /** names != null means a named choice, unit is appended to sliders. */
    record Setting(String section, String key, String label, int min, int max, int def, String unit, String[] names, String help) {
        boolean isToggle() {
            return names == null && min == 0 && max == 1;
        }
    }

    static final List<Setting> SETTINGS = new ArrayList<>();
    private static final Map<String, Integer> VALUES = new LinkedHashMap<>();
    private static String section;

    private static void toggle(String key, String label, boolean def, String help) {
        add(key, label, 0, 1, def ? 1 : 0, "", null, help);
    }

    private static void slider(String key, String label, int min, int max, int def, String unit, String help) {
        add(key, label, min, max, def, unit, null, help);
    }

    private static void choice(String key, String label, int def, String help, String... names) {
        add(key, label, 0, names.length - 1, def, "", names, help);
    }

    private static void add(String key, String label, int min, int max, int def, String unit, String[] names, String help) {
        SETTINGS.add(new Setting(section, key, label, min, max, def, unit, names, help));
        VALUES.put(key, def);
    }

    static {
        section = "General";
        toggle("enabled", "Ray tracing", true, "Master switch.");
        choice("renderScale", "Ray resolution", 2, "Quarter is about 3x faster than Half; reflections are softer.", "Full", "Half", "Quarter");
        slider("distance", "Ray tracing distance", 2, 100, 3, " chunks", "Limited by your render distance. High values cost a lot of memory and speed.");
        choice("farRt", "Far terrain ray tracing", 0, "Ray trace MetalRender's far terrain too. Costs memory and speed.",
                "Ask", "On", "Off");
        slider("farDistance", "Far terrain RT distance", 16, 192, 64, " chunks", "");
        toggle("f3", "Show info in F3", true, "");
        choice("debug", "Debug view", 0, "Show one layer of the effect.",
                "Off", "Ambient occlusion", "Bounce light", "Sun shadow", "Reflections", "Normals", "Materials",
                "Interpolated frame", "Colored lights");
        toggle("emergency", "Emergency Mode", false, "Stops all ray tracing and effects until you switch it off.");
        toggle("emAuto", "Automatic trigger", true, "On sustained slow frames, or high GPU/CPU load with high memory use.");
        slider("emFrameMs", "Slow frame time", 25, 200, 60, " ms", "Average frame time that counts as overload.");
        slider("emLoad", "GPU or CPU load", 50, 100, 90, "%", "Counts only together with the memory limit.");
        slider("emRam", "Memory limit", 1, 32, 3, " GB", "All of Minecraft, MetalRender included.");
        slider("emSustain", "Trigger after", 2, 30, 5, " s", "");
        slider("emRecover", "Recover after", 10, 300, 30, " s", "Automatic only. A quick relapse keeps it on.");

        section = "Global illumination";
        slider("lightBounces", "Light bounces", 0, 6, 1, "", "0 keeps only ambient occlusion, 1 stops after one bounce. From 2 on light keeps bouncing, at the same cost.");
        slider("rays", "Rays per pixel", 1, 10, 1, "", "Less noise, slower. Settled parts of the picture need only one.");
        slider("gi", "Bounce light strength", 0, 300, 100, "%", "");
        slider("sky", "Sky light strength", 0, 200, 40, "%", "");
        slider("emissive", "Glowing block strength", 0, 300, 100, "%", "Torches, lava, glowstone and so on.");

        section = "Colored lights";
        toggle("lamps", "Colored dynamic lights", true, "Every light source, held ones too, lights and shadows in its own colour.");
        slider("lampLimit", "Light source limit", 16, 256, 64, "", "The ones nearest you. Lower is slightly faster.");
        slider("lampShadows", "Light samples per pixel", 1, 4, 2, "", "Shadow rays towards light sources. Less noise, slower.");

        section = "Ambient occlusion";
        slider("ao", "AO strength", 0, 100, 70, "%", "");
        slider("aoRadius", "AO radius", 1, 12, 3, " blocks", "");

        section = "Shadows";
        choice("shadows", "Sun shadows", 2, "Shadow map is faster, ray traced is sharper.", "Off", "Shadow map", "Ray traced");
        slider("shadowStrength", "Shadow strength", 0, 100, 45, "%", "");
        toggle("dynamicSun", "Time-of-day shadows", true, "Off keeps the sun or moon overhead.");
        choice("shadowQuality", "Shadow quality", 1, "Rays across the sun's disc for soft edges (ray traced mode).",
                "Low", "Medium", "High");
        slider("sunSize", "Shadow softness", 0, 1000, 100, "%", "100% is the real sun's apparent size. 0 is razor sharp.");
        slider("sunLight", "Sunlight intensity", 0, 300, 100, "%", "");
        slider("moonLight", "Moonlight intensity", 0, 300, 100, "%", "");
        choice("shadowRes", "Shadow map size", 1, "Only used by the shadow map mode.", "1024", "2048", "4096");
        slider("sunAngle", "Sun path tilt", 0, 60, 10, " deg", "0 is the vanilla east to west path.");

        section = "Reflections and PBR";
        toggle("reflections", "Reflections", true, "");
        toggle("water", "Water reflections", true, "Needs Reflections.");
        toggle("pbr", "PBR materials", true, "Roughness and metalness guessed per block; vanilla has no PBR textures.");
        toggle("pbrPack", "PBR texture pack", false, "New textures and stronger materials for shiny and glowing blocks.");
        slider("reflStrength", "Reflection strength", 0, 300, 100, "%", "100% is physically correct.");
        choice("reflQuality", "Reflection quality", 1, "High traces reflections at twice the ray resolution.", "Low", "High");

        section = "Water and effects";
        slider("waveHeight", "Wave height", 0, 200, 100, "%", "Swells that collide and foam. 0 keeps water flat.");
        slider("waves", "Wave ripples", 0, 200, 100, "%", "Surface detail in reflections and light.");
        slider("caustics", "Water caustics", 0, 200, 100, "%", "Moving light webs under water.");
        slider("godrays", "Light shafts", 0, 200, 60, "%", "Sun rays around skylines; visible when facing the sun.");
        slider("sss", "Leaf translucency", 0, 200, 100, "%", "Sunlight shining through leaves.");

        section = "Fluid physics";
        toggle("fluids", "Fluid effects", true, "Everything in this and the next two tabs.");
        choice("fluidQuality", "Simulation quality", 2, "Droplets, simultaneous impacts and range. Custom uses the particle slider.",
                "Low", "Medium", "High", "Ultra", "Custom");
        slider("fluidParticles", "Maximum particles", 128, 8192, 3000, "", "Used by Custom quality only.");
        toggle("fluidLod", "Distance-based quality", true, "Fewer droplets for splashes further away.");
        slider("fluidMass", "Object mass", 25, 400, 100, "%", "Masses are estimates from type, size and material.");

        section = "Water impacts";
        toggle("waterImpact", "Water impact effects", true, "Things falling in disturb the water by mass and speed.");
        toggle("waterSplash", "Splash particles", true, "Replaces vanilla's splash particles.");
        toggle("waterRipples", "Dynamic ripples", true, "Rings that cross each other and bend reflections.");
        slider("splashPower", "Splash intensity", 0, 300, 100, "%", "Scales the impact energy that reaches the water.");
        slider("splashMax", "Maximum splash height", 1, 12, 4, " blocks", "For lava too. Approached smoothly, never passed.");
        slider("rippleTime", "Ripple duration", 1, 15, 6, " s", "");
        slider("rippleSpeed", "Ripple speed", 25, 300, 100, "%", "100% follows from wavelength and gravity.");

        section = "Lava";
        toggle("lavaImpact", "Lava impact effects", true, "Slow, heavy deformation, and steam where water meets lava.");
        toggle("lavaSplash", "Molten particles", true, "Glowing drops that cool as they fly, embers and steam.");
        toggle("lavaBubbles", "Lava bubbles", true, "");
        toggle("lavaHaze", "Heat distortion", true, "Shimmering air above lava. Not at Low quality.");
        toggle("lavaLight", "Molten lighting", true, "Splashes light their surroundings. Needs Colored dynamic lights.");
        slider("lavaPower", "Lava splash intensity", 0, 300, 100, "%", "Scales the impact energy that reaches the lava.");
        slider("lavaDeform", "Lava deformation", 0, 300, 100, "%", "How deep impacts and bubbles shape the surface.");

        section = "Bloom";
        toggle("bloom", "Bloom", true, "");
        slider("emissiveBloom", "Glowing block bloom", 0, 300, 100, "%", "Torches, lava and lamps glow.");
        slider("bloomStrength", "Bloom strength", 0, 200, 35, "%", "");
        slider("bloomThreshold", "Bloom threshold", 30, 100, 80, "%", "Brightness where glow starts.");

        section = "Image";
        toggle("antiAlias", "Anti-aliasing", true, "Smooths jagged edges.");
        choice("aaMode", "Anti-aliasing mode", 0, "TAA also calms shimmer. FXAA is cheaper and keeps no history.",
                "FXAA", "TAA");
        toggle("frameGen", "Frame interpolation", false,
                "Shows an in-between frame before each real one. Needs VSync; adds a little delay.");
        toggle("tonemap", "Filmic tonemap", false, "");
        slider("exposure", "Exposure", 25, 200, 100, "%", "");
        slider("saturation", "Saturation", 0, 200, 100, "%", "");
        slider("contrast", "Contrast", 50, 150, 100, "%", "");
        slider("vignette", "Vignette", 0, 100, 0, "%", "");

        section = "Denoiser";
        toggle("denoiser", "Ray tracing denoiser", true, "Off shows the raw rays.");
        slider("temporal", "Temporal smoothing", 0, 97, 90, "%", "Higher is smoother but trails more.");
        slider("denoise", "Spatial filter passes", 0, 5, 3, "", "");

        section = "Ray traced audio";
        toggle("acoustics", "Ray traced audio", false, "Experimental. Works even with ray tracing graphics off.");
        choice("acQuality", "Acoustic quality", 1, "Rays, sound sources and update rate.", "Low", "Medium", "High");
        choice("acReflections", "Reflection quality", 2, "Which bounces carry each sound to you.", "Off", "Early", "Full");
        slider("acBounces", "Reflection bounces", 1, 16, 8, "", "More bounces reach further around corners.");
        toggle("acOcclusion", "Sound occlusion", true, "Walls muffle; sound bends around edges.");
        toggle("acReverb", "Environmental reverb", true, "Echo that follows the size and material of the space.");
        toggle("acMaterials", "Material absorption", true, "Off treats every block as stone.");
        choice("acSpatial", "Spatial audio", 0, "Sets Minecraft's Directional Audio option.", "Minecraft", "HRTF", "Stereo");
    }

    static int get(String key) {
        return VALUES.get(key);
    }

    static float pct(String key) {
        return get(key) / 100f;
    }

    static boolean on(String key) {
        return get(key) != 0;
    }

    static void set(String key, int value) {
        VALUES.put(key, value);
    }

    private static Path file() {
        return FabricLoader.getInstance().getConfigDir().resolve("metalrt.json");
    }

    static void load() {
        if (!Files.exists(file())) return;
        try {
            JsonObject json = new Gson().fromJson(Files.readString(file()), JsonObject.class);
            for (Setting s : SETTINGS) {
                if (json.has(s.key())) set(s.key(), Math.clamp(json.get(s.key()).getAsInt(), s.min(), s.max()));
            }
        } catch (IOException | RuntimeException e) {
            MetalRT.LOG.warn("Bad config, using defaults", e);
        }
    }

    static void save() {
        try {
            Files.writeString(file(), new Gson().toJson(VALUES));
        } catch (IOException e) {
            MetalRT.LOG.warn("Could not save config", e);
        }
    }
}
