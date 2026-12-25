package dev.metalrt;

import com.mojang.blaze3d.platform.NativeImage;
import net.fabricmc.fabric.api.client.gametest.v1.FabricClientGameTest;
import net.fabricmc.fabric.api.client.gametest.v1.context.ClientGameTestContext;
import net.fabricmc.fabric.api.client.gametest.v1.context.TestServerContext;
import net.fabricmc.fabric.api.client.gametest.v1.context.TestSingleplayerContext;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;

/** Sky, weather and camera effects. METALRT_CINE=weather, scenes, toggles, close or time ./gradlew runClientGameTest. */
public class CineGameTest implements FabricClientGameTest {
    /** Setting, the value that switches it, and what must be on for it to show; the picture has to change. */
    private static final String[] TOGGLES = { "atmosphere=0", "clouds=0", "sunGlow=0", "aerial=0", "fog=0", "fogShafts=0", "skyLight=0",
            "cloudShadows=0", "giOn=0", "lightBounces=1", "aoOn=0", "softShadows=0", "shadows=0", "reflections=0", "water=0", "glassRefl=0",
            "reflDenoise=0", "waterDepth=0", "emissive=0", "bloom=0", "tonemap=2", "vignette=100", "grain=100", "fringe=100", "dof=1",
            "flare=1", "grading=1 temperature=80", "grading=1 tint=80", "grading=1 shadowsLift=80", "grading=1 highlights=80",
            "cloudQuality=0", "cloudQuality=3", "fogQuality=0", "fogQuality=3", "cloudRes=1", "haze=300", "motionBlur=1", "frameGen=1",
            "aaMode=1", "enabled=0", "preset=1", "preset=4" };

    @Override
    public void runTest(ClientGameTestContext context) {
        String mode = System.getenv("METALRT_CINE");
        if (mode == null) return;
        checkConfig();
        Config.set("preset", 0);
        apply("atmosphere=1 clouds=1 cloudQuality=1 fog=1 fogQuality=1 cloudShadows=1 fogShafts=1");
        context.getInput().resizeWindow(1280, 720);
        context.runOnClient(mc -> mc.options.renderDistance().set(8));
        net.fabricmc.fabric.api.client.gametest.v1.world.TestWorldSave save = null;
        try (TestSingleplayerContext world = context.worldBuilder().setUseConsistentSettings(false)
                .adjustSettings(s -> s.setSeed("8675309")).create()) {
            var server = world.getServer();
            if (mode.equals("weather")) {
                weather(context, server);
                save = world.getWorldSave();
            } else {
            run(server, "gamemode spectator @a", "gamerule minecraft:advance_time false", "gamerule minecraft:advance_weather false",
                    "weather clear", "time set 6000", "tp @a 0 110 0 0 25");
            context.waitTicks(150);
            run(server, "execute positioned 0 0 14 positioned over world_surface run fill ~-8 ~-1 ~-4 ~8 ~-1 ~8 minecraft:water",
                    "execute positioned 0 0 24 positioned over world_surface run fill ~-6 ~ ~ ~-2 ~5 ~ minecraft:iron_block",
                    "execute positioned 0 0 24 positioned over world_surface run fill ~2 ~ ~ ~6 ~5 ~ minecraft:glass",
                    "execute positioned 0 0 20 positioned over world_surface run setblock ~8 ~ ~ minecraft:glowstone",
                    "execute positioned 0 0 0 positioned over world_surface run tp @a ~ ~9 ~ 0 12");
            context.waitTicks(250);
            switch (mode) {
                case "scenes" -> scenes(context, server);
                case "toggles" -> toggles(context, server);
                case "close" -> close(context, server);
                case "time" -> time(context, server);
                default -> throw new IllegalArgumentException(mode);
            }
            }
        }
        if (save != null) reopened(context, save);
    }

