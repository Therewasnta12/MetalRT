package dev.metalrt;

import net.fabricmc.fabric.api.client.gametest.v1.FabricClientGameTest;
import net.fabricmc.fabric.api.client.gametest.v1.context.ClientGameTestContext;
import net.fabricmc.fabric.api.client.gametest.v1.context.TestServerContext;
import net.fabricmc.fabric.api.client.gametest.v1.context.TestSingleplayerContext;

/** Per-pass GPU timings on seeded terrain. Run with METALRT_PROFILE=1 ./gradlew runClientGameTest --no-daemon. */
public class BenchGameTest implements FabricClientGameTest {
    /** The settings the timings are taken at; each row changes one of them and puts it back. */
    private static final String BASE = "emAuto=0 renderScale=2 distance=10 farRt=2 rays=3 lightBounces=3 gi=100 ao=70 shadows=2 shadowQuality=0 "
            + "reflections=1 water=1 pbr=1 reflQuality=1 reflStrength=164 bloom=1 antiAlias=1 aaMode=0 frameGen=0 tonemap=1 "
            + "denoiser=1 temporal=97 denoise=5";

    @Override
    public void runTest(ClientGameTestContext context) {
        if (System.getenv("METALRT_PROFILE") == null || System.getenv("METALRT_CINE") != null && System.getenv("METALRT_BENCH") == null) return;
        apply(BASE);
        context.getInput().resizeWindow(1708, 960);
        context.runOnClient(mc -> {
            mc.options.renderDistance().set(8);
            mc.options.enableVsync().set(false);  // or frame.interval snaps to the display
            mc.options.framerateLimit().set(260);
        });
        try (TestSingleplayerContext world = context.worldBuilder().setUseConsistentSettings(false)
                .adjustSettings(s -> s.setSeed("8675309")).create()) {
            var server = world.getServer();
            for (String c : new String[] { "gamemode spectator @a", "gamerule minecraft:advance_time false",
                    "gamerule minecraft:advance_weather false", "weather clear", "time set 3000", "tp @a 0 110 0 0 25" }) {
                server.runCommand(c);
            }
            String only = System.getenv("METALRT_BENCH");  // "hall" or "terrain" runs just that scene
            if ("hall".equals(only)) {
                hall(context, server);
                return;
            }
            if ("fluids".equals(only) || "fluid-look".equals(only)) {
                fluids(context, server);
                return;
            }
            if ("fx".equals(only)) {  // reflection qualities side by side
                buildHall(context, server);
                for (int scale : new int[] { 2, 1 })
                    for (int quality : new int[] { 0, 1, 2 }) {
                        apply("renderScale=" + scale + " reflQuality=" + quality);
                        measure(context, "scale " + scale + " reflQuality " + quality);
                        context.takeScreenshot("fx-scale" + scale + "-q" + quality);
                    }
                return;
            }
            if ("interp".equals(only)) {  // in-between frames with and without VSync, by MetalRender's own count
                buildHall(context, server);
                for (boolean full : new boolean[] { false, true })
                    for (boolean vsync : new boolean[] { true, false })
                        for (int on : new int[] { 0, 1 }) {
                            context.runOnClient(mc -> {
                                mc.options.fullscreen().set(full);
                                mc.options.enableVsync().set(vsync);
                            });
                            apply("frameGen=" + on);
                            context.waitTicks(40);
                            context.runOnClient(mc -> metalRender("nSetPresentationDiagnostics", true));
                            int before = context.computeOnClient(mc -> MetalRT.generatedFrames());
                            long start = System.nanoTime();
                            context.waitTicks(80);
                            double s = (System.nanoTime() - start) / 1e9;
                            System.out.printf("INTERP fullscreen=%b vsync=%b on=%d fps=%d generated/s=%.1f %s%n", full, vsync, on,
                                    context.computeOnClient(mc -> mc.getFps()),
                                    (context.computeOnClient(mc -> MetalRT.generatedFrames()) - before) / s,
                                    context.computeOnClient(mc -> metalRender("nPresentationReport")));
                        }
                context.runOnClient(mc -> mc.options.fullscreen().set(false));
                return;
            }
            if ("relight".equals(only)) {
                buildHall(context, server);
                relight(context, server);
                return;
            }
            if ("smoke".equals(only)) {
                smoke(context, server);
                return;
            }
            if ("matrix".equals(only)) {
                matrix(context, server);
                return;
            }
            context.waitTicks(200);
            // water, glass and metal in view, so every effect has something to do
            server.runCommand("execute positioned 0 0 14 positioned over world_surface run fill ~-8 ~-1 ~-4 ~8 ~-1 ~8 minecraft:water");
            server.runCommand("execute positioned 0 0 24 positioned over world_surface run fill ~-6 ~ ~ ~-2 ~5 ~ minecraft:iron_block");
            server.runCommand("execute positioned 0 0 24 positioned over world_surface run fill ~2 ~ ~ ~6 ~5 ~ minecraft:glass");
            server.runCommand("execute positioned 0 0 0 positioned over world_surface run tp @a ~ ~9 ~ 0 24");
            context.waitTicks(500);  // the mesher has to see every section once
            measure(context, "terrain");
            apply("renderScale=1");
            measure(context, "terrain scale 1");
            context.getInput().resizeWindow(2560, 1600);
            apply("renderScale=2");
            measure(context, "terrain 2560x1600");
            context.getInput().resizeWindow(1708, 960);
            context.waitTicks(20);
            shots(context, "terrain");
            if (System.getenv("METALRT_AB") != null) return;  // a quick shader comparison
            withoutRt(context, "terrain");
            if (only == null) hall(context, server);
            // flying: how often structures are rebuilt
            server.runCommand("tp @a 0 90 0 0 24");
            context.waitTicks(400);
            context.runOnClient(mc -> Native.profile());
            for (int i = 1; i <= 40; i++) {
                server.runCommand("execute as @a at @s run tp @s ~ ~ ~2");
                context.waitTicks(5);
            }
            report(context, "moving");
        }
    }

