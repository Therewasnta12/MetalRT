package dev.metalrt;

import net.fabricmc.fabric.api.client.gametest.v1.FabricClientGameTest;
import net.fabricmc.fabric.api.client.gametest.v1.context.ClientGameTestContext;
import net.fabricmc.fabric.api.client.gametest.v1.context.TestSingleplayerContext;

/** Water, metal and shadow scene. Run with ./gradlew runClientGameTest. */
public class RtGameTest implements FabricClientGameTest {
    @Override
    public void runTest(ClientGameTestContext context) {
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
                    "setblock -10 -60 16 minecraft:glowstone" }) {
                server.runCommand(c);
            }
            context.waitTicks(200);
            views(context, "morning");
            server.runCommand("tp @a -3 -58 4 -40 15");
            views(context, "iron-side");
            server.runCommand("tp @a 3 -58 4 40 15");
            views(context, "gold-side");
            server.runCommand("time set 11000");
            server.runCommand("tp @a 0 -50 -1 0 38");
            views(context, "evening-high");
        }
    }

    private static void views(ClientGameTestContext context, String name) {
        context.waitTicks(60);
        Config.set("enabled", 0);
        shot(context, name + "-off");
        Config.set("enabled", 1);
        context.waitTicks(60);
        shot(context, name + "-on");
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
