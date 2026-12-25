package dev.metalrt.mixin;

import net.minecraft.client.multiplayer.ClientLevel;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.gen.Invoker;

/** Lightning; already 0 when the player asked Minecraft to hide flashes. */
@Mixin(ClientLevel.class)
public interface FlashAccessor {
    @Invoker("getSkyFlashTime")
    int metalrt$flash();
}