    /**
     * Every scene and size, METALRT_SECONDS (8) each; METALRT_ROWS is a regex of the ones wanted. Comparable between builds:
     * same seed, same cameras. METALRT_SHOTS=1 takes pictures instead, with everything that follows the clock held still.
     */
    private static void matrix(ClientGameTestContext context, TestServerContext server) {
        String wool = "white_wool", half = "renderScale=1", big = "renderScale=2";
        if (System.getenv("METALRT_SHOTS") != null) apply("waveHeight=0 waves=0 caustics=0 cloudAnim=0 windFx=0 fluids=0");
        context.waitTicks(200);
        server.runCommand("execute positioned 0 0 14 positioned over world_surface run fill ~-8 ~-1 ~-4 ~8 ~-1 ~8 minecraft:water");
        server.runCommand("execute positioned 0 0 24 positioned over world_surface run fill ~-6 ~ ~ ~-2 ~5 ~ minecraft:iron_block");
        server.runCommand("execute positioned 0 0 24 positioned over world_surface run fill ~2 ~ ~ ~6 ~5 ~ minecraft:glass");
        server.runCommand("execute positioned 0 0 0 positioned over world_surface run tp @a ~ ~9 ~ 0 24");
        context.waitTicks(500);
        row(context, "terrain quarter", big);
        row(context, "terrain half", half);
        row(context, "terrain full", "renderScale=0");
        row(context, "terrain defaults", "rays=1 lightBounces=1 denoise=3 temporal=90 shadowQuality=1 reflStrength=100 tonemap=0 lampLimit=64");
        row(context, "terrain rain", half + " weather=5");
        row(context, "terrain fog", half + " weather=10");
        row(context, "terrain taa", half + " aaMode=1");
        resize(context, 2560, 1600);
        row(context, "terrain big", big);
        resize(context, 1708, 960);
        if (wanted("terrain moving")) {
            apply(half);
            moving(context, server, "terrain moving");
            apply(big);
        }
        buildHall(context, server);
        for (String scene : new String[] { "mirrors", "water", "wool", "stone" }) {
            String[] from = switch (scene) {
                case "water" -> new String[] { "iron_block", "gold_block", "polished_andesite", "packed_ice", "red_concrete", "stone",
                        "red_stained_glass", "prismarine", "glass", "diamond_block", "ice", "copper_block", "obsidian" };
                case "wool" -> new String[] { "water" };
                case "stone" -> new String[] { wool };
                default -> new String[0];
            };
            for (String f : from) server.runCommand("fill -16 179 -16 16 193 16 " + (scene.equals("stone") ? "stone" : wool) + " replace " + f);
            context.waitTicks(100);
            for (int on = 0; on < 2; on++) row(context, scene + " half refl" + on, half + " reflections=" + on);
            if (scene.equals("wool") && System.getenv("METALRT_SHOTS") != null && wanted("wool change"))
                for (String rest : new String[] { "1", "0" }) lampChange(context, server, half + " reflections=0 restLight=" + rest, "wool-change-rest" + rest);
            resize(context, 2560, 1600);
            for (int on = 0; on < 2; on++) row(context, scene + " big refl" + on, big + " reflections=" + on);
            resize(context, 1708, 960);
        }
    }

