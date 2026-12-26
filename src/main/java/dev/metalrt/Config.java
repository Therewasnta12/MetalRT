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
    /** Changes made while a preset is chosen. They sit on top of it and are dropped when another one is picked. */
    private static final Map<String, Integer> EDITS = new LinkedHashMap<>();
    /** Index 0 is Custom: the player's own values. */
    private static final List<Map<String, Integer>> PRESETS = new ArrayList<>();
    /** What automatic quality may lower, and how far at its strongest. It never touches anything else. */
    private static final Map<String, Integer> FLOORS = Map.of("cloudQuality", 0, "fogQuality", 0, "rays", 1,
            "lightBounces", 1, "shadowQuality", 0, "precipQuality", 0);
    /** 0 leaves everything as chosen, 1 is the cheapest automatic quality goes. */
    static float relief;
    private static String section;
    /** The preset that suits this machine, chosen on first start. */
    private static int suitedPreset = 2;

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
        toggle("exclusive", "Exclusive lighting", false,
                "Ray tracing replaces vanilla light on nearby solid terrain. Needs coloured lights, bounce light and sun shadows.");
        choice("preset", "Preset", 0, "Your own settings are kept: choose Custom to get them back.",
                "Custom", "Low", "Medium", "High", "Ultra");
        toggle("autoQuality", "Automatic quality", false, "Lowers clouds, fog, rays and bounces to hold the frame rate. Never turns anything on.");
        slider("targetFps", "Frame rate to hold", 30, 120, 60, " fps", "Used by Automatic quality.");
        toggle("autoScale", "Lower ray resolution in large windows", true, "Above about 1440p, trace one step coarser. Softer effects, faster fullscreen.");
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
        toggle("emAuto", "Automatic trigger", true, "On sustained slow frames. A busy GPU that keeps up does not count.");
        slider("emFrameMs", "Slow frame time", 25, 200, 60, " ms", "Average frame time that counts as overload.");
        slider("emSustain", "Trigger after", 2, 30, 5, " s", "");
        slider("emRecover", "Recover after", 10, 300, 30, " s", "Automatic only. A quick relapse keeps it on.");

        section = "Sky";
        toggle("atmosphere", "Realistic sky", true, "Physically based air: sunsets, twilight, haze. Off shows Minecraft's sky.");
        slider("haze", "Haze in the air", 0, 300, 100, "%", "Dust and moisture. More makes sunsets softer and warmer.");
        slider("skyBright", "Sky brightness", 50, 200, 100, "%", "");
        toggle("sunGlow", "Sun and moon glow", true, "");
        toggle("sunMoon", "Sun and moon", true, "The discs in the sky; their light stays.");
        toggle("stars", "Stars", true, "");
        toggle("skyLight", "Sky lights the world", true, "Bounce light takes its colour from the sky. Needs Realistic sky.");
        toggle("aerial", "Distance fog", true, "Far land fades into the colour of the air, more so in rain, snow and fog.");
        slider("aerialStrength", "Distance haze", 0, 300, 100, "%", "");

        section = "Weather";
        choice("weather", "Weather", 0, "Auto follows the world. Others only change what you see and hear.", "Auto", "Clear", "Partly cloudy", "Overcast",
                "Light rain", "Heavy rain", "Thunderstorm", "Light snow", "Heavy snow", "Blizzard", "Fog", "Mist");
        slider("weatherIntensity", "Rain and snow amount", 10, 200, 100, "%", "");
        toggle("rain", "Rain", true, "Streaks, splashes and ripples.");
        toggle("snow", "Snowfall", true, "");
        toggle("snowCover", "Snow settles", true, "Snow builds up on open ground and melts. Only for the eye: no blocks change.");
        toggle("wet", "Wet surfaces", true, "Rain darkens the ground and leaves puddles, which dry slowly.");
        toggle("lightning", "Lightning lights the world", true, "Follows Minecraft's Hide Lightning Flashes.");
        toggle("windFx", "Wind", true, "One wind moves clouds, rain, snow and fog.");
        slider("windStrength", "Wind strength", 0, 300, 100, "%", "");
        choice("precipQuality", "Rain and snow quality", 1, "How far away drops and flakes are drawn.", "Low", "Medium", "High", "Ultra");
        slider("dayLength", "Day length", 5, 120, 20, " min", "Single player: changes the world's real clock. 20 is Minecraft's.");

        section = "Clouds";
        toggle("cloudAnim", "Moving clouds", true, "Off holds them still.");
        toggle("clouds", "Volumetric clouds", true, "Needs Realistic sky. Off removes them from the sky altogether.");
        choice("cloudQuality", "Cloud quality", 1, "Steps through each cloud.", "Low", "Medium", "High", "Ultra");
        choice("cloudRes", "Cloud resolution", 0, "Half is sharper and costs about four times as much.", "Quarter", "Half");
        slider("cloudCover", "Cloud cover", 5, 100, 45, "%", "Around this much; the weather decides.");
        slider("cloudHeight", "Cloud height", 128, 500, 210, " blocks", "");
        slider("cloudDepth", "Cloud thickness", 40, 300, 150, " blocks", "");
        slider("cloudSpeed", "Cloud speed", 0, 500, 100, "%", "");
        toggle("cloudShadows", "Cloud shadows", true, "Clouds shade land, water and fog.");
        slider("cloudShadowStrength", "Cloud shadow strength", 0, 100, 80, "%", "");

        section = "Fog";
        toggle("fog", "Volumetric fog", true, "Mist that lies low and catches the light.");
        choice("fogQuality", "Fog quality", 1, "Steps, and sun rays, per fog pixel.", "Low", "Medium", "High", "Ultra");
        slider("fogDensity", "Fog density", 0, 400, 100, "%", "Thicker at dawn and in rain.");
        slider("fogHeight", "Fog height", 4, 128, 28, " blocks", "How far it reaches above sea level.");
        toggle("fogShafts", "Ray traced god rays", true, "Sunlight through leaves and doorways. Replaces the simple light shafts.");

        section = "Global illumination";
        toggle("giOn", "Global illumination", true, "Light that bounces between blocks.");
        slider("lightBounces", "Light bounces", 0, 6, 1, "", "0 keeps only ambient occlusion, 1 stops after one bounce. From 2 on light keeps bouncing, at the same cost.");
        slider("rays", "Rays per pixel", 1, 10, 1, "", "Less noise, slower. Settled parts of the picture need only one.");
        toggle("restLight", "Rest settled light", false, "Experimental. Traces settled light less often until a nearby block, lamp or the sky changes. New light may show later.");
        slider("gi", "Bounce light strength", 0, 300, 100, "%", "");
        slider("sky", "Sky light strength", 0, 200, 40, "%", "");
        slider("emissive", "Glowing block strength", 0, 300, 100, "%", "Torches, lava, glowstone and so on.");

        section = "Colored lights";
        toggle("lamps", "Colored dynamic lights", true, "Every light source, held ones too, lights and shadows in its own colour.");
        slider("lampLimit", "Light source limit", 16, 256, 64, "", "The ones nearest you. Lower is slightly faster.");
        slider("lampShadows", "Light samples per pixel", 1, 4, 2, "", "Shadow rays towards light sources. Less noise, slower.");

        section = "Ambient occlusion";
        toggle("aoOn", "Ambient occlusion", true, "Darker corners and contact shading.");
        slider("ao", "AO strength", 0, 100, 70, "%", "");
        slider("aoRadius", "AO radius", 1, 12, 3, " blocks", "");

        section = "Shadows";
        choice("shadows", "Sun shadows", 2, "Shadow map is faster, ray traced is sharper.", "Off", "Shadow map", "Ray traced");
        slider("shadowStrength", "Shadow strength", 0, 100, 45, "%", "");
        toggle("dynamicSun", "Time-of-day shadows", true, "Off keeps the sun or moon overhead.");
        toggle("mfxDenoise", "MetalFX denoiser", false,
                "Experimental: Apple's denoiser cleans bounce and lamp light. Uses more GPU.");
        choice("sunRes", "Shadow resolution", 0, "Sun shadows on a finer grid than the other rays: crisper edges, slower. Ray traced mode only.",
                "Same as rays", "Half", "Full");
        choice("shadowQuality", "Shadow quality", 1, "Rays across the sun's disc for soft edges (ray traced mode).",
                "Low", "Medium", "High");
        toggle("softShadows", "Soft shadows", true, "Edges blur with distance, as from the real sun. Off is sharp and faster.");
        slider("sunSize", "Shadow softness", 0, 1000, 100, "%", "100% is the real sun's apparent size. 0 is razor sharp.");
        slider("sunLight", "Sunlight intensity", 0, 300, 100, "%", "");
        slider("moonLight", "Moonlight intensity", 0, 300, 100, "%", "");
        choice("shadowRes", "Shadow map size", 1, "Only used by the shadow map mode.", "1024", "2048", "4096");
        slider("sunAngle", "Sun path tilt", 0, 60, 10, " deg", "0 is the vanilla east to west path.");

        section = "Reflections and PBR";
        toggle("reflections", "Reflections", true, "");
        toggle("water", "Water reflections", true, "Needs Reflections.");
        toggle("glassRefl", "Glass reflections", true, "Needs PBR materials.");
        toggle("reflDenoise", "Reflection denoising", true, "Off shows raw reflection rays.");
        toggle("pbr", "PBR materials", true, "Roughness and metalness guessed per block; vanilla has no PBR textures.");
        toggle("pbrPack", "PBR texture pack", false, "New textures and stronger materials for shiny and glowing blocks.");
        slider("reflStrength", "Reflection strength", 0, 300, 100, "%", "100% is physically correct.");
        choice("reflQuality", "Reflection quality", 1, "High traces reflections at twice the ray resolution. MetalFX traces like Low and upscales the result.",
                "Low", "High", "MetalFX");

        section = "Water and effects";
        slider("waveHeight", "Wave height", 0, 200, 100, "%", "Swells that collide and foam. 0 keeps water flat.");
        slider("waves", "Wave ripples", 0, 200, 100, "%", "Surface detail in reflections and light.");
        slider("waterDepth", "Water depth colour", 0, 300, 100, "%", "Deep water turns blue-green. 0 is clear.");
        slider("caustics", "Water caustics", 0, 200, 100, "%", "Moving light webs under water.");
        slider("godrays", "Light shafts", 0, 200, 60, "%", "Sun rays around skylines, when ray traced god rays are off.");
        slider("sss", "Leaf translucency", 0, 200, 100, "%", "Sunlight shining through leaves.");

        section = "Fluid physics";
        toggle("fluids", "Fluid effects", true, "Everything in this and the next two tabs.");
        choice("fluidQuality", "Simulation quality", 2, "Droplets, simultaneous impacts and range. Custom uses the particle slider.",
                "Low", "Medium", "High", "Ultra", "Custom");
        choice("splashStyle", "Splash style", 0, "Droplets, one connected ring of fluid that rises and falls back, or both.",
                "Droplets", "Ring", "Both");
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
                "Shows an in-between frame before each real one. Syncs to the display while it runs, even with VSync off; adds a little delay.");
        choice("tonemap", "Tone mapping", 0, "Soft only rolls off highlights. ACES adds film contrast.", "Off", "Soft", "ACES");
        slider("exposure", "Exposure", 25, 200, 100, "%", "");
        slider("saturation", "Saturation", 0, 200, 100, "%", "");
        slider("contrast", "Contrast", 50, 150, 100, "%", "");
        slider("vignette", "Vignette", 0, 100, 0, "%", "");
        toggle("grading", "Color grading", false, "Switches the four settings below.");
        slider("temperature", "Temperature", -100, 100, 0, "%", "Negative is cooler.");
        slider("tint", "Tint", -100, 100, 0, "%", "Negative is greener, positive more magenta.");
        slider("shadowsLift", "Shadows", -100, 100, 0, "%", "");
        slider("highlights", "Highlights", -100, 100, 0, "%", "");

        section = "Camera";
        toggle("dof", "Depth of field", false, "Blurs what you are not looking at.");
        slider("dofStrength", "Depth of field strength", 10, 200, 60, "%", "");
        toggle("motionBlur", "Motion blur", false, "");
        slider("motionStrength", "Motion blur strength", 10, 200, 50, "%", "");
        toggle("flare", "Lens flare", false, "");
        slider("grain", "Film grain", 0, 100, 0, "%", "");
        slider("fringe", "Chromatic aberration", 0, 100, 0, "%", "");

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

    static {
        PRESETS.add(Map.of());
        String off = "dof=0 motionBlur=0 grain=0 fringe=0 grading=0 ";
        PRESETS.add(preset("renderScale=2 rays=1 lightBounces=1 shadowQuality=0 reflQuality=0 denoise=2 atmosphere=1 skyLight=1 aerial=1 "
                + "clouds=1 cloudQuality=0 cloudRes=0 cloudShadows=0 fog=0 fogShafts=0 precipQuality=0 wet=1 vignette=0 tonemap=1 flare=0 " + off));
        PRESETS.add(preset("renderScale=2 rays=1 lightBounces=1 shadowQuality=1 reflQuality=1 denoise=3 atmosphere=1 skyLight=1 aerial=1 "
                + "clouds=1 cloudQuality=1 cloudRes=0 cloudShadows=1 fog=1 fogQuality=0 fogShafts=1 precipQuality=1 wet=1 vignette=0 tonemap=1 flare=0 " + off));
        PRESETS.add(preset("distance=5 renderScale=2 rays=2 lightBounces=2 shadowQuality=1 reflQuality=1 denoise=4 atmosphere=1 skyLight=1 aerial=1 "
                + "clouds=1 cloudQuality=2 cloudRes=0 cloudShadows=1 fog=1 fogQuality=1 fogShafts=1 precipQuality=2 wet=1 vignette=10 tonemap=1 flare=0 " + off));
        PRESETS.add(preset("distance=8 renderScale=1 rays=2 lightBounces=3 shadowQuality=2 reflQuality=1 denoise=4 atmosphere=1 skyLight=1 aerial=1 "
                + "clouds=1 cloudQuality=3 cloudRes=1 cloudShadows=1 fog=1 fogQuality=2 fogShafts=1 precipQuality=3 wet=1 vignette=20 tonemap=2 flare=1 "
                + "dof=0 motionBlur=0 grain=8 fringe=8 grading=1 temperature=6 shadowsLift=6"));
    }

    private static Map<String, Integer> preset(String text) {
        Map<String, Integer> map = new LinkedHashMap<>();
        for (String s : text.trim().split(" ")) map.put(s.split("=")[0], Integer.parseInt(s.split("=")[1]));
        if (!VALUES.keySet().containsAll(map.keySet())) throw new IllegalStateException("unknown setting in preset: " + text);
        return map;
    }

    /** The value on the settings screen: an edit, else the preset's, else the player's own. */
    static int chosen(String key) {
        int own = VALUES.get(key);
        if (key.equals("preset") || VALUES.get("preset") == 0) return own;
        return EDITS.getOrDefault(key, PRESETS.get(VALUES.get("preset")).getOrDefault(key, own));
    }

    /** The value to render with: the chosen one, or less while automatic quality is easing the load. */
    static int get(String key) {
        int v = chosen(key);
        Integer floor = relief > 0 ? FLOORS.get(key) : null;
        return floor == null || v <= floor ? v : Math.round(v + (floor - v) * relief);
    }

    /** What the setting is when the player has not touched it: what reset goes back to. */
    static int original(String key) {
        if (key.equals("preset")) return suitedPreset;
        int def = SETTINGS.stream().filter(s -> s.key().equals(key)).findFirst().orElseThrow().def();
        return PRESETS.get(VALUES.get("preset")).getOrDefault(key, def);
    }

    static float pct(String key) {
        return get(key) / 100f;
    }

    static boolean on(String key) {
        return get(key) != 0;
    }

    static void set(String key, int value) {
        if (key.equals("preset")) {
            if (value != VALUES.put(key, value)) EDITS.clear();
        } else if (VALUES.get("preset") != 0 && PRESETS.get(VALUES.get("preset")).containsKey(key)) {
            EDITS.put(key, value);
        } else VALUES.put(key, value);
    }

    /** Frame rate governor: slow to react, slower to give quality back, so it does not swing. */
    static void govern(float frameMillis, float gpuMillis, float seconds) {
        if (!on("autoQuality")) {
            relief = 0;
            return;
        }
        float budget = 1000f / get("targetFps");
        if (frameMillis > budget * 1.08f) relief = Math.min(1, relief + seconds * 0.2f);
        // with VSync a frame never gets shorter than the budget, so room to spare shows only in the GPU time
        else if (frameMillis < budget * 1.03f && gpuMillis < budget * 0.6f) relief = Math.max(0, relief - seconds * 0.05f);
    }

    private static Path file() {
        return FabricLoader.getInstance().getConfigDir().resolve("metalrt.json");
    }

    static void load() {
        int preset = 2;
        try {
            preset = Native.deviceTier() + 1;
        } catch (UnsatisfiedLinkError e) {  // not Apple Silicon: nothing will be drawn anyway
        }
        suitedPreset = preset;
        if (!Files.exists(file())) {
            VALUES.put("preset", preset);
            return;
        }
        // an older file knows nothing of the newer settings: those start at what suits this machine
        Map<String, Integer> suited = PRESETS.get(preset);
        for (String key : List.of("clouds", "cloudQuality", "cloudShadows", "fog", "fogQuality", "fogShafts", "precipQuality")) VALUES.put(key, suited.get(key));
        try {
            JsonObject json = new Gson().fromJson(Files.readString(file()), JsonObject.class);
            for (Setting s : SETTINGS) {
                if (json.has(s.key())) VALUES.put(s.key(), Math.clamp(json.get(s.key()).getAsInt(), s.min(), s.max()));
                if (json.has("edits") && json.getAsJsonObject("edits").has(s.key()))
                    EDITS.put(s.key(), Math.clamp(json.getAsJsonObject("edits").get(s.key()).getAsInt(), s.min(), s.max()));
            }
        } catch (IOException | RuntimeException e) {
            MetalRT.LOG.warn("Bad config, using defaults", e);
        }
    }

    static void save() {
        try {
            JsonObject json = new Gson().toJsonTree(VALUES).getAsJsonObject();
            json.add("edits", new Gson().toJsonTree(EDITS));
            Files.writeString(file(), json.toString());
        } catch (IOException e) {
            MetalRT.LOG.warn("Could not save config", e);
        }
    }
}