    /** Every weather in a yard with a roof, a wall, a pool and lamps; then what each switch saves, and Emergency mode. */
    private static void weather(ClientGameTestContext context, TestServerContext server) {
        run(server, "gamemode spectator @a", "gamerule minecraft:advance_time false", "gamerule minecraft:advance_weather false", "weather clear",
                "time set 4000", "tp @a 0 110 0 0 10");
        context.waitTicks(60);
        run(server, "fill -24 119 -4 24 119 40 minecraft:grass_block", "fill -3 119 0 3 119 40 minecraft:smooth_stone", "fill 5 119 4 14 119 10 minecraft:water",
                "fill 5 118 4 14 118 10 minecraft:sand", "fill -14 119 6 -6 119 14 minecraft:oak_planks", "fill -14 123 6 -6 123 14 minecraft:spruce_planks",
                "fill -14 120 14 -6 122 14 minecraft:white_concrete", "fill -14 120 6 -14 122 6 minecraft:oak_log", "fill -6 120 6 -6 122 6 minecraft:oak_log",
                "setblock -10 122 13 minecraft:glowstone", "fill 8 120 16 9 124 17 minecraft:oak_log", "fill 6 123 14 11 126 19 minecraft:oak_leaves[persistent=true]",
                "fill -2 120 24 2 123 24 minecraft:bricks", "fill 5 120 24 8 122 24 minecraft:iron_block", "fill -20 120 2 -16 120 5 minecraft:short_grass",
                "tp @a 0 124 -6 0 16");
        context.waitTicks(240);
        Weather.instant = true;
        String[] names = Config.SETTINGS.stream().filter(s -> s.key().equals("weather")).findFirst().orElseThrow().names();
        for (int i = 1; i < names.length; i++) {
            Config.set("weather", i);
            context.waitTicks(45);
            context.runOnClient(mc -> Native.profile());
            context.waitTicks(25);
            context.takeScreenshot("w" + names[i].replace(' ', '-'));
            String name = names[i];
            context.runOnClient(mc -> MetalRT.LOG.info("CINE weather [{}] {}", name, Native.profile().replace('\n', ' ')));
            check(!MetalRT.hasFailed());
        }
        Config.set("weather", 6);
        context.waitTicks(30);
        // a chosen storm throws its own lightning
        context.runOnClient(mc -> MetalRT.weather().untilStrike = 0);
        context.waitTicks(2);
        check(context.computeOnClient(mc -> {
            for (var e : mc.level.entitiesForRendering()) if (e instanceof net.minecraft.world.entity.LightningBolt) return MetalRT.weather().flash > 0;
            return false;
        }));
        context.runOnClient(mc -> {
            MetalRT.weather().strike = mc.player.position().add(-12, -4, 40);
            MetalRT.weather().flash = 1;
        });
        context.waitTicks(1);
        context.takeScreenshot("w-lightning");
        run(server, "time set 14500");
        context.waitTicks(40);
        context.takeScreenshot("w-night-rain");
        context.runOnClient(mc -> {
            MetalRT.weather().strike = mc.player.position().add(-12, -4, 40);
            MetalRT.weather().flash = 1;
        });
        context.waitTicks(1);
        context.takeScreenshot("w-night-lightning");
        run(server, "time set 12300");
        Config.set("weather", 7);
        context.waitTicks(50);
        context.takeScreenshot("w-snow-sunset");

        // a switch must stop the work, not hide it
        Config.set("weather", 5);
        for (String off : new String[] { "rain=0 wet=0", "clouds=0 cloudShadows=0", "cloudShadows=0", "fog=0", "emergency=1" }) {
            java.util.Map<String, Integer> was = new java.util.HashMap<>();
            for (String c : off.split(" ")) was.put(c.split("=")[0], Config.chosen(c.split("=")[0]));
            apply(off);
            context.waitTicks(20);
            context.runOnClient(mc -> Native.profile());
            context.waitTicks(20);
            String ran = context.computeOnClient(mc -> Native.profile());
            MetalRT.LOG.info("CINE off [{}] {}", off, ran.replace('\n', ' '));
            if (Native.PROFILE) for (String kernel : switch (off) {
                case "rain=0 wet=0" -> new String[] { "precipKernel", "roofKernel" };
                case "clouds=0 cloudShadows=0" -> new String[] { "cloudKernel", "cloudShadowKernel" };
                case "cloudShadows=0" -> new String[] { "cloudShadowKernel" };
                case "fog=0" -> new String[] { "fogKernel" };
                default -> new String[] { "precipKernel", "roofKernel", "cloudKernel", "cloudShadowKernel", "fogKernel", "skyKernel", "skyMapKernel", "skyViewKernel" };
            }) if (ran.contains(kernel)) throw new AssertionError(kernel + " still runs with " + off);
            if (off.startsWith("emergency")) context.takeScreenshot("w-emergency");
            was.forEach(Config::set);
        }
        context.waitTicks(80);
        context.takeScreenshot("w-after-emergency");
        check(context.computeOnClient(mc -> MetalRT.ownsSky()) && !MetalRT.hasFailed());

        // gradual: snow builds up while it falls, then melts
        Weather.instant = false;
        Config.set("weather", 9);
        context.waitTicks(200);
        float some = MetalRT.weather().snowCover;
        context.takeScreenshot("w-snow-building");
        context.waitTicks(60);
        check(some > 0 && some < 1 && MetalRT.weather().snowCover > some);
        // a chosen weather must not reach the world itself, and the clock must
        check(!server.computeOnServer(s -> s.overworld().isRaining()));
        Config.set("weather", 0);
        Config.set("dayLength", 5);
        run(server, "gamerule minecraft:advance_time true");
        context.waitTicks(10);
        check(Math.abs(pace(context, server) - 160) < 30);
    }