    private static boolean wanted(String row) {
        String rows = System.getenv("METALRT_ROWS");
        return rows == null || java.util.regex.Pattern.compile(rows).matcher(row).find();
    }

    private static void resize(ClientGameTestContext context, int width, int height) {
        context.getInput().resizeWindow(width, height);
        context.waitTicks(10);
    }

    /** Measures with some settings changed, and puts them back. */
    private static void row(ClientGameTestContext context, String name, String changes) {
        if (!wanted(name)) return;
        var was = new java.util.HashMap<String, Integer>();
        for (String s : changes.split(" ")) was.put(s.split("=")[0], Config.get(s.split("=")[0]));
        apply(changes);
        context.waitTicks(changes.contains("weather") ? 400 : 80);  // history needs 32 frames; clouds and puddles longer
        if (System.getenv("METALRT_SHOTS") != null) context.takeScreenshot(name.replace(' ', '-'));
        else {
            context.runOnClient(mc -> Native.profile());
            seconds(context, () -> { });
            report(context, name);
        }
        was.forEach(Config::set);
        if (MetalRT.hasFailed()) throw new AssertionError(name + " disabled ray tracing");
    }

    private static void seconds(ClientGameTestContext context, Runnable everyTick) {
        String s = System.getenv("METALRT_SECONDS");
        for (long end = System.nanoTime() + (s == null ? 8 : Long.parseLong(s)) * 1_000_000_000L; System.nanoTime() < end; ) {
            everyTick.run();
            context.waitTicks(1);
        }
    }

    /** A steady flight that also turns. With METALRT_SHOTS: the picture in mid-flight, then the same view once it has settled. */
    private static void moving(ClientGameTestContext context, TestServerContext server, String name) {
        server.runCommand("execute positioned 0 0 0 positioned over world_surface run tp @a ~ ~9 ~-20 0 24");
        context.waitTicks(200);
        if (System.getenv("METALRT_SHOTS") == null) {
            context.runOnClient(mc -> Native.profile());
            seconds(context, () -> server.runCommand("execute as @a at @s run tp @s ~ ~ ~0.3 ~0.3 ~"));
            report(context, name);
            return;
        }
        for (int stop = 0; stop < 3; stop++) {
            for (int i = 0; i < 40; i++) {
                server.runCommand("execute as @a at @s run tp @s ~ ~ ~0.3 ~0.6 ~");
                context.waitTicks(1);
            }
            context.takeScreenshot("moving-" + stop);
            context.waitTicks(120);
            context.takeScreenshot("moving-" + stop + "-settled");
        }
    }

    /** A lamp appears in a room whose light has settled, and goes again: pictures of how fast the light follows. */
    private static void lampChange(ClientGameTestContext context, TestServerContext server, String settings, String name) {
        apply(settings);
        for (String block : new String[] { "sea_lantern", "air" }) {
            context.waitTicks(200);
            context.takeScreenshot(name + "-" + block + "-before");
            server.runCommand("setblock 0 184 6 " + block);
            int at = 0;
            for (int until : new int[] { 5, 15, 40, 200 }) {
                context.waitTicks(until - at);
                at = until;
                context.takeScreenshot(name + "-" + block + "-" + until);
            }
        }
    }

