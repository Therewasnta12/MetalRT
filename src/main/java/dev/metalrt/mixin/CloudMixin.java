package dev.metalrt.mixin;

import dev.metalrt.MetalRT;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** Minecraft's and MetalRender's block clouds stay away while our sky, with its own clouds, is shown. */
@Mixin(targets = { "net.minecraft.client.renderer.CloudRenderer", "com.pebbles_boon.metalrender.render.MetalCloudRenderer" })
public class CloudMixin {
    @Inject(method = { "render*", "renderOit" }, at = @At("HEAD"), cancellable = true, require = 1)
    private void metalrt$hide(CallbackInfo ci) {
        if (MetalRT.ownsSky()) ci.cancel();
    }
}
