Small Ray Tracing Mod for minecraft 26.3 that reqires Metal 4 and MetalRender
# Built with Claude Code Sonnet 5.6

## Ray traced audio (experimental, off by default)

Turn it on under **Ray traced audio** in the MetalRT settings (Mod Menu). Switched off, sound is vanilla, and
Directional Audio goes back to what it was if this setting had changed it.
It works with ray traced graphics off too.

A Metal compute kernel traces a 128 x 64 x 128 block grid around you, and the results drive OpenAL's own
filters and reverb (EFX). Minecraft still does the mixing, distance fade and positioning, so nothing extra runs
on the audio thread.

| Feature | State |
| --- | --- |
| Multi-bounce reflections, three frequency bands, material absorption and scattering | Ray traced |
| Muffling through walls, partial cover, doors | Ray traced |
| Sound bending around edges | Approximation: one bend, Maekawa barrier formula. The sound does not move to the edge |
| Reverb length and level | Approximation: Eyring formula from the traced paths, played by one EAX reverb for the room you are in |
| Early reflections | Approximation: level and delay only, no direction, no impulse response |
| Underwater | Fixed filter, plus traced loss at the water surface |
| HRTF | Minecraft's own Directional Audio option |
| First instant of a sound | Straight line only, so a short sound around a corner starts too quiet |

Not used: a native Apple audio API or a custom convolver. Both would mean replacing Minecraft's sound engine.

Block changes are heard within half a second nearby, and can take several seconds at the edge of the grid.
Material values are in `config/metalrt-acoustics.json`.

Tests: `./gradlew testAcoustics` (kernel on synthetic scenes), `./gradlew runClientGameTest` (in game).
