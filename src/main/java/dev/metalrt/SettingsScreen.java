package dev.metalrt;

import net.minecraft.client.gui.GuiGraphicsExtractor;
import net.minecraft.client.gui.screens.Screen;
import net.minecraft.client.input.MouseButtonEvent;
import net.minecraft.network.chat.Component;

import java.util.List;

/** Liquid Glass through {@link GlassMenu}; the panel drawn here is what shows if that cannot load. */
final class SettingsScreen extends Screen {
    private static final int CARD = 26, GAP = 4, SIDE = 132, CONTROL = 110;
    private static final int ACCENT = 0xFF4C8DFF, PANEL = 0xF0101218, TEXT = 0xFFE8ECF4, DIM = 0xFF8A93A6;

    private final Screen parent;
    private final List<String> tabs = Config.SETTINGS.stream().map(Config.Setting::section).distinct().toList();
    private int tab, scroll, tabScroll;
    private Config.Setting dragging;
    private int left, top, right, bottom;

    private boolean glass;
    private String emergency;

    SettingsScreen(Screen parent) {
        super(Component.literal("MetalRT Ray Tracing"));
        this.parent = parent;
    }

    @Override
    protected void init() {
        int w = Math.min(width - 20, 460), h = Math.min(height - 20, 280);
        left = (width - w) / 2;
        top = (height - h) / 2;
        right = left + w;
        bottom = top + h;
        emergency = emergency(); // init runs again on every resize; opening twice only refreshes
        glass = GlassMenu.open(emergency);
    }

    private static String emergency() {
        return Config.on("emergency") ? "ON" : MetalRT.emergency() ? "AUTO" : "OFF";
    }

    /** No blur or dimming over the world: the glass needs something to refract. */
    @Override
    public void extractBackground(GuiGraphicsExtractor g, int mouseX, int mouseY, float partialTick) {
        if (!glass || minecraft.level == null) super.extractBackground(g, mouseX, mouseY, partialTick);
    }

    private void glassFrame() {
        boolean changed = false;
        for (String event : GlassMenu.poll()) {
            if (event.equals("done")) {
                onClose();
                return;
            }
            if (event.equals("emergency")) {
                MetalRT.toggleEmergency();
            } else {
                String[] pair = event.split("=");
                Config.set(pair[0], Integer.parseInt(pair[1]));
                // a preset moves many other values
                if (pair[0].equals("preset")) changed = true;
            }
        }
        if (changed || !emergency.equals(emergency())) GlassMenu.update(emergency = emergency());
    }

    private List<Config.Setting> shown() {
        return Config.SETTINGS.stream().filter(s -> s.section().equals(tabs.get(tab)) && !s.key().equals("emergency")).toList();
    }

    private int listTop() {
        return top + 26;
    }

    private int listBottom() {
        return bottom - 24;
    }

    private static boolean in(double x, double y, int x0, int y0, int x1, int y1) {
        return x >= x0 && x < x1 && y >= y0 && y < y1;
    }

