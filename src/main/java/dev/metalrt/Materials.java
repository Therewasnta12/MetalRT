package dev.metalrt;

/** Vanilla has no PBR textures, so material values are guessed from the block's name. */
final class Materials {
    private Materials() {
    }

    /** rgba8, red in the low byte. */
    static int color(String name, int mapColor, int light) {
        int rgb = mapColor;
        if (light > 0) { // many light sources have no map colour
            if (name.contains("soul")) rgb = 0x40C8FF;
            else if (name.contains("redstone")) rgb = 0xFF3020;
            else if (name.contains("sea_") || name.contains("beacon") || name.contains("end_rod")) rgb = 0xCFF4FF;
            else if (name.contains("portal") || name.contains("amethyst")) rgb = 0xA050FF;
            else rgb = 0xFFB060;
        }
        // worn iron fittings are far darker than their map colour
        if (name.contains("anvil") || name.contains("chain") || name.contains("cauldron") || name.contains("hopper")) rgb = 0x8F8F8F;
        // metals reflect by these values, not by their map colour (measured reflectance, gamma encoded)
        if (name.equals("iron_block")) rgb = 0xC4C6C7;
        else if (name.equals("gold_block")) rgb = 0xFFE49C;
        else if (name.equals("netherite_block")) rgb = 0x888385;
        else if (name.equals("copper_block") || name.equals("waxed_copper_block")) rgb = 0xF9D0C1;
        return 0xFF000000 | (rgb & 0x00FF00) | (rgb >> 16 & 0xFF) | (rgb & 0xFF) << 16;
    }

    /** roughness, metalness, emission in bytes 0-2; byte 3 is filled by the mesher. */
    static int props(String name, boolean water, int light) {
        float rough = 0.9f, metal = 0;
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