    /** Every switch still renders: none may turn ray tracing off or break the picture. */
    private static void smoke(ClientGameTestContext context, TestServerContext server) {
        buildHall(context, server);
        for (String change : new String[] { "renderScale=0", "renderScale=1", "reflections=0", "water=0", "pbr=0", "reflQuality=0", "reflQuality=2",
                "lamps=0", "lampShadows=4", "shadows=0", "shadows=1", "lightBounces=0", "lightBounces=1", "rays=10", "denoiser=0", "denoise=0",
                "aaMode=1", "frameGen=1", "antiAlias=0", "bloom=0", "exposure=150", "debug=7", "enabled=0" }) {
            String key = change.split("=")[0];
            int was = Config.get(key);
            apply(change);
            context.waitTicks(25);
            Config.set(key, was);
            if (MetalRT.hasFailed()) throw new AssertionError(change + " disabled ray tracing");
        }
        // a changed block must reach the acceleration structure, and only its section may be sent again
        context.waitTicks(20);
        context.runOnClient(mc -> Native.profile());
        server.runCommand("fill -2 181 -4 2 183 -4 red_wool");
        context.waitTicks(60);
        String profile = context.computeOnClient(mc -> Native.profile());
        System.out.println("SMOKE " + profile + "END");
        // "name median p95 p99 samples": the highest count is what matters
        if (profile.lines().noneMatch(l -> l.startsWith("count.blasBuilt") && Double.parseDouble(l.trim().split("\\s+")[2]) > 0)) throw new AssertionError("the new wall never reached the scene");
        relight(context, server);
    }

    /** Lamps switching on change light and colour, not shape: the structures must stay, and the picture must follow. */
    private static void relight(ClientGameTestContext context, TestServerContext server) {
        server.runCommand("fill -2 181 -4 2 183 -4 redstone_lamp");
        server.runCommand("tick freeze");  // flowing water changes shape all the time
        context.waitTicks(80);
        context.takeScreenshot("relight-off");
        context.runOnClient(mc -> Native.profile());
        server.runCommand("fill -2 181 -4 2 183 -4 redstone_lamp[lit=true]");
        context.waitTicks(80);
        context.takeScreenshot("relight-on");
        String profile = context.computeOnClient(mc -> Native.profile());
        server.runCommand("tick unfreeze");
        System.out.println("RELIGHT " + profile + "END");
        if (profile.lines().noneMatch(l -> l.startsWith("cpu.refreshMaterials"))) throw new AssertionError("a light change rebuilt the scene");
    }

