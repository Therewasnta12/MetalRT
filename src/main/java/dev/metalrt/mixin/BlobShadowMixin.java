package dev.metalrt.mixin;

import dev.metalrt.MetalRT;
import net.minecraft.client.renderer.entity.EntityRenderDispatcher;
import net.minecraft.client.renderer.entity.state.EntityRenderState;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/** Drops the round blob shadow while the sun casts a traced one. */
@Mixin(EntityRenderDispatcher.class)
public class BlobShadowMixin {
    @Inject(method = "extractEntity", at = @At("RETURN"))
    private void metalrt$noBlob(CallbackInfoReturnable<EntityRenderState> cir) {
        if (MetalRT.castsEntityShadows()) cir.getReturnValue().shadowPieces.clear();
    }
}
