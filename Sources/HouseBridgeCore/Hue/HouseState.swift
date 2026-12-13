import Foundation

/// One Hue light as it was (on/off, brightness, white temperature), kept only while it was connected (powered).
public struct HueLightSnapshot: Sendable, Equatable {
    public var id: String
    public var name: String
    public var on: Bool
    /// 0–100, when the bridge reports one.
    public var brightness: Double?
    /// nil when the light shows a color rather than a white temperature.
    public var mirek: Int?
}

/// A change that puts a light back as it was.
public struct HueLightRestore: Sendable, Equatable {
    public var id: String
    public var name: String
    public var on: Bool
    public var brightness: Double?
    public var mirek: Int?
}

/// What the house looked like just before a config reload: every connected Hue light and every Lutron switch. After the
/// new config is running, anything that differs is put back, so a reload never turns the lights in a room off.
public struct HouseState: Sendable {
    public var lights: [HueLightSnapshot] = []
    /// Lutron switch/dimmer full name → on.
    public var switches: [String: Bool] = [:]
    public var isEmpty: Bool { lights.isEmpty && switches.isEmpty }

    /// Lights to change so `current` matches `saved`. A light that is not connected now (no power) is left alone; a light
    /// that was on gets its brightness (and white temperature) back when it was switched off; one that was off and is on
    /// is switched off; one that is on in both only has a brightness that moved by 3 points or more put back.
    public static func plan(saved: [HueLightSnapshot], current: [HueLightSnapshot]) -> [HueLightRestore] {
        let now = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [HueLightRestore] = []
        for was in saved {
            guard let is_ = now[was.id] else { continue }
            switch (was.on, is_.on) {
            case (false, true):
                out.append(HueLightRestore(id: was.id, name: was.name, on: false, brightness: nil, mirek: nil))
            case (true, false):
                out.append(HueLightRestore(id: was.id, name: was.name, on: true, brightness: was.brightness, mirek: was.mirek))
            case (true, true):
                if let a = was.brightness, let b = is_.brightness, abs(a - b) >= 3 {
                    out.append(HueLightRestore(id: was.id, name: was.name, on: true, brightness: a, mirek: nil))
                }
            case (false, false): break
            }
        }
        return out
    }

    /// Lutron switches whose state differs from `saved` (name, wanted state).
    public static func switchPlan(saved: [String: Bool], current: [String: Bool]) -> [(name: String, on: Bool)] {
        saved.filter { name, on in current[name].map { $0 != on } ?? false }
            .map { (name: $0.key, on: $0.value) }.sorted { $0.name < $1.name }
    }
}

extension HueClient {
    /// Every light that is connected, with its state.
    public func lightSnapshots() async throws -> [HueLightSnapshot] {
        let lights = try await request("GET", "/resource/light")
        let connectivity = try await request("GET", "/resource/zigbee_connectivity")
        return HueClient.snapshots(lights: lights, connectivity: connectivity)
    }

    static func snapshots(lights: [JSON], connectivity: [JSON]) -> [HueLightSnapshot] {
        var status: [String: String] = [:]   // owner (device) id → status
        for c in connectivity {
            if let owner = (c["owner"] as? JSON)?["rid"] as? String, let s = c["status"] as? String { status[owner] = s }
        }
        return lights.compactMap { l in
            guard let id = l["id"] as? String, let name = (l["metadata"] as? JSON)?["name"] as? String,
                  let owner = (l["owner"] as? JSON)?["rid"] as? String, status[owner] == "connected" else { return nil }
            let ct = l["color_temperature"] as? JSON
            return HueLightSnapshot(id: id, name: name, on: (l["on"] as? JSON)?["on"] as? Bool ?? false,
                                    brightness: (l["dimming"] as? JSON)?["brightness"] as? Double,
                                    mirek: (ct?["mirek_valid"] as? Bool ?? false) ? ct?["mirek"] as? Int : nil)
        }
    }

    /// Sends the changes; returns the names that worked and the ones that did not (with why).
    public func apply(_ changes: [HueLightRestore]) async -> (done: [String], failed: [(name: String, error: Error)]) {
        var done: [String] = [], failed: [(name: String, error: Error)] = []
        for c in changes {
            var body: JSON = ["on": ["on": c.on]]
            if c.on {
                if let b = c.brightness { body["dimming"] = ["brightness": min(100, max(1, b))] }
                if let m = c.mirek { body["color_temperature"] = ["mirek": m] }
            }
            do { _ = try await request("PUT", "/resource/light/\(c.id)", body: body); done.append(c.name) }
            catch { failed.append((c.name, error)) }
        }
        return (done, failed)
    }
}