    /** Things falling into a water and a lava pool: one impact each, bigger for heavier and faster, and none left over. */
    private static void fluids(ClientGameTestContext context, TestServerContext server) {
        context.waitTicks(80);
        for (String c : new String[] { "fill -14 176 -4 14 180 14 smooth_stone", "fill -11 177 0 -1 180 10 water",
                "fill 1 177 0 11 180 10 lava", "fill -14 181 14 14 186 14 stone_bricks", "tp @a 0 185 -7 0 38" }) server.runCommand(c);
        context.waitTicks(260);
        if (context.computeOnClient(mc -> mc.level.getFluidState(new net.minecraft.core.BlockPos(-5, 180, 5)).isEmpty()))
            throw new AssertionError("the pools were not built");
        boolean look = "fluid-look".equals(System.getenv("METALRT_BENCH"));  // a few pictures, about a minute
        String item = "summon item %s {PickupDelay:32767,Motion:[%s],Item:{id:\"%s\"}}", block = "summon falling_block %s {BlockState:{Name:\"%s\"},Time:1,DropItem:0b,Motion:[%s]}";
        for (int x : new int[] { -6, 6 }) {
            String pool = x < 0 ? "water" : "lava";
            server.runCommand("tp @a " + x + " 184 -3 0 32");
            if (look) {
                for (int style : new int[] { 1, 2 }) {
                    Config.set("splashStyle", style);
                    drop(context, server, pool + "-ring" + style + "-stone", String.format(item, x + " 186 5", "0d,-1d,0d", "stone"));
                    drop(context, server, pool + "-ring" + style + "-anvil", String.format(block, x + " 195 5", "anvil", "0d,-0.5d,0d"));
                }
                Config.set("splashStyle", 0);
                drop(context, server, pool + "-stone-fast", String.format(item, x + " 186 5", "0d,-1d,0d", "stone"));
                drop(context, server, pool + "-anvil", String.format(block, x + " 195 5", "anvil", "0d,-0.5d,0d"));
                for (int view : new int[] { 5, 6 }) {
                    Config.set("debug", view);
                    context.waitTicks(3);
                    context.takeScreenshot("fluid-" + pool + "-view" + view);
                }
                Config.set("debug", 0);
                continue;
            }
            double feather = drop(context, server, pool + "-feather", String.format(item, x + " 183 5", "0d,0d,0d", "feather"));
            double stone = drop(context, server, pool + "-stone", String.format(item, x + " 183 5", "0d,0d,0d", "stone"));
            double fast = drop(context, server, pool + "-stone-fast", String.format(item, x + " 186 5", "0d,-1d,0d", "stone"));
            drop(context, server, pool + "-angled", String.format(item, (x - 3) + " 182.5 5", "0.9d,-0.3d,0d", "iron_block"));
            double anvil = drop(context, server, pool + "-anvil", String.format(block, x + " 195 5", "anvil", "0d,-0.5d,0d"));
            if (!(feather < stone && stone < fast && fast < anvil))
                throw new AssertionError(pool + " impacts do not scale: " + feather + " " + stone + " " + fast + " " + anvil);
            server.runCommand("kill @e[type=item]");
        }
        if (look) return;
        // water meets lava
        server.runCommand("tp @a 0 185 -5 0 35");
        server.runCommand("fill 0 180 3 0 180 6 water");
        context.waitTicks(25);
        context.takeScreenshot("fluid-steam");
        context.waitTicks(250);
        int left = context.computeOnClient(mc -> Fluids.EVENTS_ALIVE.size());
        if (left != 0) throw new AssertionError(left + " impacts never ended");
        // same view, same run: off, idle, busy
        Config.set("fluids", 0);
        measure(context, "fluids off");
        Config.set("fluids", 1);
        measure(context, "fluids idle");
        for (int[] run : new int[][] { { 0, 0 }, { 2, 0 }, { 3, 0 }, { 2, 1 }, { 2, 2 } }) {
            int q = run[0], style = run[1];
            Config.set("fluidQuality", q);
            Config.set("splashStyle", style);
            context.waitTicks(20);
            context.runOnClient(mc -> Native.profile());
            for (int i = 0; i < 24; i++) {
                server.runCommand(String.format(item, (i % 2 == 0 ? -8 + i % 5 : 3 + i % 5) + " 187 " + (2 + i % 7), "0d,-1d,0d", i % 3 == 0 ? "iron_block" : "stone"));
                context.waitTicks(5);
                if (i == 14) context.takeScreenshot("fluid-busy-q" + q + "-style" + style);
            }
            report(context, "fluids busy quality " + q + " style " + style);
            server.runCommand("kill @e[type=item]");
        }
        Config.set("fluidQuality", 2);
        Config.set("splashStyle", 0);
        Config.set("emergency", 1);
        context.waitTicks(5);
        if (!context.computeOnClient(mc -> Fluids.EVENTS_ALIVE.isEmpty() && !Fluids.replacesSplash()))
            throw new AssertionError("fluids still run in Emergency Mode");
        Config.set("emergency", 0);
        context.runOnClient(mc -> mc.setScreenAndShow(new SettingsScreen(null)));
        context.waitTicks(5);
        context.takeScreenshot("fluid-settings");
        context.runOnClient(mc -> mc.setScreenAndShow(null));
        if (MetalRT.hasFailed()) throw new AssertionError("ray tracing was disabled");
    }

    /** Drops one thing, takes pictures of what it does and returns the cavity radius. */
    private static double drop(ClientGameTestContext context, TestServerContext server, String name, String summon) {
        int before = context.computeOnClient(mc -> Fluids.total);
        server.runCommand(summon);
        for (int i = 0; i < 80 && context.computeOnClient(mc -> Fluids.total) == before; i++) context.waitTicks(1);
        if (context.computeOnClient(mc -> Fluids.total) != before + 1) throw new AssertionError(name + " made no impact");
        Impact hit = context.computeOnClient(mc -> Fluids.EVENTS_ALIVE.get(Fluids.EVENTS_ALIVE.size() - 1).impact());
        System.out.println("IMPACT " + name + " " + hit);
        for (int t : new int[] { 3, 6, 16 }) {
            context.waitTicks(t == 3 ? 3 : t == 6 ? 3 : 10);
            context.takeScreenshot("fluid-" + name + "-t" + t);
        }
        context.waitTicks(60);
        int after = context.computeOnClient(mc -> Fluids.total);
        if (after != before + 1) throw new AssertionError(name + " made " + (after - before) + " impacts instead of one");
        return hit.radius();
    }

