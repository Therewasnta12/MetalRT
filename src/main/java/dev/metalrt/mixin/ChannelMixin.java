package dev.metalrt.mixin;

import com.mojang.blaze3d.audio.Channel;
import dev.metalrt.AcousticSource;
import dev.metalrt.Acoustics;
import net.minecraft.world.phys.Vec3;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(Channel.class)
abstract class ChannelMixin implements AcousticSource {
    @Shadow
    @Final
    private int source;

    @Unique
    private Vec3 metalrt$at;
    @Unique
    private boolean metalrt$relative, metalrt$unattenuated;
    @Unique
    private float[] metalrt$values;

    @Inject(method = "setSelfPosition", at = @At("HEAD"))
    private void metalrt$position(Vec3 position, CallbackInfo ci) {
        metalrt$at = position;
    }

    @Inject(method = "setRelative", at = @At("HEAD"))
    private void metalrt$relative(boolean relative, CallbackInfo ci) {
        metalrt$relative = relative;
    }

    @Inject(method = "disableAttenuation", at = @At("HEAD"))
    private void metalrt$unattenuated(CallbackInfo ci) {
        metalrt$unattenuated = true;
    }

    @Inject(method = "play", at = @At("HEAD"))
    private void metalrt$starting(CallbackInfo ci) {
        Acoustics.starting(this);
    }

    @Override
    public int metalrt$source() {
        return source;
    }

    @Override
    public Vec3 metalrt$position() {
        return metalrt$relative || metalrt$unattenuated ? null : metalrt$at;
    }

    @Override
    public float[] metalrt$filter() {
        return metalrt$values;
    }

    @Override
    public void metalrt$filter(float[] values) {
        metalrt$values = values;
    }
}