    /** The speed of the clock is saved with a world: ours must come back on joining and be gone once switched off. */
    private static void reopened(ClientGameTestContext context, net.fabricmc.fabric.api.client.gametest.v1.world.TestWorldSave save) {
        for (int minutes : new int[] { 5, 20 }) {
            Config.set("dayLength", minutes);
            try (TestSingleplayerContext world = save.open()) {
                context.waitTicks(20);
                check(Math.abs(pace(context, world.getServer()) - 40 * 20 / minutes) < 30);
            }
        }
    }

    private static long pace(ClientGameTestContext context, TestServerContext server) {
        long before = server.computeOnServer(s -> s.overworld().getOverworldClockTime());
        context.waitTicks(40);
        long passed = server.computeOnServer(s -> s.overworld().getOverworldClockTime()) - before;
        MetalRT.LOG.info("CINE clock: {} in 40 ticks", passed);
        return passed;
    }

    private static void scenes(ClientGameTestContext context, TestServerContext server) {
        look(server, 0, 12);
        shot(context, server, "noon", 6000);
        look(server, 90, -5);  // west, where the sun sets
        shot(context, server, "golden", 11600);
        shot(context, server, "sunset", 12500);
        shot(context, server, "dusk", 13000);
        look(server, 0, 12);
        shot(context, server, "sunset-land", 12300);
        look(server, -90, -20);
        shot(context, server, "night", 15000);
        look(server, 0, 12);
        shot(context, server, "night-land", 18000);
        run(server, "weather rain");
        context.waitTicks(150);
        shot(context, server, "rain", 6000);
        run(server, "weather clear");
        Weather.instant = true;
        Config.set("weather", 11);
        shot(context, server, "mist", 500);
        Config.set("weather", 10);
        shot(context, server, "fog", 500);
        Config.set("weather", 0);
        Weather.instant = false;
        context.waitTicks(150);
        run(server, "execute as @a at @s run tp @s ~ 420 ~ 90 25");
        context.waitTicks(100);
        shot(context, server, "above", 10500);
        run(server, "execute positioned 0 0 14 positioned over world_surface run fill ~-4 ~-8 ~-4 ~4 ~-1 ~4 minecraft:water",
                "execute positioned 0 0 14 positioned over world_surface run tp @a ~ ~-4 ~ 0 -30");
        context.waitTicks(60);
        shot(context, server, "underwater", 6000);
        run(server, "execute in minecraft:the_nether run tp @a 0 70 0 0 10");
        context.waitTicks(150);
        shot(context, server, "nether", 6000);
        Config.set("enabled", 0);
        shot(context, server, "nether-off", 6000);
        Config.set("enabled", 1);
        run(server, "execute in minecraft:the_end run tp @a 0 90 60 180 10");
        context.waitTicks(150);
        shot(context, server, "end", 6000);
    }

