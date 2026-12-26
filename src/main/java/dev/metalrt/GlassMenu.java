package dev.metalrt;

import com.google.gson.Gson;
import com.google.gson.JsonArray;
import com.google.gson.JsonObject;

import java.io.InputStream;
import java.lang.foreign.Arena;
import java.lang.foreign.FunctionDescriptor;
import java.lang.foreign.Linker;
import java.lang.foreign.MemorySegment;
import java.lang.foreign.SymbolLookup;
import java.lang.invoke.MethodHandle;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;

import static java.lang.foreign.ValueLayout.ADDRESS;
import static java.lang.foreign.ValueLayout.JAVA_BOOLEAN;
import static java.lang.foreign.ValueLayout.JAVA_LONG;

/** The Liquid Glass settings menu (settings.swift). If it cannot load, the screen draws itself instead. */
final class GlassMenu {
    private static MethodHandle open, update, poll, close;
    private static final MemorySegment EVENTS = Arena.global().allocate(4096);

    static {
        try (InputStream in = GlassMenu.class.getResourceAsStream("/libmetalrtui.dylib")) {
            Path lib = Files.createTempFile("libmetalrtui", ".dylib");
            lib.toFile().deleteOnExit();
            Files.copy(in, lib, StandardCopyOption.REPLACE_EXISTING);
            SymbolLookup symbols = SymbolLookup.libraryLookup(lib, Arena.global());
            Linker linker = Linker.nativeLinker();
            update = linker.downcallHandle(symbols.findOrThrow("mrtui_update"), FunctionDescriptor.ofVoid(ADDRESS));
            poll = linker.downcallHandle(symbols.findOrThrow("mrtui_poll"), FunctionDescriptor.ofVoid(ADDRESS, JAVA_LONG));
            close = linker.downcallHandle(symbols.findOrThrow("mrtui_close"), FunctionDescriptor.ofVoid());
            open = linker.downcallHandle(symbols.findOrThrow("mrtui_open"), FunctionDescriptor.of(JAVA_BOOLEAN, ADDRESS));
        } catch (Exception e) {
            MetalRT.LOG.warn("No Liquid Glass menu, using the plain one", e);
        }
    }

    static boolean open(String emergency) {
        if (open == null) return false;
        try (Arena arena = Arena.ofConfined()) {
            return (boolean) open.invokeExact(arena.allocateFrom(state(emergency)));
        } catch (Throwable e) {
            throw new IllegalStateException(e);
        }
    }

    static void update(String emergency) {
        try (Arena arena = Arena.ofConfined()) {
            update.invokeExact(arena.allocateFrom(state(emergency)));
        } catch (Throwable e) {
            throw new IllegalStateException(e);
        }
    }

    /** Clicks since the last call: "key=value", "emergency" or "done". */
    static String[] poll() {
        try {
            poll.invokeExact(EVENTS, EVENTS.byteSize());
        } catch (Throwable e) {
            throw new IllegalStateException(e);
        }
        String events = EVENTS.getString(0);
        return events.isEmpty() ? new String[0] : events.split("\n");
    }

    static void close() {
        try {
            close.invokeExact();
        } catch (Throwable e) {
            throw new IllegalStateException(e);
        }
    }

    private static String state(String emergency) {
        Gson gson = new Gson();
        JsonArray settings = new JsonArray();
        for (Config.Setting s : Config.SETTINGS) {
            if (s.key().equals("emergency")) continue; // has its own button
            JsonObject json = gson.toJsonTree(s).getAsJsonObject();
            json.addProperty("def", Config.original(s.key()));
            json.addProperty("value", Config.chosen(s.key()));
            settings.add(json);
        }
        JsonObject state = new JsonObject();
        state.addProperty("emergency", emergency);
        state.add("settings", settings);
        return state.toString();
    }
}
