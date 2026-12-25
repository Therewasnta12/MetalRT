package dev.metalrt.mixin;

import com.mojang.renderpearl.api.buffers.GpuBufferSlice;
import dev.metalrt.MetalRT;
import net.minecraft.client.renderer.SkyRenderer;
import net.minecraft.client.renderer.state.level.SkyRenderState;
import net.minecraft.world.level.dimension.DimensionType;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** Paints the atmosphere before the world, so water, glass and rain blend over it. Vanilla's sky stays if ours fails. */
@Mixin(SkyRenderer.class)
public class SkyMixin {
    @Inject(method = "render", at = @At("HEAD"), cancellable = true)
    private void metalrt$sky(GpuBufferSlice fog, SkyRenderState state, CallbackInfo ci) {
        if (state.skybox == DimensionType.Skybox.OVERWORLD && MetalRT.paintSky()) ci.cancel();
    }
}
