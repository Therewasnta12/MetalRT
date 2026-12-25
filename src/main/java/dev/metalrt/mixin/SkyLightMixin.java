package dev.metalrt.mixin;

import dev.metalrt.Weather;
import net.minecraft.world.attribute.EnvironmentAttribute;
import net.minecraft.world.attribute.EnvironmentAttributeProbe;
import net.minecraft.world.attribute.EnvironmentAttributes;
import org.joml.Vector3f;
import org.joml.Vector3fc;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/** Clouds vanilla knows nothing of still take daylight away. */
@Mixin(EnvironmentAttributeProbe.class)
public class SkyLightMixin {
    @Inject(method = "getValue", at = @At("RETURN"), cancellable = true)
    private void metalrt$dim(EnvironmentAttribute<?> attribute, float partialTick, CallbackInfoReturnable<Object> cir) {
        if (attribute == EnvironmentAttributes.SKY_LIGHT_FACTOR && Weather.skyLight < 1) cir.setReturnValue((Float) cir.getReturnValue() * Weather.skyLight);
        // storm light is grey: vanilla's blue turns pale stone purple
        if (attribute == EnvironmentAttributes.SKY_LIGHT_COLOR && Weather.grey > 0 && cir.getReturnValue() instanceof Vector3fc c)
            cir.setReturnValue(new Vector3f(c).lerp(new Vector3f((c.x() + c.y() + c.z()) / 3), 0.8f * Weather.grey));
    }
}
