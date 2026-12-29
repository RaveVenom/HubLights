import Foundation
import CryptoKit

typealias JSON = [String: Any]
let authBase = "https://accounts.hubspaceconnect.com/auth/realms/thd/protocol/openid-connect"
let redirect = "hubspace-app://loginredirect"

struct Control: Identifiable {
    let cls: String, inst: String?
    var value: Any?
    var range: (Double, Double, Double)?
    var options: [String]
    var id: String { cls + "/" + (inst ?? "") }
}
struct Device: Identifiable {
    let id: String, name: String, kind: String
    var controls: [Control]
}

func random() -> String { UUID().uuidString + UUID().uuidString }
func b64url(_ d: Data) -> String {
    d.base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

@MainActor final class Hub: ObservableObject {
    @Published var loggedIn = UserDefaults.standard.string(forKey: "refresh") != nil
    @Published var devices: [Device] = []
    @Published var error: String?
    @Published var scenes: [String: Data] = UserDefaults.standard.dictionary(forKey: "scenes") as? [String: Data] ?? [:]
    let verifier = random()
    private var token = "", expires = Date.distantPast, account = ""

    var loginURL: URL {
        var c = URLComponents(string: authBase + "/auth")!
        c.queryItems = ["client_id": "hubspace_android", "response_type": "code", "redirect_uri": redirect,
            "scope": "openid offline_access", "code_challenge_method": "S256",
            "code_challenge": b64url(Data(SHA256.hash(data: Data(verifier.utf8))))]
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        return c.url!
    }
    private func grant(_ fields: [String: String]) async throws {
        var r = URLRequest(url: URL(string: authBase + "/token")!)
        r.httpMethod = "POST"
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var c = URLComponents()
        c.queryItems = fields.merging(["client_id": "hubspace_android"]) { a, _ in a }.map { URLQueryItem(name: $0.key, value: $0.value) }
        r.httpBody = c.percentEncodedQuery?.data(using: .utf8)
        let j = try await send(r) as? JSON ?? [:]
        guard let t = j["access_token"] as? String else { throw URLError(.userAuthenticationRequired) }
        token = t
        expires = Date().addingTimeInterval((j["expires_in"] as? Double ?? 100) - 20)
        if let f = j["refresh_token"] as? String { UserDefaults.standard.set(f, forKey: "refresh") }
    }
    private func send(_ r: URLRequest) async throws -> Any {
        let (d, res) = try await URLSession.shared.data(for: r)
        let code = (res as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            throw NSError(domain: "Hubspace", code: code, userInfo: [NSLocalizedDescriptionKey: "Hubspace returned error \(code)"])
        }
        return d.isEmpty ? JSON() : try JSONSerialization.jsonObject(with: d)
    }
    private func api(_ url: String, body: JSON? = nil) async throws -> Any {
        if Date() > expires {
            try await grant(["grant_type": "refresh_token", "refresh_token": UserDefaults.standard.string(forKey: "refresh") ?? ""])
        }
        var r = URLRequest(url: URL(string: url)!)
        r.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let body {
            r.httpMethod = "PUT"
            r.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return try await send(r)
    }
    func run(_ work: () async throws -> Void) async {
        do { try await work(); error = nil } catch { self.error = error.localizedDescription }
    }
    func finishLogin(_ code: String) async {
        await run {
            try await grant(["grant_type": "authorization_code", "code": code, "redirect_uri": redirect, "code_verifier": verifier])
            loggedIn = true
        }
    }
    func logout() { UserDefaults.standard.removeObject(forKey: "refresh"); token = ""; expires = .distantPast; account = ""; devices = []; loggedIn = false }

    func load() async {
        await run {
            if account.isEmpty {
                let me = try await api("https://api2.afero.net/v1/users/me") as? JSON
                let access = (me?["accountAccess"] as? [JSON])?.first?["account"] as? JSON
                account = access?["accountId"] as? String ?? ""
            }
            let list = try await api("https://semantics2.afero.net/v1/accounts/\(account)/metadevices?expansions=state") as? [JSON] ?? []
            devices = list.compactMap { d in
                guard d["typeId"] as? String == "metadevice.device", let id = d["id"] as? String else { return nil }
                let desc = d["description"] as? JSON
                let states = (d["state"] as? JSON)?["values"] as? [JSON] ?? []
                let controls: [Control] = (desc?["functions"] as? [JSON] ?? []).compactMap { f in
                    guard let cls = f["functionClass"] as? String,
                          ["power", "toggle", "brightness", "color-temperature", "color-rgb", "color-mode"].contains(cls) else { return nil }
                    let inst = f["functionInstance"] as? String
                    let values = f["values"] as? [JSON] ?? []
                    let rg = values.compactMap { $0["range"] as? JSON }.first
                    var range: (Double, Double, Double)?
                    if let a = rg?["min"] as? Double, let b = rg?["max"] as? Double, a < b { range = (a, b, max(rg?["step"] as? Double ?? 1, 1)) }
                    let value = states.first { $0["functionClass"] as? String == cls && $0["functionInstance"] as? String == inst }?["value"]
                    return Control(cls: cls, inst: inst, value: value, range: range, options: values.compactMap { $0["name"] as? String })
                }
                let kind = (desc?["device"] as? JSON)?["deviceClass"] as? String ?? ""
                return controls.isEmpty ? nil : Device(id: id, name: d["friendlyName"] as? String ?? "Device", kind: kind, controls: controls)
            }.sorted { $0.name < $1.name }
        }
    }
    private func entry(_ cls: String, _ inst: String?, _ v: Any) -> JSON {
        var e: JSON = ["functionClass": cls, "value": v, "lastUpdateTime": Int(Date().timeIntervalSince1970)]
        if let inst { e["functionInstance"] = inst }
        return e
    }
    private func put(_ id: String, _ values: [JSON]) async {
        await run { _ = try await api("https://semantics2.afero.net/v1/accounts/\(account)/metadevices/\(id)/state", body: ["metadeviceId": id, "values": values]) }
    }
    func set(_ d: Device, _ c: Control, _ v: Any) async {
        if let i = devices.firstIndex(where: { $0.id == d.id }), let k = devices[i].controls.firstIndex(where: { $0.id == c.id }) { devices[i].controls[k].value = v }
        await put(d.id, [entry(c.cls, c.inst, v)])
    }
    func all(_ on: Bool) async {
        for d in devices {
            for c in d.controls where c.cls == "power" || c.cls == "toggle" { await set(d, c, on ? "on" : "off") }
        }
    }
    func saveScene(_ name: String) {
        let snap: [JSON] = devices.map { d in ["id": d.id, "values": d.controls.compactMap { c in c.value.map { entry(c.cls, c.inst, $0) } }] }
        scenes[name] = try? JSONSerialization.data(withJSONObject: snap)
        UserDefaults.standard.set(scenes, forKey: "scenes")
    }
    func deleteScene(_ name: String) { scenes[name] = nil; UserDefaults.standard.set(scenes, forKey: "scenes") }
    func applyScene(_ name: String) async {
        guard let data = scenes[name], let snap = try? JSONSerialization.jsonObject(with: data) as? [JSON] else { return }
        for s in snap { if let id = s["id"] as? String, let v = s["values"] as? [JSON] { await put(id, v) } }
        await load()
    }
    // Dims every dimmable light step by step, then turns everything off.
    func fadeOff(minutes: Int) async throws {
        let start = devices
        for step in 1...10 {
            try await Task.sleep(nanoseconds: UInt64(minutes) * 6_000_000_000)
            for d in start {
                for c in d.controls where c.cls == "brightness" {
                    if let v = c.value as? Double { await set(d, c, max(1, Int(v * Double(10 - step) / 10))) }
                }
            }
        }
        await all(false)
    }
}
