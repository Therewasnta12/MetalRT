package dev.metalrt.mixin;

import com.mojang.blaze3d.audio.Listener;
import dev.metalrt.Acoustics;
import net.minecraft.client.sounds.ChannelAccess;
import net.minecraft.client.sounds.SoundEngine;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(SoundEngine.class)
abstract class SoundEngineMixin {
    @Shadow
    private boolean loaded;
    @Shadow
    @Final
    private ChannelAccess channelAccess;
    @Shadow
    @Final
    private Listener listener;

    @Inject(method = "tick", at = @At("TAIL"))
    private void metalrt$acoustics(boolean paused, CallbackInfo ci) {
        if (loaded) Acoustics.tick(channelAccess, listener.getTransform());
    }

    @Inject(method = "loadLibrary", at = @At("TAIL"))
    private void metalrt$newContext(CallbackInfo ci) {
        Acoustics.forget();
    }
}
