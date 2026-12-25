package dev.metalrt.mixin;

import dev.metalrt.Weather;
import net.minecraft.world.level.Level;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/** Weather chosen in the settings: the client sees and hears it, the world itself is not changed. */
@Mixin(Level.class)
public class LevelMixin {
    @Inject(method = "getRainLevel", at = @At("HEAD"), cancellable = true)
    private void metalrt$rain(float partialTick, CallbackInfoReturnable<Float> cir) {
        if (Weather.vanillaRain >= 0 && ((Level) (Object) this).isClientSide()) cir.setReturnValue(Weather.vanillaRain);
    }

    @Inject(method = "getThunderLevel", at = @At("HEAD"), cancellable = true)
    private void metalrt$thunder(float partialTick, CallbackInfoReturnable<Float> cir) {
        if (Weather.vanillaThunder >= 0 && ((Level) (Object) this).isClientSide()) cir.setReturnValue(Weather.vanillaThunder);
    }
}
