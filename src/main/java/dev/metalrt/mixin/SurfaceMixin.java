package dev.metalrt.mixin;

import dev.metalrt.MetalRT;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Pseudo;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.ModifyVariable;

/** Frame interpolation needs MetalRender to sync to the display, whatever the VSync option says. */
@Pseudo
@Mixin(targets = "com.pebbles_boon.metalrender.backend.metal.MetalSurface", remap = false)
public class SurfaceMixin {
    // require 0: with another MetalRender interpolation is only less even
    @ModifyVariable(method = "setVsync", at = @At("HEAD"), argsOnly = true, require = 0)
    private boolean metalrt$sync(boolean vsync) {
        return vsync || MetalRT.interpolating();
    }
}
