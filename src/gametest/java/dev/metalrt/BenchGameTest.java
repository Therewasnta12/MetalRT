package dev.metalrt;

import net.fabricmc.fabric.api.client.gametest.v1.FabricClientGameTest;
import net.fabricmc.fabric.api.client.gametest.v1.context.ClientGameTestContext;
import net.fabricmc.fabric.api.client.gametest.v1.context.TestSingleplayerContext;

/** Per-pass GPU timings on seeded terrain. Run with METALRT_PROFILE=1 ./gradlew runClientGameTest --no-daemon. */
public class BenchGameTest implements FabricClientGameTest {
    /** The settings the timings are taken at; each row changes one of them and puts it back. */
    private static final String BASE = "renderScale=2 distance=10 farRt=2 rays=3 lightBounces=3 gi=100 ao=70 shadows=2 shadowQuality=0 "
            + "reflections=1 water=1 pbr=1 reflQuality=1 reflStrength=164 bloom=1 antiAlias=1 aaMode=0 frameGen=0 tonemap=1 "
            + "denoiser=1 temporal=97 denoise=5";

    @Override
    public void runTest(ClientGameTestContext context) {
        if (System.getenv("METALRT_PROFILE") == null) return;
        apply(BASE);
        context.getInput().resizeWindow(1708, 960);
        context.runOnClient(mc -> mc.options.renderDistance().set(8));
        try (TestSingleplayerContext world = context.worldBuilder().setUseConsistentSettings(false)
                .adjustSettings(s -> s.setSeed("8675309")).create()) {
            var server = world.getServer();
            for (String c : new String[] { "gamemode spectator @a", "gamerule minecraft:advance_time false",
                    "gamerule minecraft:advance_weather false", "weather clear", "time set 3000", "tp @a 0 110 0 0 25" }) {
                server.runCommand(c);
            }
            context.waitTicks(200);
            // water, glass and metal in view, so every effect has something to do
            server.runCommand("execute positioned 0 0 14 positioned over world_surface run fill ~-8 ~-1 ~-4 ~8 ~-1 ~8 minecraft:water");
            server.runCommand("execute positioned 0 0 24 positioned over world_surface run fill ~-6 ~ ~ ~-2 ~5 ~ minecraft:iron_block");
            server.runCommand("execute positioned 0 0 24 positioned over world_surface run fill ~2 ~ ~ ~6 ~5 ~ minecraft:glass");
            server.runCommand("execute positioned 0 0 0 positioned over world_surface run tp @a ~ ~9 ~ 0 24");
            context.waitTicks(900);  // the mesher has to see every section once
            measure(context, "warmup");
            measure(context, "full");
            for (String debug : new String[] { "0", "1", "2", "3", "4" }) {
                Config.set("debug", Integer.parseInt(debug));
                context.waitTicks(100);
                context.takeScreenshot("bench-view" + debug);
            }
            Config.set("debug", 0);
            for (String change : new String[] { "lightBounces=0", "shadows=0", "reflections=0" }) {
                String key = change.split("=")[0];
                int was = Config.get(key);
                apply(change);
                measure(context, change);
                Config.set(key, was);
            }
            measure(context, "full-again");
            // flying: how often structures are rebuilt
            context.runOnClient(mc -> Native.profile());
            for (int i = 1; i <= 40; i++) {
                server.runCommand("execute as @a at @s run tp @s ~ ~ ~2");
                context.waitTicks(5);
            }
            report(context, "moving");
        }
    }

    private static void apply(String settings) {
        for (String s : settings.split(" ")) Config.set(s.split("=")[0], Integer.parseInt(s.split("=")[1]));
    }

    private static void measure(ClientGameTestContext context, String name) {
        context.waitTicks(60);
        context.runOnClient(mc -> Native.profile());
        context.waitTicks(640);
        report(context, name);
    }

    private static void report(ClientGameTestContext context, String name) {
        context.waitTicks(1);
        context.runOnClient(mc -> System.out.println("BENCH " + name + "\n" + Native.profile() + "END"));
    }
}
