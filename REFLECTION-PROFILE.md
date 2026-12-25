# Reflection performance: where the GPU time goes

The three proposals below are now implemented on this branch. All numbers here are from before that, measured on `perf-engine` at `caa9135` (the corrected Phase 1).

## Summary

- In the reflection-heavy room, reflections cost about 23 of 54 ms per frame at 1708x960 Half, and about 17 of 48 ms at 2560x1600 Quarter.
- **The largest avoidable cost is the search for glass.** Every pixel fires a ray that looks only for glass. It costs about 4.3 ms, and 1.3% of those rays find any.
- Three changes are proposed below. Together they might save about 7-10 ms of 54 in this room. That sum is an estimate: they were not tested together.

## Ranked costs

Median GPU ms. "Heavy" is a room of iron, gold, copper, ice, water and glass. "Stone" is the same room in stone.

| # | Work | Heavy, Half | Heavy, full screen Quarter | Stone, Half | Stone, full screen Quarter |
|---|---|---|---|---|---|
| 1 | Reflection rays: structure traversal | 6.0 | 3.8 | 1.4 | 0.8 |
| 2 | Glass search, one ray per pixel | 4.3 | 2.7 | 0 | 0 |
| 3 | Lighting what the rays hit | 4.5 | 2.7 | 0.8 | 0.5 |
| | - of which measuring new light for the cache | 2.4 | 1.4 | 0.4 | 0.3 |
| | - of which exact sun shadows in sharp mirrors | 0.5 | 0.3 | 0 | 0 |
| 4 | Finding the surface, reading history, choosing rays | 3.5 | 2.3 | 3.3 | 2.2 |
| | - of which the slow path at edges | 1.2 | 0.8 | 1.0 | 0.7 |
| 5 | Temporal history | 2.1 | 1.4 | 1.8 | 1.2 |
| 6 | Composite: extra time with reflections on | 1.9 | 4.0 | 1.5 | 3.2 |
| 7 | Blur, two passes | 1.7 | 1.1 | 2.9 | 1.8 |
| 8 | Shading glass that was found | 0.8 | 0.6 | 0 | 0 |
| 9 | Reading the material of the hit | 0.1 | under 0.1 | 0.1 | 0.1 |
| | **`reflectKernel` in total (rows 1-4, 8, 9)** | **17.7** | **11.0** | **5.7** | **3.7** |

The parts of `reflectKernel` come from removing one step at a time. Steps overlap on a GPU, so they do not add up exactly.

What this says about each question in the brief:

- **Unnecessary rays:** yes, the glass search (row 2).
- **Roughness-based sampling:** already works for faint stone. Smooth mirrors are never reduced: the rule needs 8 frames of history, and their history is capped near 4.
- **Repeated material lookups:** not a problem, 0.1 ms.
- **Texture reads:** in the history pass, the 3x3 neighbourhood costs about 0.9 ms and reading old frames about 0.8 ms (Half).
- **Skipping tiles:** works, except that any glass in the scene marks every tile as busy.

## Proposals

### 1. Search for glass only where glass can be

Compute a tight box around the glass in each section, project the boxes onto the 8x8 tiles, and fire the glass ray only in tiles they touch.

- **Expected:** up to 4.3 ms at Half and 2.7 ms full screen in the heavy room. Nothing in scenes without glass, less in rooms with glass everywhere.
- **Visual risk:** low. The boxes always contain the glass, so none can be missed if the projection is right. Boxes that cross the camera plane need care.
- **Not measured:** how many tiles the boxes would cover.

### 2. Let settled mirrors reuse the last frame

With a still camera and valid history, trace smooth surfaces in half of the tiles each frame. Rough surfaces already do this.

- **Expected:** up to 4.7 ms at Half and 2.8 ms full screen. This is from a test that halved the rays on *every* surface, so it is the ceiling.
- **Visual risk:** medium. Moving mobs and water could look choppy or smear in mirrors. Water should be left out, and a tile should go back to full rate when its reflection changes.
- **Needs:** a check with a mob walking past a mirror before it is accepted.

### 3. Measure cached light less often from reflections

Reflections re-measure the light on surfaces the cache already knows. Do it a quarter as often for those. New surfaces are still measured at once.

- **Expected:** 1.6 ms at Half and 1.0 ms full screen in the heavy room, 0.2-0.3 ms in stone. Measured directly.
- **Visual risk:** low to medium. Off-screen parts of a reflection react more slowly when a lamp or the sun changes.
- **Size:** one line.

**Suggested order:** 1, 3, 2. The first two carry the least visual risk.

**Look at next:** the composite costs 4 ms extra full screen with reflections on. Its steps were not taken apart, so there is no proposal for it yet.

## How it was measured

- M2, still camera, dry weather, one room. Shader versions took turns every 32 frames in the same game. The first 12 frames after each switch were ignored.
- 40-80 frames per version. Exact copies of the normal shader agreed with it to within 0.2 ms.
- Composite cost is the difference between two rows of an earlier benchmark, reflections on and off, so it is less certain.
- Ray counts come from an earlier run of the reflection code. At Half, 21,498 of 1,639,680 glass rays found glass.
- One full run and two variants of another were thrown away: the first did not switch the reflection passes, and one variant disturbed the next.

**Not covered:** a moving camera, rain, other Macs, and picture quality of the proposals.

## Found on the way

`METALRT_AB`, the built-in shader comparison, did not switch passes that run on tiles. `runTiles` in `metalrt.mm` always uses the built-in shader, so comparisons of reflection passes show no difference. Fixed on this branch. The before/after numbers in pull request 12 use separate builds and are not affected.
