package dev.metalrt.mixin;

import dev.metalrt.MetalRT;
import net.minecraft.client.renderer.extract.LevelExtractor;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** Block and light changes: every one of vanilla's paths ends here. */
@Mixin(LevelExtractor.class)
public class LevelExtractorMixin {
    @Inject(method = "setSectionDirty(IIIZ)V", at = @At("HEAD"))
    private void metalrt$sectionChanged(int x, int y, int z, boolean fromPlayer, CallbackInfo ci) {
        MetalRT.sectionChanged(x, y, z);
    }
}
