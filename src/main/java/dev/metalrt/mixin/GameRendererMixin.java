package dev.metalrt.mixin;

import dev.metalrt.MetalRT;
import net.minecraft.client.renderer.GameRenderer;
import net.minecraft.client.renderer.state.level.CameraRenderState;
import org.joml.Matrix4f;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.ModifyArg;
import org.spongepowered.asm.mixin.injection.Redirect;

/** Sub-pixel camera jitter for temporal anti-aliasing. The hand and HUD use other projections. */
@Mixin(GameRenderer.class)
public class GameRendererMixin {
    @Redirect(method = "renderLevel", at = @At(value = "FIELD", ordinal = 0,
            target = "Lnet/minecraft/client/renderer/state/level/CameraRenderState;projectionMatrix:Lorg/joml/Matrix4f;"))
    private Matrix4f metalrt$jitter(CameraRenderState camera) {
        return MetalRT.jitter(camera);
    }

    @ModifyArg(method = "renderLevel", at = @At(value = "INVOKE", ordinal = 0,
            target = "Lnet/minecraft/client/renderer/ProjectionMatrixBuffer;getBuffer(Lorg/joml/Matrix4f;)Lcom/mojang/renderpearl/api/buffers/GpuBufferSlice;"))
    private Matrix4f metalrt$projection(Matrix4f projection) {
        return MetalRT.projection(projection);
    }
}
