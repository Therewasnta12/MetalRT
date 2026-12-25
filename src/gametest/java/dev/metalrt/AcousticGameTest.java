package dev.metalrt;

import net.fabricmc.fabric.api.client.gametest.v1.FabricClientGameTest;
import net.fabricmc.fabric.api.client.gametest.v1.context.ClientGameTestContext;
import net.fabricmc.fabric.api.client.gametest.v1.context.TestServerContext;
import net.fabricmc.fabric.api.client.gametest.v1.context.TestSingleplayerContext;

/** Ray traced audio in the real game: a stone room, a wall, open ground, and the off switch. */
public class AcousticGameTest implements FabricClientGameTest {
    @Override
    public void runTest(ClientGameTestContext context) {
        if (System.getenv("METALRT_PROFILE") != null || System.getenv("METALRT_CINE") != null) return;
        try (TestSingleplayerContext world = context.worldBuilder().create()) {
            var server = world.getServer();
            server.runCommand("gamemode spectator @a");
            server.runCommand("tp @a 0.5 -59 0.5 0 0");
            server.runCommand("fill -5 -61 -5 5 -54 5 minecraft:stone hollow");
            check(!Config.on("acoustics"), "off by default");
            context.waitTicks(40);
            check(Acoustics.passes == 0, "nothing runs while off");

            Config.set("acoustics", 1);
            context.waitTicks(100);
            play(context, server, "3 -59 3");
            check(Acoustics.sources >= 1, "the sound is traced");
            float roomTime = Acoustics.rt60;
            report("stone room");

            server.runCommand("fill 2 -60 -4 2 -55 4 minecraft:stone");
            context.waitTicks(40);
            play(context, server, "4 -59 0");
            check(Acoustics.occluded >= 1, "a wall hides the sound");
            report("behind a wall");

            server.runCommand("fill -5 -60 -5 5 -54 5 minecraft:air");
            context.waitTicks(60);
            play(context, server, "3 -59 3");
            check(Acoustics.rt60 < roomTime, "open ground rings less than a room");
            report("open ground");

            // a block broken in an open floor must not be muffled by the floor itself
            server.runCommand("fill -12 -61 -12 12 -61 12 minecraft:stone");
            context.waitTicks(20);
            play(context, server, "6.5 -60.5 0.5");
            check(Acoustics.nearestGain > 0.8f, "floor block sound is clear, gain " + Acoustics.nearestGain);

            server.runCommand("fill -5 -61 -5 5 -54 5 minecraft:white_wool hollow");
            context.waitTicks(60);
            play(context, server, "3 -59 3");
            check(Acoustics.rt60 < roomTime * 0.5f, "a wool room is dead next to a stone one");
            report("wool room");

            // a wall with a doorway; the listener moving behind it must change the filter
            server.runCommand("fill -5 -61 -5 5 -54 5 minecraft:stone hollow");
            server.runCommand("fill 2 -60 -4 2 -55 4 minecraft:stone");
            server.runCommand("setblock 2 -60 0 minecraft:oak_door[half=lower,facing=east,open=true]");
            server.runCommand("setblock 2 -59 0 minecraft:oak_door[half=upper,facing=east,open=true]");
            context.waitTicks(40);
            play(context, server, "4.5 -59 0.5");
            float open = Acoustics.nearestGain;
            server.runCommand("setblock 2 -60 0 minecraft:oak_door[half=lower,facing=east,open=false]");
            server.runCommand("setblock 2 -59 0 minecraft:oak_door[half=upper,facing=east,open=false]");
            context.waitTicks(40);
            float closed = Acoustics.nearestGain;
            check(closed < open * 0.8f, "closing the door muffles: open " + open + " closed " + closed);
            server.runCommand("tp @a -3.5 -59 -3.5 0 0");
            context.waitTicks(40);
            check(Acoustics.nearestGain != closed, "moving changes the filter");

            server.runCommand("fill -4 -60 -4 1 -55 4 minecraft:water");
            server.runCommand("tp @a -1.5 -59 0.5 0 0");
            context.waitTicks(40);
            play(context, server, "0.5 -58 0.5");
            check(Acoustics.nearestHf < 0.2f, "underwater loses the highs, gainHF " + Acoustics.nearestHf);
            server.runCommand("fill -4 -60 -4 1 -55 4 minecraft:air");

            // many sources at the highest quality, ray traced graphics on, blocks changing
            Config.set("acQuality", 2);
            context.waitTicks(20);
            server.runCommand("stopsound @a");
            for (int i = 0; i < 40; i++)
                server.runCommand("playsound minecraft:entity.ender_dragon.death hostile @a " + (i % 8 - 4) + " -59 "
                        + (i / 8 - 2) + " 4");
            for (int i = 0; i < 6; i++) {
                server.runCommand("fill -2 -60 -2 -2 -57 2 minecraft:" + (i % 2 == 0 ? "stone" : "air"));
                context.waitTicks(10);
            }
            check(Config.on("enabled") && Acoustics.sources >= 32, "many sources traced: " + Acoustics.sources);
            report("40 sounds, high quality");
            Config.set("acQuality", 1);

            // switching Directional Audio reloads the sound engine from inside its own tick
            boolean[] before = new boolean[1];
            context.runOnClient(mc -> before[0] = mc.options.directionalAudio().get());
            Config.set("acSpatial", before[0] ? 2 : 1);
            context.waitTicks(60);
            play(context, server, "3 -59 3");
            check(Acoustics.sources >= 1, "still tracing after the sound reload");

            Config.set("acoustics", 0);
            context.waitTicks(60);
            boolean[] after = new boolean[1];
            context.runOnClient(mc -> after[0] = mc.options.directionalAudio().get());
            check(after[0] == before[0], "Directional Audio is given back");
            Config.set("acSpatial", 0);
            check(Acoustics.passes == 0, "switching off removes the filters");
            check(Acoustics.errors == 0, "no OpenAL errors");
        } finally {
            Config.set("acoustics", 0);
        }
    }

    private static void play(ClientGameTestContext context, TestServerContext server, String at) {
        server.runCommand("stopsound @a");
        for (int i = 0; i < 8; i++) server.runCommand("playsound minecraft:music_disc.cat record @a " + at + " 4");
        context.waitTicks(40);
    }

    private static void report(String where) {
        MetalRT.LOG.info("Acoustics test, {}: rt60 {} s, openness {}, sources {}, occluded {}, GPU {} ms", where,
                Acoustics.rt60, Acoustics.openness, Acoustics.sources, Acoustics.occluded, Acoustics.gpuMillis);
    }

    private static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError(what);
    }
}
