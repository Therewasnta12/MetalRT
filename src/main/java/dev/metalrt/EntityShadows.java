package dev.metalrt;

import com.mojang.blaze3d.vertex.PoseStack;
import com.mojang.blaze3d.vertex.VertexConsumer;
import net.minecraft.client.Minecraft;
import net.minecraft.client.model.Model;
import net.minecraft.client.renderer.SubmitNodeCollector;
import net.minecraft.client.renderer.entity.state.EntityRenderState;
import net.minecraft.client.renderer.state.level.CameraRenderState;
import net.minecraft.world.entity.Entity;

import java.lang.reflect.InvocationHandler;
import java.lang.reflect.Proxy;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;

/** Records the posed model triangles of nearby entities by running their renderers into a fake collector. */
final class EntityShadows {
    private static final int RANGE = 48; // blocks
    private static final int MAX_QUADS = 40_000;

    private final ByteBuffer vertices = ByteBuffer.allocateDirect(MAX_QUADS * 48).order(ByteOrder.nativeOrder());
    // a real class: a reflective proxy boxed eleven arguments for every vertex of every entity, every frame
    private final VertexConsumer sink = new VertexConsumer() {
        @Override
        public void addVertex(float x, float y, float z, int color, float u, float v, int overlay, int light, float nx,
                float ny, float nz) {
            if (vertices.remaining() >= 12) vertices.putFloat(x).putFloat(y).putFloat(z);
        }

        @Override public VertexConsumer addVertex(float x, float y, float z) { return this; }
        @Override public VertexConsumer setColor(int r, int g, int b, int a) { return this; }
        @Override public VertexConsumer setColor(int color) { return this; }
        @Override public VertexConsumer setUv(float u, float v) { return this; }
        @Override public VertexConsumer setUv1(int u, int v) { return this; }
        @Override public VertexConsumer setUv2(int u, int v) { return this; }
        @Override public VertexConsumer setUv3(float u, float v) { return this; }
        @Override public VertexConsumer setNormal(float x, float y, float z) { return this; }
        @Override public VertexConsumer setLineWidth(float width) { return this; }
    };
    private final SubmitNodeCollector collector = proxy(SubmitNodeCollector.class, (self, method, args) -> {
        if (method.isDefault()) return InvocationHandler.invokeDefault(self, method, args);
        if (method.getName().equals("order")) return self;
        if (method.getName().equals("submitModel")) capture(args[0], args[1], (PoseStack) args[2]);
        return null;
    });
    private boolean warned;

    private static <T> T proxy(Class<T> type, InvocationHandler handler) {
        return type.cast(Proxy.newProxyInstance(type.getClassLoader(), new Class<?>[] { type }, handler));
    }

    @SuppressWarnings("unchecked")
    private <S> void capture(Object model, Object state, PoseStack pose) {
        Model<? super S> m = (Model<? super S>) model;
        m.setupAnim((S) state);
        m.renderToBuffer(pose, sink, 0, 0, -1);
    }

    /** Positions are relative to the scene origin, like the terrain. */
    void collect(float partialTick, int originX, int originY, int originZ) {
        vertices.clear();
        Minecraft mc = Minecraft.getInstance();
        Entity viewer = mc.getCameraEntity();
        var dispatcher = mc.getEntityRenderDispatcher();
        CameraRenderState camera = new CameraRenderState();
        for (Entity e : mc.level.entitiesForRendering()) {
            if (viewer == null || e.isInvisible() || e.isSpectator() || e.distanceToSqr(viewer) > RANGE * RANGE) continue;
            try {
                EntityRenderState state = dispatcher.extractEntity(e, partialTick);
                dispatcher.submit(state, camera, state.x - originX, state.y - originY, state.z - originZ, new PoseStack(),
                        collector);
            } catch (Exception ex) { // a modded renderer that needs more than this loses only its shadow
                if (!warned) MetalRT.LOG.warn("No traced shadow for {}", e.getType(), ex);
                warned = true;
            }
        }
        Native.setEntities(vertices, vertices.position() / 48);
    }
}