    @Override
    public void extractRenderState(GuiGraphicsExtractor g, int mouseX, int mouseY, float partialTick) {
        if (glass) {
            glassFrame();
            return;
        }
        g.fill(left, top, right, bottom, PANEL);
        g.outline(left, top, right - left, bottom - top, 0xFF2A2F3D);
        g.fill(left + 1, top + 1, right - 1, top + 22, 0xFF181B24);
        g.text(font, "MetalRT", left + 10, top + 8, ACCENT);
        g.text(font, "Ray Tracing", left + 14 + font.width("MetalRT"), top + 8, DIM);

        g.enableScissor(left + 6, listTop(), left + SIDE, listBottom());
        for (int i = 0; i < tabs.size(); i++) {
            int y = listTop() + i * 20 - tabScroll;
            boolean hover = in(mouseX, mouseY, left + 6, Math.max(y, listTop()), left + SIDE, Math.min(y + 18, listBottom()));
            if (i == tab || hover) g.fill(left + 6, y, left + SIDE, y + 18, i == tab ? 0xFF25304A : 0xFF1C202B);
            if (i == tab) g.fill(left + 6, y, left + 8, y + 18, ACCENT);
            g.text(font, font.plainSubstrByWidth(tabs.get(i), SIDE - 16), left + 12, y + 5, i == tab ? TEXT : DIM);
        }

        g.disableScissor();
        boolean em = MetalRT.emergency();
        g.fill(right - 128, top + 3, right - 6, top + 20, em ? 0xFFD9362F : 0xFF4A2326);
        g.centeredText(font, "Emergency: " + emergency(), right - 67, top + 8,
                0xFFFFFFFF);

        String help = "";
        int x0 = left + SIDE + 8, x1 = right - 8;
        g.enableScissor(x0, listTop(), x1, listBottom());
        int y = listTop() - scroll;
        for (Config.Setting s : shown()) {
            boolean hover = in(mouseX, mouseY, x0, Math.max(y, listTop()), x1, Math.min(y + CARD, listBottom()));
            if (hover) help = s.help();
            g.fill(x0, y, x1, y + CARD, hover ? 0xFF232836 : 0xFF1A1E29);
            g.text(font, s.label(), x0 + 8, y + 9, TEXT);
            int v = Config.chosen(s.key());
            int cx = x1 - CONTROL - 8;
            if (s.isToggle()) {
                int px = x1 - 34;
                g.fill(px, y + 7, px + 26, y + 19, v != 0 ? ACCENT : 0xFF3A4050);
                g.fill(px + (v != 0 ? 16 : 2), y + 9, px + (v != 0 ? 24 : 10), y + 17, 0xFFFFFFFF);
            } else if (s.names() != null) {
                g.fill(cx, y + 5, x1 - 8, y + 21, 0xFF2B3142);
                g.centeredText(font, s.names()[v], cx + CONTROL / 2, y + 9, TEXT);
            } else {
                int knob = cx + (CONTROL - 4) * (v - s.min()) / (s.max() - s.min());
                g.fill(cx, y + 17, x1 - 8, y + 19, 0xFF3A4050);
                g.fill(cx, y + 17, knob, y + 19, ACCENT);
                g.fill(knob, y + 14, knob + 4, y + 22, 0xFFFFFFFF);
                g.centeredText(font, v + s.unit(), cx + CONTROL / 2, y + 4, DIM);
            }
            y += CARD + GAP;
        }
        g.disableScissor();

        g.text(font, font.plainSubstrByWidth(help, right - left - 80), left + 10, bottom - 15, DIM);
        boolean done = in(mouseX, mouseY, right - 60, bottom - 20, right - 8, bottom - 4);
        g.fill(right - 60, bottom - 20, right - 8, bottom - 4, done ? 0xFF6AA2FF : ACCENT);
        g.centeredText(font, "Done", right - 34, bottom - 16, 0xFFFFFFFF);
    }

    @Override
    public boolean mouseClicked(MouseButtonEvent event, boolean doubleClick) {
        if (glass) return true;
        double mx = event.x(), my = event.y();
        if (in(mx, my, right - 60, bottom - 20, right - 8, bottom - 4)) {
            onClose();
            return true;
        }
        if (in(mx, my, right - 128, top + 3, right - 6, top + 20)) {
            MetalRT.toggleEmergency();
            return true;
        }
        for (int i = 0; i < tabs.size(); i++) {
            int y = listTop() + i * 20 - tabScroll;
            if (in(mx, my, left + 6, Math.max(y, listTop()), left + SIDE, Math.min(y + 18, listBottom()))) {
                tab = i;
                scroll = 0;
                return true;
            }
        }
        if (my < listTop() || my >= listBottom()) return false;
        int y = listTop() - scroll;
        for (Config.Setting s : shown()) {
            if (in(mx, my, left + SIDE + 8, y, right - 8, y + CARD)) {
                if (s.isToggle()) {
                    Config.set(s.key(), Config.chosen(s.key()) != 0 ? 0 : 1);
                } else if (s.names() != null) { // right click goes back
                    int step = event.button() == 1 ? s.names().length - 1 : 1;
                    Config.set(s.key(), (Config.chosen(s.key()) + step) % s.names().length);
                } else if (mx >= right - 16 - CONTROL) {
                    dragging = s;
                    drag(mx);
                }
                return true;
            }
            y += CARD + GAP;
        }
        return false;
    }

    private void drag(double mx) {
        double t = Math.clamp((mx - (right - 16 - CONTROL)) / (CONTROL - 4), 0, 1);
        Config.set(dragging.key(), dragging.min() + (int) Math.round(t * (dragging.max() - dragging.min())));
    }

    @Override
    public boolean mouseDragged(MouseButtonEvent event, double dx, double dy) {
        if (dragging == null) return false;
        drag(event.x());
        return true;
    }

    @Override
    public boolean mouseReleased(MouseButtonEvent event) {
        dragging = null;
        return false;
    }

    @Override
    public boolean mouseScrolled(double x, double y, double dx, double dy) {
        if (glass) return true;
        if (x < left + SIDE) {
            tabScroll = Math.clamp(tabScroll - (int) (dy * 14), 0, Math.max(0, tabs.size() * 20 - (listBottom() - listTop())));
            return true;
        }
        int max = Math.max(0, shown().size() * (CARD + GAP) - (listBottom() - listTop()));
        scroll = Math.clamp(scroll - (int) (dy * 14), 0, max);
        return true;
    }

    @Override
    public void onClose() {
        minecraft.gui.setScreen(parent);
    }

    @Override
    public void removed() {
        if (glass) GlassMenu.close();
        Config.save();
    }
}
