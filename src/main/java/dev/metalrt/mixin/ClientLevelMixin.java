package dev.metalrt.mixin;

import dev.metalrt.MetalRT;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.core.BlockPos;
import net.minecraft.world.entity.Entity;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** Event 1501 is the fizz of water meeting lava. */
@Mixin(ClientLevel.class)
public class ClientLevelMixin {
    @Inject(method = "levelEvent", at = @At("HEAD"))
    private void metalrt$fizz(Entity source, int type, BlockPos pos, int data, CallbackInfo ci) {
        if (type == 1501) MetalRT.fizz(pos);
    }
}
