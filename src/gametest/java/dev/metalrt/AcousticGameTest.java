package dev.metalrt;

import net.fabricmc.fabric.api.client.gametest.v1.FabricClientGameTest;
import net.fabricmc.fabric.api.client.gametest.v1.context.ClientGameTestContext;
import net.fabricmc.fabric.api.client.gametest.v1.context.TestServerContext;
import net.fabricmc.fabric.api.client.gametest.v1.context.TestSingleplayerContext;

/** Ray traced audio in the real game: a stone room, a wall, open ground, and the off switch. */
public class AcousticGameTest implements FabricClientGameTest {
    @Override
    public void runTest(ClientGameTestContext context) {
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

            Config.set("acoustics", 0);
            context.waitTicks(20);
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
