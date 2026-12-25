Small Ray Tracing Mod for minecraft 26.3 that reqires Metal 4 and MetalRender
# Built with Claude Code Sonnet 5.6

## Weather, sky and day cycle

One weather state (`Weather.java`) drives clouds, wind, fog, rain, snow, wet ground and daylight, so they always agree.
**Weather: Auto** follows the world and adds calm variety (clear, partly cloudy, overcast, morning fog and mist).
Any other choice only changes what you see and hear: mobs, crops and farmland still follow the world's real weather.

- Rain and snow stop at roofs and follow the biome of each column. Snow that settles is only drawn, no blocks change.
- **Day length** runs the real clock of a single player world. It does nothing on servers.
- **Emergency Mode** (F8) stops all of it, with the rest of the ray tracing, and gives the memory back.
- The presets Low, Medium, High and Ultra set how far drops are drawn along with everything else.

Test: `METALRT_PROFILE=1 METALRT_CINE=weather ./gradlew runClientGameTest`
