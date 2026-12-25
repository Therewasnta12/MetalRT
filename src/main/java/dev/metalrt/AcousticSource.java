package dev.metalrt;

import net.minecraft.world.phys.Vec3;

/** What ChannelMixin knows about a playing OpenAL source, plus the smoothed values last sent to it. */
public interface AcousticSource {
    int metalrt$source();

    /** null for sounds with no place in the world: menus, music. */
    Vec3 metalrt$position();

    /** direct gain, direct gainHF, send gain, send gainHF; null until first filtered. */
    float[] metalrt$filter();

    void metalrt$filter(float[] values);
}