    private static void buildHall(ClientGameTestContext context, TestServerContext server) {
        context.waitTicks(80);  // fill does nothing where chunks are not loaded yet
        for (String c : new String[] {
                "fill -16 180 -16 16 180 16 iron_block", "fill -16 181 -16 16 192 -16 gold_block",
                "fill -16 181 16 16 192 16 polished_andesite", "fill -16 181 -16 -16 192 16 packed_ice",
                "fill 16 181 -16 16 192 16 red_concrete", "fill -16 193 -16 16 193 16 stone",
                "fill -6 193 -6 6 193 6 air", "fill -6 193 -6 6 193 -1 red_stained_glass",
                "fill -12 180 2 -4 180 12 water", "fill -12 179 2 -4 179 12 prismarine",
                "fill 4 181 4 4 186 12 glass", "fill 6 181 -8 10 184 -8 diamond_block", "fill 8 181 0 10 181 2 ice",
                "fill -10 181 -10 -10 186 -10 copper_block", "fill -4 181 -10 -4 186 -10 obsidian",
                "setblock 12 181 12 soul_torch", "setblock 0 181 14 redstone_torch", "setblock -14 181 -4 torch",
                "setblock 14 181 -14 sea_lantern", "setblock -14 181 -14 shroomlight",
                "summon cow 0 181 4 {NoAI:1b,Silent:1b}", "summon sheep 3 181 8 {NoAI:1b,Silent:1b}",
                "tp @a 2 183.5 -12 25 14" }) server.runCommand(c);
        context.waitTicks(200);
        if (context.computeOnClient(mc -> mc.level.getBlockState(new net.minecraft.core.BlockPos(0, 180, 0)).isAir()))
            throw new AssertionError("the hall was not built");
    }

    /** A closed room of mirrors, ice, glass, water and coloured lights: most reflections find something off screen. */
    private static void hall(ClientGameTestContext context, TestServerContext server) {
        buildHall(context, server);
        if (System.getenv("METALRT_AB") != null && System.getenv("METALRT_SHOTS") == null) {  // a quick shader comparison
            Config.set("renderScale", 1);
            measure(context, "hall scale 1");
            withoutRt(context, "hall");
            return;
        }
        for (int scale : new int[] { 2, 1 }) {
            Config.set("renderScale", scale);
            measure(context, "hall scale " + scale);
        }
        Config.set("renderScale", 1);
        shots(context, "hall");
        for (String change : new String[] { "lightBounces=0", "reflections=0" }) {
            int was = Config.get(change.split("=")[0]);
            apply(change);
            if (System.getenv("METALRT_SHOTS") == null) measure(context, "hall scale 1 " + change);
            Config.set(change.split("=")[0], was);
        }
        server.runCommand("time set 18000");
        context.waitTicks(40);
        shots(context, "hall-night");
        server.runCommand("time set 3000");
        Config.set("renderScale", 2);
    }

    private static void shots(ClientGameTestContext context, String name) {
        if (System.getenv("METALRT_SHOTS") == null) return;
        for (int view : new int[] { 0, 1, 2, 3, 4, 8 }) {
            Config.set("debug", view);
            context.waitTicks(view == 0 ? 60 : 6);  // the layers behind a view have settled already
            context.takeScreenshot(name + "-view" + view);
        }
        Config.set("debug", 0);
    }

    private static void apply(String settings) {
        for (String s : settings.split(" ")) Config.set(s.split("=")[0], Integer.parseInt(s.split("=")[1]));
    }

    private static void measure(ClientGameTestContext context, String name) {
        context.waitTicks(60);
        context.runOnClient(mc -> Native.profile());
        if (System.getenv("METALRT_SHOTS") != null) return;  // pictures only
        context.waitTicks(120);  // the game ticks at most once a frame, so this is at least 120 frames
        report(context, name);
    }

    private static Object metalRender(String function, Object... args) {
        try {
            return MetalRT.call(null, function, args);
        } catch (ReflectiveOperationException e) {
            throw new AssertionError(e);
        }
    }

    /** What the game and MetalRender cost on their own. */
    private static void withoutRt(ClientGameTestContext context, String name) {
        if (System.getenv("METALRT_SHOTS") != null) return;
        apply("enabled=0");
        context.waitTicks(120);
        System.out.println("BENCH " + name + " without ray tracing: " + context.computeOnClient(mc -> mc.getFps()) + " fps\nEND");
        apply("enabled=1");
        context.waitTicks(400);  // turning it off drops the scene
    }

    private static void report(ClientGameTestContext context, String name) {
        context.waitTicks(1);
        context.runOnClient(mc -> System.out.println("BENCH " + name + "\n" + Native.profile() + "END"));
    }
}
