package dev.metalrt;

import net.fabricmc.fabric.api.client.gametest.v1.FabricClientGameTest;
import net.fabricmc.fabric.api.client.gametest.v1.context.ClientGameTestContext;
import net.fabricmc.fabric.api.client.gametest.v1.context.TestSingleplayerContext;

/** Water, metal and shadow scene. Run with ./gradlew runClientGameTest. */
public class RtGameTest implements FabricClientGameTest {
    @Override
    public void runTest(ClientGameTestContext context) {
        if (System.getenv("METALRT_PROFILE") != null || System.getenv("METALRT_CINE") != null) return;  // other tests own those runs
        if (System.getenv("METALRT_EXCLUSIVE") != null) {
            exclusive(context);
            return;
        }
        // reflections are judged at the settings most likely to show their faults
        Config.set("renderScale", 2);
        Config.set("rays", 3);
        Config.set("lightBounces", 3);
        Config.set("temporal", 97);
        Config.set("denoise", 5);
        Config.set("tonemap", 1);
        Config.set("reflStrength", 100);
        try (TestSingleplayerContext world = context.worldBuilder().create()) {
            var server = world.getServer();
            server.runCommand("gamemode spectator @a");
            server.runCommand("time set 3000");
            server.runCommand("tp @a 0 -55 0 0 20");
            context.waitTicks(40);
            // superflat ground is at y -61, so -60 is the first free layer
            for (String c : new String[] {
                    "fill -14 -61 -2 14 -61 26 minecraft:smooth_stone",
                    "fill -5 -61 6 5 -61 15 minecraft:water",
                    "fill -6 -60 18 -3 -55 18 minecraft:red_wool",
                    "fill -2 -60 18 1 -55 18 minecraft:yellow_wool",
                    "fill 2 -60 18 5 -55 18 minecraft:blue_wool",
                    "fill -9 -60 8 -9 -57 13 minecraft:iron_block",
                    "fill 9 -60 8 9 -57 13 minecraft:gold_block",
                    "setblock 7 -60 9 minecraft:red_wool",
                    "setblock -7 -60 10 minecraft:lime_wool",
                    "fill -12 -60 4 -12 -54 4 minecraft:oak_log",
                    "fill 7 -60 4 7 -60 6 minecraft:smooth_stone_slab",
                    "fill 10 -60 4 10 -60 6 minecraft:oak_stairs",
                    "fill 6 -60 17 12 -60 17 minecraft:oak_fence",
                    "fill 11 -60 14 11 -58 14 minecraft:cobblestone_wall",
                    "setblock -8 -60 3 minecraft:glass",
                    "setblock -10 -60 16 minecraft:glowstone",
                    // rough to smooth, side by side
                    "fill -12 -61 1 -9 -61 5 minecraft:packed_ice",
                    "fill -8 -61 1 -5 -61 5 minecraft:quartz_block",
                    "fill -4 -61 1 -1 -61 5 minecraft:polished_andesite",
                    "fill 0 -61 1 3 -61 5 minecraft:oak_planks",
                    "fill 4 -61 1 7 -61 5 minecraft:iron_block",
                    "setblock 9 -60 3 minecraft:anvil",
                    "fill 13 -60 4 15 -58 4 minecraft:glass",
                    "fill 13 -60 0 15 -59 0 minecraft:red_wool",
                    "fill 13 -60 7 15 -59 7 minecraft:iron_block",
                    "fill 8 -61 1 12 -61 5 minecraft:stone",
                    // a closed room with one light, for reflections in the dark
                    "fill 20 -61 0 30 -56 10 minecraft:deepslate hollow",
                    "fill 21 -61 1 29 -61 9 minecraft:polished_blackstone",
                    "fill 29 -60 2 29 -58 8 minecraft:iron_block",
                    "setblock 25 -60 8 minecraft:glowstone" }) {
                server.runCommand(c);
            }
            context.waitTicks(200);
            views(context, "morning");
            server.runCommand("tp @a -3 -58 4 -40 15");
            views(context, "iron-side");
            server.runCommand("tp @a 3 -58 4 40 15");
            views(context, "gold-side");
            server.runCommand("tp @a 0 -57 -4 0 24");
            views(context, "materials");
            server.runCommand("tp @a 0.6 -57 -4 4 24");
            context.waitTicks(2);
            context.takeScreenshot("materials-just-moved");
            Config.set("antiAlias", 2);
            server.runCommand("tp @a 0 -57 -4 0 24");
            context.waitTicks(60);
            server.runCommand("tp @a 0.6 -57 -4 4 24");
            context.waitTicks(2);
            context.takeScreenshot("materials-taa-moved");
            Config.set("antiAlias", 1);
            server.runCommand("tp @a 22 -58 2 -60 20");
            views(context, "dark-room");
            server.runCommand("tp @a 11 -59 1 -40 5");
            views(context, "glass");
            server.runCommand("time set 18000");
            server.runCommand("tp @a 0 -57 -4 0 24");
            views(context, "night");
            server.runCommand("time set 11000");
            server.runCommand("tp @a 0 -50 -1 0 38");
            views(context, "evening-high");
            // one camera through a day: shadows must turn, stretch and change colour
            server.runCommand("fill -2 -60 -8 -2 -55 -8 minecraft:white_concrete");
            server.runCommand("tp @a 0 -48 -18 0 35");
            for (var time : new String[][] {{"sunrise", "23450"}, {"morning2", "2000"}, {"noon", "6000"},
                    {"afternoon", "10000"}, {"golden", "12000"}, {"sunset", "12550"}, {"midnight", "18000"}}) {
                server.runCommand("time set " + time[1]);
                context.waitTicks(40);
                shot(context, "day-" + time[0]);
                Config.set("enabled", 0);
                context.waitTicks(5);
                shot(context, "day-" + time[0] + "-off");
                Config.set("enabled", 1);
                context.waitTicks(20);
                Config.set("debug", 3);
                shot(context, "day-" + time[0] + "-shadow");
                Config.set("debug", 0);
            }
            // Emergency Mode: stops and releases, then comes back without a restart
            long before = Native.memoryBytes();
            Config.set("emergency", 1);
            context.waitTicks(40);
            shot(context, "emergency-on");
            System.out.println("MetalRT emergency: " + before / 1000000 + " -> " + Native.memoryBytes() / 1000000
                    + " MB, GPU " + Native.gpuLoad() + "%");
            Config.set("emergency", 0);
            context.waitTicks(80);
            shot(context, "emergency-off");
            // the automatic trigger, with limits any running game exceeds
            Config.set("emRam", 1);
            Config.set("emFrameMs", 25);
            Config.set("emLoad", 50);
            Config.set("emSustain", 2);
            context.waitTicks(500);
            System.out.println("MetalRT auto trigger engaged: " + MetalRT.AUTO.engaged);
            context.runOnClient(mc -> mc.setScreenAndShow(new SettingsScreen(null)));
            context.waitTicks(5);
            shot(context, "emergency-settings");
            context.runOnClient(mc -> mc.setScreenAndShow(null));
            if (MetalRT.emergency()) context.runOnClient(mc -> MetalRT.toggleEmergency());
            context.waitTicks(100);
            if (MetalRT.emergency()) throw new AssertionError("switched off by the user, came straight back");
            for (var s : Config.SETTINGS) if (s.key().startsWith("em")) Config.set(s.key(), s.def());
            server.runCommand("time set 12000");
            Config.set("dynamicSun", 0);
            context.waitTicks(40);
            shot(context, "day-static");
            Config.set("dynamicSun", 1);
            Config.set("shadows", 0);
            context.waitTicks(40);
            shot(context, "day-noshadows");
            Config.set("shadows", 1);
            context.waitTicks(40);
            shot(context, "day-map");
            Config.set("shadows", 2);
            server.runCommand("time set 6000");
            server.runCommand("weather rain");
            context.waitTicks(200);
            shot(context, "day-rain");
            server.runCommand("weather clear");
            // a frozen pool in front of the coloured wall: translucent ice must mirror it
            server.runCommand("time set 2000");
            server.runCommand("fill -5 -62 6 5 -62 15 minecraft:water");
            server.runCommand("fill -5 -61 6 5 -61 15 minecraft:ice");
            server.runCommand("tp @a 0 -58 2 0 22");
            views(context, "ice");
            server.runCommand("gamemode spectator @a");
            for (String dimension : new String[] {"the_nether", "the_end"}) {
                String in = "execute in minecraft:" + dimension + " run ";
                server.runCommand(in + "tp @a 0 90 -8 0 30");
                context.waitTicks(100);
                server.runCommand(in + "fill -6 80 -2 6 80 10 minecraft:smooth_stone");
                server.runCommand(in + "fill -6 81 -2 6 89 10 minecraft:air");
                server.runCommand(in + "fill -1 81 4 -1 85 4 minecraft:white_concrete");
                context.waitTicks(100);
                shot(context, "dim-" + dimension);
            }
        }
    }

