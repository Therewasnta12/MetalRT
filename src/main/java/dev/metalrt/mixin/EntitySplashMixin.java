package dev.metalrt.mixin;

import dev.metalrt.MetalRT;
import net.minecraft.core.particles.ParticleOptions;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.level.Level;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Redirect;

/** Our own splash takes the place of vanilla's particles; the sound stays. */
@Mixin(Entity.class)
public class EntitySplashMixin {
    @Redirect(method = "doWaterSplashEffect", at = @At(value = "INVOKE",
            target = "Lnet/minecraft/world/level/Level;addParticle(Lnet/minecraft/core/particles/ParticleOptions;DDDDDD)V"))
    private void metalrt$splash(Level level, ParticleOptions particle, double x, double y, double z, double dx, double dy, double dz) {
        if (!MetalRT.replacesSplash()) level.addParticle(particle, x, y, z, dx, dy, dz);
    }
}
