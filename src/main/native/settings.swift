// The settings menu as a Liquid Glass view over the game window. Java drives it through the four C functions at the end.
import AppKit
import SwiftUI

struct Setting: Decodable, Identifiable {
    let section, key, label, unit, help: String
    let min, max, def: Int
    var value: Int
    let names: [String]?
    var id: String { key }
}

struct Snapshot: Decodable {
    let emergency: String
    let settings: [Setting]
}

final class Model: ObservableObject {
    @Published var settings: [Setting] = []
    @Published var emergency = "OFF"
    @Published var tab = ""
    var events: [String] = []

    var tabs: [String] { settings.reduce(into: []) { if $0.last != $1.section { $0.append($1.section) } } }

    func load(_ json: String) {
        guard let state = try? JSONDecoder().decode(Snapshot.self, from: Data(json.utf8)) else { return }
        settings = state.settings
        emergency = state.emergency
        if tab.isEmpty { tab = tabs.first ?? "" }
    }

    func set(_ key: String, _ value: Int) {
        guard let i = settings.firstIndex(where: { $0.key == key }), settings[i].value != value else { return }
        settings[i].value = value
        events.append("\(key)=\(value)")
    }
}

struct Row: View {
    let setting: Setting
    let set: (Int) -> Void

    var body: some View {
        LabeledContent {
            // always laid out, so the control does not jump when it appears
            Button { set(setting.def) } label: { Image(systemName: "arrow.uturn.backward") }
                .buttonStyle(.borderless)
                .help("Reset to original value")
                .accessibilityLabel("Reset \(setting.label)")
                .opacity(setting.value == setting.def ? 0 : 1)
                .disabled(setting.value == setting.def)
                .accessibilityHidden(setting.value == setting.def)
            if let names = setting.names {
                Picker(setting.label, selection: Binding(get: { setting.value }, set: set)) {
                    ForEach(names.indices, id: \.self) { Text(names[$0]).tag($0) }
                }
                .labelsHidden().fixedSize()
            } else if setting.min == 0 && setting.max == 1 {
                Toggle(setting.label, isOn: Binding(get: { setting.value != 0 }, set: { set($0 ? 1 : 0) }))
                    .labelsHidden().toggleStyle(.switch)
            } else {
                HStack {
                    Slider(value: Binding(get: { Double(setting.value) }, set: { set(Int($0.rounded())) }),
                           in: Double(setting.min)...Double(setting.max)) { Text(setting.label) }
                        .labelsHidden().frame(width: 160)
                    Text("\(setting.value)\(setting.unit)").monospacedDigit().foregroundStyle(.secondary)
                        .frame(minWidth: 64, alignment: .trailing)
                }
            }
        } label: {
            Text(setting.label)
            if !setting.help.isEmpty { Text(setting.help) }
        }
    }
}

private let icons = [
    "General": "gearshape", "Sky": "sun.max", "Weather": "cloud.rain", "Clouds": "cloud", "Fog": "cloud.fog",
    "Global illumination": "light.max", "Colored lights": "lightbulb", "Ambient occlusion": "circle.lefthalf.filled",
    "Shadows": "shadow", "Reflections and PBR": "sparkles", "Water and effects": "water.waves", "Fluid physics": "drop",
    "Water impacts": "drop.circle", "Lava": "flame", "Bloom": "sun.haze", "Image": "photo", "Camera": "camera",
    "Denoiser": "wand.and.rays", "Ray traced audio": "speaker.wave.2",
]

// Human Interface Guidelines: system controls and appearance, Liquid Glass for the navigation layer only,
// a standard material behind the settings themselves.
struct SettingsMenu: View {
    @ObservedObject var model: Model

    var body: some View {
        GeometryReader { g in
            HStack(spacing: 0) {
                sidebar
                detail
            }
            .frame(width: min(g.size.width - 40, 760), height: min(g.size.height - 40, 520))
            .background(.regularMaterial, in: .rect(cornerRadius: 26))
            .frame(width: g.size.width, height: g.size.height)
        }
        .environment(\.controlActiveState, .key)
    }

    private var sidebar: some View {
        VStack(spacing: 8) {
            List(model.tabs, id: \.self, selection: Binding(get: { model.tab }, set: { model.tab = $0 ?? model.tab })) { name in
                Label(name, systemImage: icons[name] ?? "slider.horizontal.3")
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            Button(role: model.emergency == "OFF" ? nil : .destructive) { model.events.append("emergency") } label: {
                Label("Emergency Mode: \(model.emergency.capitalized)", systemImage: "exclamationmark.triangle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .padding([.horizontal, .bottom], 10)
        }
        .frame(width: 230)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .padding(8)
    }

    private var detail: some View {
        VStack(spacing: 0) {
            HStack {
                Text(model.tab).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { model.events.append("done") }.buttonStyle(.glassProminent)
            }
            .padding(.leading, 20).padding(.trailing, 16).padding(.top, 16)
            Form {
                ForEach(model.settings.filter { $0.section == model.tab }) { setting in
                    Row(setting: setting) { model.set(setting.key, $0) }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .id(model.tab) // a new tab starts at the top
        }
    }
}

/// Lets the first click on an unfocused window act, not only focus it.
private final class FirstClickHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// Everything below runs on the main thread: with -XstartOnFirstThread that is the game's render thread.
@MainActor private enum Overlay {
    static let model = Model()
    static var view: NSView?
    static var escape: Any?
    static var responder: NSResponder?

    static func open(_ json: String) -> Bool {
        guard let window = NSApp?.mainWindow ?? NSApp?.windows.first(where: { $0.isVisible }),
              let content = window.contentView else { return false }
        model.load(json)
        if view != nil { return true }
        model.events = []
        let host = FirstClickHost(rootView: SettingsMenu(model: model))
        host.sizingOptions = []
        host.frame = content.bounds
        host.autoresizingMask = [.width, .height]
        responder = window.firstResponder
        content.addSubview(host)
        view = host
        escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode != 53 { return event }
            MainActor.assumeIsolated { model.events.append("done") }
            return nil
        }
        return true
    }

    static func close() {
        if let escape { NSEvent.removeMonitor(escape) }
        escape = nil
        let window = view?.window
        view?.removeFromSuperview()
        view = nil
        window?.makeFirstResponder(responder)
    }
}

@_cdecl("mrtui_open") public func mrtuiOpen(_ json: UnsafePointer<CChar>) -> Bool {
    if !Thread.isMainThread { return false }
    let text = String(cString: json)
    return MainActor.assumeIsolated { Overlay.open(text) }
}

@_cdecl("mrtui_update") public func mrtuiUpdate(_ json: UnsafePointer<CChar>) {
    let text = String(cString: json)
    MainActor.assumeIsolated { Overlay.model.load(text) }
}

/// Writes what was clicked since the last call, one per line. What does not fit waits for the next call.
@_cdecl("mrtui_poll") public func mrtuiPoll(_ buffer: UnsafeMutablePointer<CChar>, _ capacity: Int) {
    MainActor.assumeIsolated {
        var out = ""
        while let next = Overlay.model.events.first, out.utf8.count + next.utf8.count + 1 < capacity {
            out += next + "\n"
            Overlay.model.events.removeFirst()
        }
        _ = out.withCString { strlcpy(buffer, $0, capacity) }
    }
}

@_cdecl("mrtui_close") public func mrtuiClose() {
    MainActor.assumeIsolated { Overlay.close() }
}
