package dev.metalrt.mixin;

import dev.metalrt.MetalRT;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** Minecraft's and MetalRender's flat rain curtains stay away while we draw rain and snow. Sound and splashes stay. */
@Mixin(targets = { "net.minecraft.client.renderer.WeatherEffectRenderer", "com.pebbles_boon.metalrender.render.MetalWeatherRenderer" })
public class WeatherMixin {
    @Inject(method = { "render", "renderOit" }, at = @At("HEAD"), cancellable = true, require = 1)
    private void metalrt$hide(CallbackInfo ci) {
        if (MetalRT.ownsWeather()) ci.cancel();
    }
}
