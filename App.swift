import SwiftUI
import WebKit

@main struct HubLightsApp: App {
    @StateObject var hub = Hub()
    var body: some Scene {
        WindowGroup {
            Group {
                if hub.loggedIn { Home() } else { Login(hub: hub).ignoresSafeArea(edges: .bottom) }
            }.environmentObject(hub)
        }
    }
}

struct Login: UIViewRepresentable {
    let hub: Hub
    func makeCoordinator() -> Coordinator { Coordinator(hub) }
    func makeUIView(context: Context) -> WKWebView {
        let w = WKWebView()
        w.navigationDelegate = context.coordinator
        w.load(URLRequest(url: hub.loginURL))
        return w
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
    final class Coordinator: NSObject, WKNavigationDelegate {
        let hub: Hub
        init(_ hub: Hub) { self.hub = hub }
        func webView(_ w: WKWebView, decidePolicyFor a: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = a.request.url, url.scheme == "hubspace-app" else { return decisionHandler(.allow) }
            decisionHandler(.cancel)
            if let code = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "code" })?.value {
                Task { await hub.finishLogin(code) }
            }
        }
    }
}

struct Home: View {
    @EnvironmentObject var hub: Hub
    @State private var naming = false
    @State private var name = ""
    @State private var timer: Task<Void, Error>?
    var body: some View {
        NavigationStack {
            List {
                if let e = hub.error { Text(e).foregroundStyle(.red) }
                HStack {
                    Button("All on") { Task { await hub.all(true) } }.frame(maxWidth: .infinity)
                    Button("All off") { Task { await hub.all(false) } }.frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent)
                Section("Scenes (swipe to delete)") {
                    ForEach(hub.scenes.keys.sorted(), id: \.self) { s in
                        Button(s) { Task { await hub.applyScene(s) } }
                            .swipeActions { Button("Delete", role: .destructive) { hub.deleteScene(s) } }
                    }
                    Button("Save current as scene") { name = ""; naming = true }
                }
                Section("Sleep fade (keep app open)") {
                    if timer != nil {
                        Button("Cancel timer") { timer?.cancel(); timer = nil }
                    } else {
                        ForEach([5, 15, 30], id: \.self) { m in
                            Button("Fade off over \(m) min") {
                                UIApplication.shared.isIdleTimerDisabled = true
                                timer = Task {
                                    try await hub.fadeOff(minutes: m)
                                    timer = nil
                                    UIApplication.shared.isIdleTimerDisabled = false
                                }
                            }
                        }
                    }
                }
                ForEach(hub.devices) { d in
                    Section(d.name) { ForEach(d.controls) { ControlRow(device: d, control: $0) } }
                }
                Button("Log out", role: .destructive) { hub.logout() }
            }
            .navigationTitle("HubLights")
            .refreshable { await hub.load() }
            .task { await hub.load() }
            .alert("Scene name", isPresented: $naming) {
                TextField("Movie night", text: $name)
                Button("Save") { if !name.isEmpty { hub.saveScene(name) } }
                Button("Cancel", role: .cancel) {}
            }
        }
    }
}

struct ControlRow: View {
    @EnvironmentObject var hub: Hub
    let device: Device, control: Control
    @State private var level = 0.0
    var label: String { (control.inst ?? control.cls).replacingOccurrences(of: "-", with: " ").capitalized }
    func send(_ v: Any) { Task { await hub.set(device, control, v) } }
    var body: some View {
        if control.cls == "power" || control.cls == "toggle" {
            Toggle(label, isOn: Binding(get: { control.value as? String == "on" }, set: { send($0 ? "on" : "off") }))
        } else if control.cls == "color-rgb" {
            ColorPicker("Color", selection: Binding(get: { color }, set: { c in
                var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                UIColor(c).getRed(&r, green: &g, blue: &b, alpha: &a)
                func byte(_ x: CGFloat) -> Int { Int(min(max(x, 0), 1) * 255) }
                send(["color-rgb": ["r": byte(r), "g": byte(g), "b": byte(b)]])
            }), supportsOpacity: false)
        } else if let r = control.range {
            VStack(alignment: .leading) {
                Text("\(control.cls == "brightness" ? "Brightness" : "Warmth (K)"): \(Int(level))")
                Slider(value: $level, in: r.0...r.1, step: r.2) { editing in if !editing { send(Int(level)) } }
            }
            .onAppear { level = current(r.0) }
            .onChange(of: current(r.0)) { level = $0 }
        } else if !control.options.isEmpty {
            Picker(label, selection: Binding(get: { control.value.map { "\($0)" } ?? "" }, set: { send($0) })) {
                ForEach(control.options, id: \.self) { Text($0).tag($0) }
            }
        }
    }
    func current(_ low: Double) -> Double { control.value as? Double ?? low }
    var color: Color {
        let rgb = (control.value as? JSON)?["color-rgb"] as? JSON
        func part(_ k: String) -> Double { (rgb?[k] as? Double ?? 255) / 255 }
        return Color(red: part("r"), green: part("g"), blue: part("b"))
    }
}