    /** A yard with corners, lamps, glass and shade, for what a landscape hardly shows. */
    private static final String[] CLOSE = { "cloudShadows=0", "giOn=0", "lightBounces=1", "aoOn=0", "softShadows=0", "glassRefl=0",
            "reflDenoise=0", "emissive=0", "bloom=0", "wet=0" };

    private static void close(ClientGameTestContext context, TestServerContext server) {
        run(server, "fill -20 199 0 20 199 40 minecraft:smooth_stone", "fill -8 200 16 8 206 16 minecraft:red_wool",
                "fill -8 206 8 8 206 16 minecraft:oak_planks", "fill -8 200 8 -8 206 16 minecraft:white_wool",
                "setblock 3 200 14 minecraft:glowstone", "fill 5 200 9 8 203 9 minecraft:glass", "fill -4 200 12 -3 202 13 minecraft:iron_block",
                "setblock 0 200 8 minecraft:oak_fence", "fill 10 200 12 13 204 15 minecraft:oak_leaves[persistent=true]", "tp @a 0 203 -4 0 12",
                "time set 8000");
        apply("cloudCover=70 cloudHeight=230 cloudSpeed=0");
        context.waitTicks(300);
        compare(context, CLOSE, "close");
        run(server, "weather rain");
        context.waitTicks(150);
        compare(context, new String[] { "wet=0" }, "rain");
    }

    private static void toggles(ClientGameTestContext context, TestServerContext server) {
        look(server, 60, 4);
        run(server, "time set 11700");
        apply("cloudSpeed=0 waves=0 waveHeight=0 caustics=0");  // or every picture differs from the last on its own
        context.waitTicks(150);
        compare(context, TOGGLES, "land");
        apply("preset=4");
        context.waitTicks(400);
        context.takeScreenshot("cinematic");
        Config.set("preset", 0);
    }

    private static void compare(ClientGameTestContext context, String[] changes, String place) {
        StringBuilder same = new StringBuilder();
        for (String change : changes) {
            java.util.Map<String, Integer> was = new java.util.HashMap<>();
            for (String c : change.split(" ")) was.put(c.split("=")[0], Config.chosen(c.split("=")[0]));
            Path base = context.takeScreenshot("base");
            context.waitTicks(30);
            double noise = difference(base, base = context.takeScreenshot("base"));
            apply(change);
            context.waitTicks(30);
            Path shot = context.takeScreenshot(place + "-" + change.replace('=', '-').replace(' ', '-'));
            double d = difference(base, shot);
            MetalRT.LOG.info("CINE {} difference {} noise {}", change, String.format("%.3f", d), String.format("%.3f", noise));
            if (d < noise * 1.5) same.append(change).append("; ");
            was.forEach(Config::set);
            context.waitTicks(30);
            if (MetalRT.hasFailed()) throw new AssertionError("renderer switched itself off at " + change);
        }
        MetalRT.LOG.info("CINE no visible change: {}", same);
    }

