package dev.metalrt.mixin;

import com.mojang.blaze3d.systems.RenderSystem;
import com.mojang.renderpearl.api.device.GpuSurface;
import dev.metalrt.MetalRT;
import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.GameRenderer;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** Frame interpolation: show the in-between frame first, then present the real one as a second frame. */
@Mixin(Minecraft.class)
public class PresentMixin {
    @Shadow @Final private GpuSurface windowSurface;
    @Shadow @Final public GameRenderer gameRenderer;

    @Inject(method = "renderFrame", at = @At(value = "INVOKE",
            target = "Lcom/mojang/renderpearl/api/device/GpuSurface;blitFromTexture(Lcom/mojang/renderpearl/api/commands/CommandEncoder;Lcom/mojang/renderpearl/api/textures/GpuTextureView;)V"))
    private void metalrt$before(boolean advance, CallbackInfo ci) {
        MetalRT.beforePresent();
    }

    @Inject(method = "renderFrame", at = @At(value = "INVOKE", shift = At.Shift.AFTER,
            target = "Lcom/mojang/renderpearl/api/device/GpuSurface;present()V"))
    private void metalrt$after(boolean advance, CallbackInfo ci) {
        if (!MetalRT.afterPresent()) return;
        try {
            windowSurface.acquireNextTexture();
            var encoder = RenderSystem.getDevice().createCommandEncoder();
            windowSurface.blitFromTexture(encoder, gameRenderer.mainRenderTarget().getColorTextureView());
            encoder.submit();
            windowSurface.present();
        } catch (Exception e) {  // a resize between the two presents: the next frame recovers
        }
    }
}
