# MetalRTS

**MetalRTS** is a Ray Tracer that uses MetalRender rendering backend for Minecraft.
It uses **Apple's Metal Graphics API** to provide a custom Ray Tracing backend on Mac.

**DISCLAIMER: MetalRTS is not affiliated with, endorsed by, or associated/tied with Apple Inc. "Metal" refers to the standard Apple Metal graphics API, used under standard developer terms.

## Dependencies

| Dependency    | Required?                     | where to get                                                            |
| ------------- | ------------------------------ | ----------------------------------------------------------------------- |
| MetalRender | Required | [MetalRender](https://modrinth.com/mod/metalrender)|
| Fabric and API       | Required                      | [Fabric's official page](https://fabricmc.net/use/installer/) [Modrinth](https://modrinth.com/mod/fabric-api)                 |
| Java JVM 25   | Required      | [Oracle](https://www.oracle.com/au/java/technologies/downloads/#java25) [Azul Zulu](https://www.azul.com/downloads/?os=macos&architecture=arm-64-bit&package=jdk#zulu)|
| ModMenu       | Optional but it enables settings | [Modrinth](https://modrinth.com/mod/modmenu)                            

## Supported Devices

Please Note, All of these devices have to be on AT LEAST macOS 27 for best experience 

Any thing newer than 2020 or is a M1+ :>

## Features
Just a small metal ray tracing addon
 
---

## Incompatiblilties

The following mods are known not to work with MetalRender:
- ANY GOD DAMN METAL MOD ASIDE FROM METALRENDER
- Sodium, vulkan
- Iris, or any other shader mod  


# Customizations

You can configure the settings via the video settings and configure it from there

./gradlew runclient --no-daemon to run