    /** GPU time with everything new on, and with each part off. */
    private static void time(ClientGameTestContext context, TestServerContext server) {
        look(server, 60, 4);
        run(server, "time set 11700");
        context.waitTicks(100);
        String off = "atmosphere=0 fog=0 tonemap=0 wet=0 waterDepth=0";
        for (String change : new String[] { off, "", "clouds=0", "fog=0", "atmosphere=0", "dof=1", "", off }) {
            java.util.Map<String, Integer> was = new java.util.HashMap<>();
            for (String c : change.split(" ")) if (!c.isEmpty()) was.put(c.split("=")[0], Config.chosen(c.split("=")[0]));
            apply(change);
            context.waitTicks(40);
            context.runOnClient(mc -> Native.profile());
            context.waitTicks(100);
            context.runOnClient(mc -> MetalRT.LOG.info("CINE time [{}] {}", change, Native.profile().replace('\n', ' ')));
            was.forEach(Config::set);
        }
    }

    /** Presets sit on top of the player's values and never replace them. */
    private static void checkConfig() {
        int preset = Config.chosen("preset");
        Config.set("preset", 0);
        Config.set("rays", 7);
        Config.set("preset", 1);
        check(Config.get("rays") == 1);
        Config.set("rays", 5);
        check(Config.get("rays") == 5);
        Config.set("preset", 3);
        check(Config.get("rays") == 2);
        Config.set("preset", 0);
        check(Config.get("rays") == 7);
        Config.set("clouds", 0);
        Config.set("cloudQuality", 3);
        Config.set("autoQuality", 1);
        for (int i = 0; i < 100; i++) Config.govern(100, 90, 0.1f);
        check(Config.get("clouds") == 0 && Config.get("cloudQuality") == 0 && Config.chosen("cloudQuality") == 3 && Config.get("rays") == 1);
        for (int i = 0; i < 300; i++) Config.govern(16.7f, 5, 0.1f);
        check(Config.get("cloudQuality") == 3 && Config.get("rays") == 7);
        Config.set("autoQuality", 0);
        Config.set("clouds", 1);
        Config.set("rays", 3);
        Config.set("preset", preset);
    }

    private static void check(boolean ok) {
        if (!ok) throw new AssertionError("check failed");
    }

    private static void shot(ClientGameTestContext context, TestServerContext server, String name, int time) {
        run(server, "time set " + time);
        context.waitTicks(70);
        context.takeScreenshot(name);
        MetalRT.LOG.info("CINE scene {} gpu {} ms", name, String.format("%.1f", Native.gpuMillis()));
        if (MetalRT.hasFailed()) throw new AssertionError("renderer switched itself off at " + name);
    }

    private static void look(TestServerContext server, int yaw, int pitch) {
        run(server, "execute as @a at @s run tp @s ~ ~ ~ " + yaw + " " + pitch);
    }

    private static void run(TestServerContext server, String... commands) {
        for (String c : commands) server.runCommand(c);
    }

    private static void apply(String changes) {
        for (String c : changes.split(" ")) if (!c.isEmpty()) Config.set(c.split("=")[0], Integer.parseInt(c.split("=")[1]));
    }

    /** Mean difference per colour channel, 0 to 255, in the 40 pixel tile that changed most. */
    private static double difference(Path a, Path b) {
        try (NativeImage x = NativeImage.read(Files.newInputStream(a)); NativeImage y = NativeImage.read(Files.newInputStream(b))) {
            long[] sums = new long[(x.getWidth() / 40 + 1) * (x.getHeight() / 40 + 1)];
            for (int j = 0; j < x.getHeight(); j += 2) for (int i = 0; i < x.getWidth(); i += 2) {
                int p = x.getPixel(i, j), q = y.getPixel(i, j);
                for (int s = 0; s < 24; s += 8) sums[j / 40 * (x.getWidth() / 40) + i / 40] += Math.abs((p >> s & 255) - (q >> s & 255));
            }
            return java.util.Arrays.stream(sums).max().getAsLong() / 1200.0;
        } catch (IOException e) {
            throw new AssertionError(e);
        }
    }
}
