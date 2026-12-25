package dev.metalrt;

import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.LivingEntity;
import net.minecraft.world.entity.item.ItemEntity;
import net.minecraft.world.item.BlockItem;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.item.Items;
import net.minecraft.world.level.block.state.BlockState;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;

/** This frame's light list for the shader: eight floats each, position, range, colour, 1 if carried by an entity. */
final class Lamps {
    static final int MAX = 256;
    private static final ByteBuffer BUFFER = ByteBuffer.allocateDirect(MAX * 32).order(ByteOrder.nativeOrder());

    /** Up to this far from the eye every block source is in the list. */
    static float reach;

    private Lamps() {
    }

    static int update(ClientLevel level, List<float[]> blocks, float partialTick, double eyeX, double eyeY, double eyeZ,
            int originX, int originY, int originZ) {
        BUFFER.clear();
        int limit = Math.min(Config.get("lampLimit"), MAX), count = 0;
        // carried and moving sources first: they are few and always matter
        for (Entity e : level.entitiesForRendering()) {
            if (count >= limit || e.isSpectator() || e.distanceToSqr(eyeX, eyeY, eyeZ) > 48 * 48) continue;
            int rgb = 0;
            float strength = 0;
            if (e instanceof ItemEntity item) {
                BlockState b = block(item.getItem());
                if (b != null) {
                    strength = b.getLightEmission() / 15f;
                    rgb = color(b);
                }
            } else if (e instanceof LivingEntity living) {
                for (ItemStack stack : new ItemStack[] { living.getMainHandItem(), living.getOffhandItem() }) {
                    BlockState b = block(stack);
                    float light = b != null ? b.getLightEmission() / 15f : stack.is(Items.LAVA_BUCKET) ? 1 : 0;
                    if (light > strength) {
                        strength = light;
                        rgb = b != null ? color(b) : 0xFF5808;
                    }
                }
            }
            String type = BuiltInRegistries.ENTITY_TYPE.getKey(e.getType()).getPath();
            if (strength == 0) {
                if (e.isOnFire()) rgb = 0xFF8020;
                else if (type.equals("blaze")) rgb = 0xFFA020;
                else if (type.equals("magma_cube")) rgb = 0xFF5010;
                else if (type.equals("glow_squid")) rgb = 0x40E0D0;
                else if (type.equals("end_crystal")) rgb = 0xE080FF;
                if (rgb != 0) strength = 0.7f;
            }
            if (strength == 0) continue;
            var p = e.getPosition(partialTick);
            put((float) (p.x - originX), (float) (p.y + e.getBbHeight() * 0.75 - originY), (float) (p.z - originZ),
                    strength, rgb, 1);
            count++;
        }
        for (float[] g : Fluids.glows()) {
            if (count >= limit) break;
            put(g[0] - originX, g[1] - originY, g[2] - originZ, g[3], 0xFF7018, 1);
            count++;
        }
        // then the block sources that reach nearest the camera
        List<float[]> near = new ArrayList<>(blocks);
        near.sort(Comparator.comparingDouble(l -> Math.sqrt((l[0] - eyeX) * (l[0] - eyeX)
                + (l[1] - eyeY) * (l[1] - eyeY) + (l[2] - eyeZ) * (l[2] - eyeZ)) - l[3] * 16));
        reach = 1e9f;
        for (float[] l : near) {
            if (count >= limit) {
                reach = (float) Math.sqrt((l[0] - eyeX) * (l[0] - eyeX) + (l[1] - eyeY) * (l[1] - eyeY) + (l[2] - eyeZ) * (l[2] - eyeZ));
                break;
            }
            put(l[0] - originX, l[1] - originY, l[2] - originZ, l[3], (int) l[4], 0);
            count++;
        }
        BUFFER.flip();
        Native.setLights(BUFFER, count);
        return count;
    }

    private static BlockState block(ItemStack stack) {
        if (!(stack.getItem() instanceof BlockItem item)) return null;
        BlockState state = item.getBlock().defaultBlockState();
        return state.getLightEmission() > 0 ? state : null;
    }

    private static int color(BlockState state) {
        return Materials.lightColor(BuiltInRegistries.BLOCK.getKey(state.getBlock()).getPath());
    }

    private static void put(float x, float y, float z, float strength, int rgb, float carried) {
        float s = Math.min(strength, 2);
        BUFFER.putFloat(x).putFloat(y).putFloat(z).putFloat(16 * Math.min(strength, 1.25f))
                .putFloat((rgb >> 16 & 255) / 255f * s).putFloat((rgb >> 8 & 255) / 255f * s)
                .putFloat((rgb & 255) / 255f * s).putFloat(carried);
    }
}
