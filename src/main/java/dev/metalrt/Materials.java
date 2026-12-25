package dev.metalrt;

/** Vanilla has no PBR textures, so material values are guessed from the block's name. */
final class Materials {
    private Materials() {
    }

    /** rgb8, red in the low byte. The top byte is vanilla's light: open sky here, the mesher knows better. */
    static int color(String name, int mapColor, int light) {
        int rgb = mapColor;
        if (light > 0) rgb = lightColor(name);  // for light sources this is the colour they emit
        if (rgb == 0 && name.contains("glass")) rgb = 0xFFFFFF;  // clear glass has no map colour, and tints nothing
        // worn iron fittings are far darker than their map colour
        if (name.contains("anvil") || name.contains("chain") || name.contains("cauldron") || name.contains("hopper")) rgb = 0x8F8F8F;
        // metals reflect by these values, not by their map colour (measured reflectance, gamma encoded)
        if (name.equals("iron_block")) rgb = 0xC4C6C7;
        else if (name.equals("gold_block")) rgb = 0xFFE49C;
        else if (name.equals("netherite_block")) rgb = 0x888385;
        else if (name.equals("copper_block") || name.equals("waxed_copper_block")) rgb = 0xF9D0C1;
        return 0xF0000000 | (rgb & 0x00FF00) | (rgb >> 16 & 0xFF) | (rgb & 0xFF) << 16;
    }

    /** First match wins, so the specific names come before the general ones. */
    private static final String[][] LIGHTS = {
            { "end_portal", "30E0B0" }, { "end_gateway", "30E0B0" }, { "portal", "B040FF" }, { "soul", "30C8FF" },
            { "redstone_lamp", "FFC070" }, { "redstone", "FF2010" }, { "copper_bulb", "FFB060" },
            { "copper_torch", "60FF70" }, { "copper_lantern", "60FF70" }, { "copper_campfire", "60FF70" },
            { "sea_lantern", "B0F0FF" }, { "sea_pickle", "B0FF90" }, { "conduit", "80E8FF" }, { "beacon", "D0F4FF" },
            { "end_rod", "F0E8FF" }, { "glowstone", "FFD070" }, { "shroomlight", "FF9038" },
            { "verdant_froglight", "90FFA0" }, { "pearlescent_froglight", "F0A0FF" }, { "ochre_froglight", "FFE060" },
            { "lava", "FF5808" }, { "magma", "FF4808" }, { "fire", "FF8020" }, { "crying_obsidian", "9030FF" },
            { "respawn_anchor", "A040FF" }, { "amethyst", "C080FF" }, { "sculk", "20D0D0" }, { "glow_lichen", "80E0B0" },
            { "ender_chest", "40D0A0" }, { "torch", "FFA040" }, { "lantern", "FFA848" }, { "vines", "FFB030" } };

    static int lightColor(String name) {
        for (String[] l : LIGHTS) if (name.contains(l[0])) return Integer.parseInt(l[1], 16);
        return 0xFFB060;
    }

    /** What a non-metal reflects when looked at straight on; most are close to 4%. */
    private static float f0(String name, boolean water) {
        if (water) return 0.02f;
        // clear ice mirrors more than the real 2% on purpose: bright as it is, a physical reflection barely shows
        if (name.equals("ice") || name.equals("frosted_ice")) return 0.25f;
        if (name.contains("diamond_block")) return 0.17f;
        if (name.contains("emerald_block") || name.contains("lapis_block") || name.contains("ice")) return 0.08f;
        return 0.04f;
    }

    /** roughness, metalness (1, or below a half the F0 of a non-metal), emission in bytes 0-2; byte 3 is filled by the mesher. */
    static int props(String name, boolean water, int light) {
        float rough = 0.9f, metal = f0(name, water);
        boolean weathered = name.contains("ore") || name.contains("oxidized") || name.contains("weathered")
                || name.startsWith("raw_");
        boolean pack = Config.on("pbrPack");
        if (water) rough = 0.03f;
        else if (pack && !weathered && (name.contains("diamond_block") || name.contains("emerald_block")
                || name.contains("lapis_block") || name.contains("redstone_block") || name.contains("amethyst_block")
                || name.contains("quartz") || name.contains("obsidian") || name.contains("glazed") || name.contains("ice"))) {
            rough = 0.04f;  // the pack's polished surfaces mirror sharply
        }
        else if (!weathered && (name.contains("iron_block") || name.contains("gold_block") || name.contains("copper")
                || name.contains("netherite_block"))) {
            rough = name.contains("gold") ? 0.08f : name.contains("copper") ? 0.18f : name.contains("netherite") ? 0.3f : 0.13f;
            metal = 1;
        } else if (!weathered && (name.contains("anvil") || name.contains("chain") || name.contains("cauldron")
                || name.contains("hopper") || name.startsWith("iron_") || name.equals("bell"))) {
            rough = 0.45f;
            metal = 1;
        } else if (name.contains("glazed")) rough = 0.06f;
        else if (name.equals("ice") || name.equals("frosted_ice")) rough = 0.05f;  // clear ice is nearly a mirror
        else if (name.contains("ice") || name.contains("diamond_block") || name.contains("emerald_block")) rough = 0.12f;
        else if (name.contains("obsidian") || name.contains("lapis_block") || name.contains("amethyst")) rough = 0.2f;
        else if (name.startsWith("polished") || name.contains("quartz") || name.contains("prismarine")
                || name.contains("purpur")) rough = 0.3f;
        else if (name.contains("concrete") || name.contains("terracotta")) rough = 0.75f;
        else if (name.contains("planks") || name.startsWith("smooth_")) rough = 0.65f;
        // unpolished stone keeps a broad, faint sheen
        else if (!name.contains("redstone") && (name.contains("stone") || name.contains("deepslate") || name.contains("andesite")
                || name.contains("diorite") || name.contains("granite"))) rough = 0.72f;
        return (int) (rough * 255) | (int) (metal * 255) << 8 | (light * 17) << 16;
    }
}