    /** METALRT_EXCLUSIVE=1: the same views with ray tracing off, on, and on with exclusive lighting. */
    private static void exclusive(ClientGameTestContext context) {
        // judged as played, not at the defaults' quarter-resolution rays
        Config.set("renderScale", 1);
        Config.set("denoise", 5);
        Config.set("temporal", 97);
        Config.set("aaMode", 1);
        context.getInput().resizeWindow(1708, 960);
        try (TestSingleplayerContext world = context.worldBuilder().create()) {
            var server = world.getServer();
            for (String c : new String[] {"gamemode spectator @a", "time set 3000",
                    "fill -14 -61 -2 14 -61 26 minecraft:smooth_stone", "fill -5 -61 8 -1 -61 14 minecraft:water",
                    "fill -8 -60 18 8 -55 18 minecraft:oak_planks", "fill 4 -60 8 4 -57 13 minecraft:red_wool",
                    "fill 6 -60 4 8 -58 4 minecraft:glass", "setblock -7 -60 10 minecraft:glowstone",
                    "summon minecraft:cow 1 -60 8 {NoAI:1b}", "fill 9 -61 8 12 -61 14 minecraft:lava",
                    "fill 20 -61 0 30 -56 10 minecraft:deepslate hollow", "setblock 25 -60 8 minecraft:torch",
                    "tp @a 0 -57 -4 0 24"}) {
                server.runCommand(c);
            }
            context.waitTicks(200);
            for (var view : new String[][] {{"day", "3000", "0 -57 -4 0 24"}, {"far", "6000", "0 -45 -40 0 20"},
                    {"cave", "6000", "22 -58 2 -60 20"}, {"night", "18000", "0 -57 -4 0 24"}}) {
                server.runCommand("time set " + view[1]);
                server.runCommand("tp @a " + view[2]);
                for (int mode = 0; mode < 3; mode++) {
                    Config.set("enabled", mode == 0 ? 0 : 1);
                    Config.set("exclusive", mode == 2 ? 1 : 0);
                    context.waitTicks(80);
                    String name = view[0] + new String[] {"-off", "-rt", "-exclusive"}[mode];
                    System.out.println("MetalRT exclusive " + name + ": RT " + (mode == 0 ? 0 : Native.gpuMillis()) + " ms, "
                            + context.computeOnClient(mc -> mc.getFps()) + " fps");
                    shot(context, name);
                }
            }
            // the first frames after a switch must not show the other mode
            server.runCommand("time set 3000");
            Config.set("enabled", 1);
            context.waitTicks(80);
            for (int to : new int[] {0, 1}) {
                Config.set("exclusive", to);
                context.waitTicks(1);
                shot(context, "switch-to-" + to);
                context.waitTicks(40);
            }
            // the same shadow edge with sun rays as coarse as the others, then one per screen pixel
            server.runCommand("tp @a 0 -57 -4 0 24");
            Config.set("renderScale", 2);
            for (int sharp : new int[] {0, 2}) {
                Config.set("sunRes", sharp);
                for (int excl : new int[] {0, 1}) {
                    Config.set("exclusive", excl);
                    context.waitTicks(80);
                    shot(context, "sunres" + sharp + "-excl" + excl);
                    System.out.println("MetalRT exclusive sunres" + sharp + ": RT " + Native.gpuMillis() + " ms");
                }
            }
            Config.set("renderScale", 1);
            // at the usual ray resolution: full-rate sun rays, then MetalFX against our own denoiser, still and turning
            Config.set("sunRes", 2);
            context.waitTicks(80);
            System.out.println("MetalRT exclusive half-rays fullsun: RT " + Native.gpuMillis() + " ms");
            Config.set("sunRes", 0);
            Config.set("exclusive", 0);
            for (String view : new String[] {"tp @a 0 -57 -4 0 24", "tp @a 22 -58 2 -60 20"}) {
                server.runCommand(view);
                for (int mfx = 0; mfx < 2; mfx++) {
                    Config.set("mfxDenoise", mfx);
                    context.waitTicks(100);
                    String name = (view.contains("22 ") ? "cave" : "day") + "-mfx" + mfx;
                    shot(context, name);
                    System.out.println("MetalRT exclusive " + name + ": RT " + Native.gpuMillis() + " ms");
                    for (int turn = 0; turn < 8; turn++) {
                        server.runCommand("execute as @a at @s run tp @s ~ ~ ~ ~3 ~");
                        context.waitTicks(1);
                    }
                    shot(context, name + "-turning");
                    server.runCommand(view);
                }
            }
            Config.set("mfxDenoise", 0);
            for (int i = 0; i < 20; i++) {
                Config.set("exclusive", i & 1);
                Config.set("enabled", i % 5 == 4 ? 0 : 1);
                context.waitTicks(2);
            }
            Config.set("enabled", 1);
            Config.set("exclusive", 1);
            Config.set("emergency", 1);
            context.waitTicks(40);
            shot(context, "exclusive-emergency");
            Config.set("emergency", 0);
            server.runCommand("time set 3000");
            server.runCommand("weather rain");
            context.waitTicks(200);
            shot(context, "exclusive-rain");
            Config.set("exclusive", 0);
            context.waitTicks(80);
            shot(context, "rt-rain");
            if (MetalRT.hasFailed()) throw new AssertionError("MetalRT disabled itself");
        }
    }

    private static void views(ClientGameTestContext context, String name) {
        context.waitTicks(60);
        Config.set("enabled", 0);
        shot(context, name + "-off");
        Config.set("enabled", 1);
        context.waitTicks(60);
        shot(context, name + "-on");
        // the same frame without reflections, and at the strength of an older saved setting
        Config.set("reflections", 0);
        context.waitTicks(30);
        shot(context, name + "-norefl");
        Config.set("reflections", 1);
        Config.set("reflStrength", 164);
        context.waitTicks(30);
        shot(context, name + "-s164");
        Config.set("reflStrength", 50);
        context.waitTicks(30);
        shot(context, name + "-s50");
        Config.set("reflStrength", 100);
        Config.set("debug", 4);
        shot(context, name + "-refl");
        Config.set("debug", 3);
        shot(context, name + "-shadow");
        Config.set("debug", 0);
    }

    private static void shot(ClientGameTestContext context, String name) {
        context.waitTicks(10);
        context.takeScreenshot(name);
    }
}
