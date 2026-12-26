package dev.metalrt;

import net.minecraft.client.model.geom.builders.UVPair;
import net.minecraft.client.renderer.texture.SpriteContents;
import net.minecraft.client.renderer.texture.TextureAtlasSprite;
import net.minecraft.client.resources.model.geometry.BakedQuad;

import java.util.ArrayList;
import java.util.IdentityHashMap;
import java.util.List;
import java.util.Map;

/** The opaque parts of a textured model quad as rectangles: rays do not read textures, so holes must be geometry. */
final class Cutout {
    private Cutout() {
    }

    private static final Map<BakedQuad, float[]> CACHE = new IdentityHashMap<>(); // client thread only

    /** Twelve floats per rectangle: four corners in the model's own space. step: texels per cell tested. */
    static float[] of(BakedQuad quad, int step) {
        return CACHE.computeIfAbsent(quad, q -> cut(q, step));
    }

    static void clear() {
        CACHE.clear();
    }

    private static float[] cut(BakedQuad q, int step) {
        TextureAtlasSprite sprite = q.materialInfo().sprite();
        SpriteContents image = sprite.contents();
        float[][] p = new float[4][], t = new float[4][]; // position, and texel within the sprite
        float left = Float.MAX_VALUE, top = Float.MAX_VALUE, right = -Float.MAX_VALUE, bottom = -Float.MAX_VALUE;
        for (int i = 0; i < 4; i++) {
            var at = q.position(i);
            p[i] = new float[] { at.x(), at.y(), at.z() };
            long uv = q.packedUV(i);
            t[i] = new float[] { (UVPair.unpackU(uv) - sprite.getU0()) / (sprite.getU1() - sprite.getU0()) * image.width(),
                    (UVPair.unpackV(uv) - sprite.getV0()) / (sprite.getV1() - sprite.getV0()) * image.height() };
            left = Math.min(left, t[i][0]);
            right = Math.max(right, t[i][0]);
            top = Math.min(top, t[i][1]);
            bottom = Math.max(bottom, t[i][1]);
        }
        int x0 = Math.max((int) Math.floor(left + 0.01f), 0), x1 = Math.min((int) Math.ceil(right - 0.01f), image.width());
        int y0 = Math.max((int) Math.floor(top + 0.01f), 0), y1 = Math.min((int) Math.ceil(bottom - 0.01f), image.height());
        List<int[]> rects = new ArrayList<>(); // x, y, x end, y end
        boolean holes = false;
        for (int y = y0; y < y1; y += step)
            for (int x = x0; x < x1; ) {
                if (!opaque(image, x, y, step, x1, y1)) {
                    holes = true;
                    x += step;
                    continue;
                }
                int end = x + step;
                while (end < x1 && opaque(image, end, y, step, x1, y1)) end += step;
                end = Math.min(end, x1);
                int low = Math.min(y + step, y1);
                boolean grown = false;
                for (int[] r : rects)
                    if (r[0] == x && r[2] == end && r[3] == y) {
                        r[3] = low;
                        grown = true;
                        break;
                    }
                if (!grown) rects.add(new int[] { x, y, end, low });
                x = end;
            }
        // corner 0 and its two neighbours span the face, in space and on the texture alike
        float ax = t[1][0] - t[0][0], ay = t[1][1] - t[0][1], bx = t[3][0] - t[0][0], by = t[3][1] - t[0][1];
        float det = ax * by - ay * bx;
        if (!holes || Math.abs(det) < 1e-4f) {
            float[] whole = new float[12];
            for (int i = 0; i < 4; i++) System.arraycopy(p[i], 0, whole, i * 3, 3);
            return rects.isEmpty() && holes ? new float[0] : whole;
        }
        float[] out = new float[rects.size() * 12];
        int n = 0;
        for (int[] r : rects) {
            float[] xs = { r[0], r[2], r[2], r[0] }, ys = { r[1], r[1], r[3], r[3] };
            for (int i = 0; i < 4; i++) {
                float dx = xs[i] - t[0][0], dy = ys[i] - t[0][1];
                float a = (dx * by - dy * bx) / det, b = (ax * dy - ay * dx) / det;
                for (int j = 0; j < 3; j++) out[n++] = p[0][j] + a * (p[1][j] - p[0][j]) + b * (p[3][j] - p[0][j]);
            }
        }
        return out;
    }

    /** A cell casts if at least a quarter of it is painted, so thin stems survive. */
    private static boolean opaque(SpriteContents image, int x, int y, int step, int x1, int y1) {
        int painted = 0, all = 0;
        for (int v = y; v < Math.min(y + step, y1); v++)
            for (int u = x; u < Math.min(x + step, x1); u++, all++) if (!image.isTransparent(0, u, v)) painted++;
        return painted * 4 >= all;
    }
}
