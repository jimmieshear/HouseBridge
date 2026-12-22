import Foundation

public struct HueCredentials: Codable, Sendable {
    public var host: String
    public var appKey: String
}

public enum HueError: Error, CustomStringConvertible {
    case notPaired
    case linkButtonNotPressed
    case notFound(kind: String, name: String, available: [String])
    case http(HTTPFailure)
    case certificateChanged(host: String)
    case invalid(String)

    public var description: String {
        switch self {
        case .notPaired: return "Hue bridge is not paired. Run: housebridgectl pair-hue"
        case .linkButtonNotPressed: return "Press the round link button on the Hue bridge, then try again."
        case .notFound(let kind, let name, let available):
            return "No Hue \(kind) named “\(name)”. Available: \(available.sorted().joined(separator: ", "))"
        case .invalid(let message): return message
        case .http(let f): return "Hue bridge error: \(f)"
        case .certificateChanged(let host):
            return "The Hue bridge at \(host) presented a different certificate than the one pinned on first use (a bridge firmware update or reset does this). If you trust it, run: housebridgectl forget-host \(host)"
        }
    }
}

public struct HueInventory: Sendable {
    public struct Item: Sendable {
        public let id: String
        public let name: String
        public let groupedLightId: String?
        /// What it can do / what's in it, as short human-readable facts.
        public var details: [String] = []
        public var product: String = ""
        public var supportsColor = false
        public var supportsTemperature = false
        /// For rooms and zones: ids of the lights inside.
        public var lightIds: [String] = []
    }
    public struct SceneItem: Sendable {
        public let id: String
        public let name: String
        public let groupName: String?
        /// The white temperature the scene sets, e.g. "2900 K" or "2700–3200 K"; nil when it sets none.
        public var temperature: String? = nil
    }
    public var lights: [Item] = []
    public var rooms: [Item] = []
    public var zones: [Item] = []
    public var scenes: [SceneItem] = []

    /// Ids of every light in the named zones (case-insensitive; unknown names are ignored).
    func zoneLightIds(_ names: [String]) -> [String] {
        let wanted = Set(names.map { $0.lowercased() })
        return zones.filter { wanted.contains($0.name.lowercased()) }.flatMap(\.lightIds)
    }
}

/// Talks to a Hue bridge over the local CLIP v2 API.
public final class HueClient: @unchecked Sendable {
    public let credentials: HueCredentials
    private let session: URLSession
    private let hosts: KnownHosts
    private let lock = NSLock()
    private var cache: HueInventory?
    private var inflight: Task<HueInventory, Error>?
    /// The bridge is a small device: never more than a couple of requests at once (it answers 429 otherwise).
    private let gate = RequestGate(limit: 2)

    public init(credentials: HueCredentials, hosts: KnownHosts) {
        self.credentials = credentials
        self.hosts = hosts
        session = URLSession(configuration: .ephemeral, delegate: PinningDelegate(hosts: hosts), delegateQueue: nil)
    }

    // MARK: Pairing

    /// Requires the bridge's link button to have been pressed within the last 30 seconds.
    public static func pair(host: String, hosts: KnownHosts, appName: String = "housebridge") async throws -> HueCredentials {
        let session = URLSession(configuration: .ephemeral, delegate: PinningDelegate(hosts: hosts), delegateQueue: nil)
        var request = URLRequest(url: URL(string: "https://\(host)/api")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "devicetype": "\(appName)#\(Host.current().localizedName ?? "mac")",
            "generateclientkey": true,
        ])
        let (data, _) = try await session.data(for: request)
        guard let array = try parseJSON(data) as? [JSON], let first = array.first else {
            throw HueError.http(HTTPFailure(status: 0, body: String(decoding: data, as: UTF8.self)))
        }
        if let error = first["error"] as? JSON {
            if (error["type"] as? Int) == 101 { throw HueError.linkButtonNotPressed }
            throw HueError.http(HTTPFailure(status: 0, body: "\(error)"))
        }
        guard let success = first["success"] as? JSON, let key = success["username"] as? String else {
            throw HueError.http(HTTPFailure(status: 0, body: String(decoding: data, as: UTF8.self)))
        }
        return HueCredentials(host: host, appKey: key)
    }

    public static func load(from url: URL) -> HueCredentials? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(HueCredentials.self, from: data)
    }

    public static func save(_ credentials: HueCredentials, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(credentials).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    // MARK: Requests

    func request(_ method: String, _ path: String, body: JSON? = nil) async throws -> [JSON] {
        var request = URLRequest(url: URL(string: "https://\(credentials.host)/clip/v2\(path)")!)
        request.httpMethod = method
        request.timeoutInterval = 10
        request.setValue(credentials.appKey, forHTTPHeaderField: "hue-application-key")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        // 429 / 503 mean "too busy right now": wait (as long as the bridge asks, else 1 s, 2 s, 4 s) and try again.
        let final = request
        for attempt in 0..<4 {
            let data: Data, response: URLResponse
            do { (data, response) = try await gate.run { try await session.data(for: final) } }
            catch let error as URLError where error.code == .cancelled && hosts.takeMismatch(host: credentials.host) {
                throw HueError.certificateChanged(host: credentials.host)
            }
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            if (status == 429 || status == 503), attempt < 3 {
                let asked = http?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                try await Task.sleep(for: .seconds(min(asked ?? Double(1 << attempt), 10)))
                continue
            }
            guard (200..<300).contains(status) else {
                throw HueError.http(HTTPFailure(status: status, body: String(decoding: data, as: UTF8.self)))
            }
            let object = try parseJSON(data) as? JSON
            // A command Hue could not carry out (a light that is not reachable, a value it refuses) comes back as 207 or
            // even 200 with the reasons in "errors"; without this check the rule looks as if it worked.
            if method != "GET", let errors = object?["errors"] as? [JSON], !errors.isEmpty {
                let reasons = errors.compactMap { $0["description"] as? String }.joined(separator: "; ")
                let names = cachedNames()
                let what = HueClient.readable(path: path, names: names)
                throw HueError.http(HTTPFailure(status: status, body: "\(method) \(what): Hue refused: \(HueClient.readable(reasons.isEmpty ? String(decoding: data, as: UTF8.self) : reasons, names: names))"))
            }
            return object?["data"] as? [JSON] ?? []
        }
        throw HueError.http(HTTPFailure(status: 429, body: "Too Many Requests"))   // not reached; the last attempt throws above
    }

    // MARK: Names in messages

    /// id → name for every light, room, zone (and its grouped light) and scene of the last inventory, so error text can say
    /// "‘Hue outdoor wall 1’" instead of "5d874749-ccad-41b2-89a7-66706fa32994". Empty before the first inventory.
    func cachedNames() -> [String: String] {
        guard let inv = lock.withLock({ cache }) else { return [:] }
        var names: [String: String] = [:]
        for item in inv.lights + inv.rooms + inv.zones {
            names[item.id] = item.name
            if let g = item.groupedLightId { names[g] = item.name }
        }
        for scene in inv.scenes { names[scene.id] = scene.name }
        return names
    }

    /// Replaces every known id in `text` with ‘name’.
    static func readable(_ text: String, names: [String: String]) -> String {
        var out = text
        for (id, name) in names where out.contains(id) { out = out.replacingOccurrences(of: id, with: "‘\(name)’") }
        return out
    }

    /// "/resource/light/<id>" → "light ‘Name’"; any other path is returned as is.
    static func readable(path: String, names: [String: String]) -> String {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count == 3, parts[0] == "resource", let name = names[parts[2]] else { return path }
        return "\(parts[1].replacingOccurrences(of: "_", with: " ")) ‘\(name)’"
    }

    // MARK: State

    /// One small request, to learn whether the bridge answers (and still accepts our key).
    public func ping() async throws {
        _ = try await request("GET", "/resource/bridge")
    }

    /// Every light that can show a white temperature, with whether it is on and what it is showing.
    public func lightStates() async throws -> [HueLightState] {
        try await request("GET", "/resource/light").compactMap { l in
            guard let id = l["id"] as? String, let name = (l["metadata"] as? JSON)?["name"] as? String,
                  let ct = l["color_temperature"] as? JSON else { return nil }
            let schema = ct["mirek_schema"] as? JSON
            return HueLightState(id: id, name: name, on: (l["on"] as? JSON)?["on"] as? Bool ?? false,
                                 mirek: (ct["mirek_valid"] as? Bool ?? false) ? ct["mirek"] as? Int : nil,
                                 minMirek: schema?["mirek_minimum"] as? Int ?? 153, maxMirek: schema?["mirek_maximum"] as? Int ?? 500,
                                 brightness: (l["dimming"] as? JSON)?["brightness"] as? Double)
        }
    }

    /// True when every named light is connected to the bridge (Zigbee status), i.e. it has power. A light that is not found counts as not connected.
    public func lightsConnected(_ names: [String]) async throws -> Bool {
        let lights = try await request("GET", "/resource/light")
        let connectivity = try await request("GET", "/resource/zigbee_connectivity")
        return HueClient.allConnected(names: names, lights: lights, connectivity: connectivity)
    }

    /// True when every named light is connected and Hue reports it on (what "the light is on" means after a command).
    public func lightsOn(_ names: [String]) async throws -> Bool {
        let lights = try await request("GET", "/resource/light")
        let connectivity = try await request("GET", "/resource/zigbee_connectivity")
        return HueClient.allOn(names: names, lights: lights, connectivity: connectivity)
    }

    /// What Hue reports for each light, for log lines: "Front Porch: connected, on".
    public func lightsStatus(_ names: [String]) async -> String {
        guard let lights = try? await request("GET", "/resource/light"),
              let connectivity = try? await request("GET", "/resource/zigbee_connectivity") else { return "Hue did not answer" }
        return HueClient.describe(names: names, lights: lights, connectivity: connectivity)
    }

    static func describe(names: [String], lights: [JSON], connectivity: [JSON]) -> String {
        var status: [String: String] = [:]
        for c in connectivity {
            if let owner = (c["owner"] as? JSON)?["rid"] as? String, let s = c["status"] as? String { status[owner] = s }
        }
        return names.map { name in
            guard let light = lights.first(where: { (($0["metadata"] as? JSON)?["name"] as? String)?.lowercased() == name.lowercased() }) else { return "\(name): not found in Hue" }
            let owner = (light["owner"] as? JSON)?["rid"] as? String
            let on = (light["on"] as? JSON)?["on"] as? Bool
            return "\(name): \(owner.flatMap { status[$0] } ?? "connectivity unknown"), \(on.map { $0 ? "on" : "off" } ?? "state unknown")"
        }.joined(separator: "; ")
    }

    static func allOn(names: [String], lights: [JSON], connectivity: [JSON]) -> Bool {
        guard allConnected(names: names, lights: lights, connectivity: connectivity) else { return false }
        return names.allSatisfy { name in
            lights.first(where: { (($0["metadata"] as? JSON)?["name"] as? String)?.lowercased() == name.lowercased() })
                .flatMap { ($0["on"] as? JSON)?["on"] as? Bool } == true
        }
    }

    static func allConnected(names: [String], lights: [JSON], connectivity: [JSON]) -> Bool {
        var status: [String: String] = [:]   // owner (device) id → status
        for c in connectivity {
            if let owner = (c["owner"] as? JSON)?["rid"] as? String, let s = c["status"] as? String { status[owner] = s }
        }
        return names.allSatisfy { name in
            guard let light = lights.first(where: { (($0["metadata"] as? JSON)?["name"] as? String)?.lowercased() == name.lowercased() }),
                  let owner = (light["owner"] as? JSON)?["rid"] as? String else { return false }
            return status[owner] == "connected"
        }
    }

    /// Ids of the rooms and zones that currently have a scene recalled: a regular scene, or a smart scene (Natural light
    /// and other time-based ones, which move the lights through the day by themselves and must not be fought).
    public func activeSceneGroups() async throws -> Set<String> {
        let scenes = try await request("GET", "/resource/scene")
        let smart = (try? await request("GET", "/resource/smart_scene")) ?? []   // not every bridge has them
        return HueClient.activeGroups(scenes: scenes, smartScenes: smart)
    }

    static func activeGroups(scenes: [JSON], smartScenes: [JSON]) -> Set<String> {
        var out = Set<String>()
        for s in scenes {
            guard let active = (s["status"] as? JSON)?["active"] as? String, active != "inactive",
                  let group = (s["group"] as? JSON)?["rid"] as? String else { continue }
            out.insert(group)
        }
        for s in smartScenes {
            guard (s["state"] as? String) == "active", let group = (s["group"] as? JSON)?["rid"] as? String else { continue }
            out.insert(group)
        }
        return out
    }

    public func setColorTemperature(lightID: String, mirek: Int, transitionMs: Int = 400) async throws {
        _ = try await request("PUT", "/resource/light/\(lightID)",
                              body: ["color_temperature": ["mirek": mirek], "dynamics": ["duration": transitionMs]])
    }

    // MARK: Inventory

    /// Callers that ask while a fetch is already running share it, so startup does not send the same five requests twice.
    public func inventory(refresh: Bool = false) async throws -> HueInventory {
        let task: Task<HueInventory, Error>
        switch lock.withLock({ () -> (HueInventory?, Task<HueInventory, Error>?) in (refresh ? nil : cache, inflight) }) {
        case (let cached?, _): return cached
        case (_, let running?): return try await running.value
        default:
            task = Task { [self] in
                defer { lock.withLock { inflight = nil } }
                return try await loadInventory()
            }
            lock.withLock { inflight = task }
        }
        return try await task.value
    }

    private func loadInventory() async throws -> HueInventory {

        func named(_ items: [JSON]) -> [String: String] {
            var out: [String: String] = [:]
            for i in items { if let id = i["id"] as? String, let n = (i["metadata"] as? JSON)?["name"] as? String { out[id] = n } }
            return out
        }
        func groupedLight(_ item: JSON) -> String? {
            (item["services"] as? [JSON])?.first { ($0["rtype"] as? String) == "grouped_light" }?["rid"] as? String
        }

        async let lightsRaw = request("GET", "/resource/light")
        async let roomsRaw = request("GET", "/resource/room")
        async let zonesRaw = request("GET", "/resource/zone")
        async let scenesRaw = request("GET", "/resource/scene")
        async let devicesRaw = request("GET", "/resource/device")
        let (lights, rooms, zones, scenes, devices) = try await (lightsRaw, roomsRaw, zonesRaw, scenesRaw, devicesRaw)

        // device id → product name; light id → owning device id (rooms contain devices, zones contain lights)
        var products: [String: String] = [:]
        for d in devices {
            if let id = d["id"] as? String, let pd = d["product_data"] as? JSON {
                products[id] = [pd["manufacturer_name"] as? String, pd["product_name"] as? String].compactMap { $0 }.joined(separator: " ")
            }
        }
        var lightNameById: [String: String] = [:], lightNameByOwner: [String: String] = [:], lightIdByOwner: [String: String] = [:]
        for l in lights {
            guard let id = l["id"] as? String, let n = (l["metadata"] as? JSON)?["name"] as? String else { continue }
            lightNameById[id] = n
            if let owner = (l["owner"] as? JSON)?["rid"] as? String { lightNameByOwner[owner] = n; lightIdByOwner[owner] = id }
        }
        func capabilities(_ l: JSON) -> [String] {
            var c = ["on / off"]
            if l["dimming"] != nil { c.append("brightness 0–100%") }
            if let schema = (l["color_temperature"] as? JSON)?["mirek_schema"] as? JSON,
               let lo = schema["mirek_minimum"] as? Int, let hi = schema["mirek_maximum"] as? Int, lo > 0, hi > 0 {
                c.append("color temperature \(1_000_000 / hi)–\(1_000_000 / lo) K")
            } else if l["color_temperature"] != nil { c.append("color temperature") }
            if l["color"] != nil { c.append("full color") }
            if l["gradient"] != nil { c.append("gradient") }
            return c
        }
        func members(_ g: JSON) -> [String] {
            ((g["children"] as? [JSON]) ?? []).compactMap { child in
                guard let rid = child["rid"] as? String else { return nil }
                return lightNameById[rid] ?? lightNameByOwner[rid]
            }.sorted()
        }

        var inv = HueInventory()
        inv.lights = lights.compactMap { l in
            guard let id = l["id"] as? String, let n = (l["metadata"] as? JSON)?["name"] as? String else { return nil }
            var item = HueInventory.Item(id: id, name: n, groupedLightId: nil)
            item.details = capabilities(l)
            item.supportsColor = l["color"] != nil
            item.supportsTemperature = l["color_temperature"] != nil
            item.product = ((l["owner"] as? JSON)?["rid"] as? String).flatMap { products[$0] } ?? ""
            return item
        }
        inv.rooms = rooms.compactMap { r in
            guard let id = r["id"] as? String, let n = (r["metadata"] as? JSON)?["name"] as? String else { return nil }
            var item = HueInventory.Item(id: id, name: n, groupedLightId: groupedLight(r))
            item.details = ["lights: " + (members(r).joined(separator: ", ").isEmpty ? "none" : members(r).joined(separator: ", "))]
            item.lightIds = ((r["children"] as? [JSON]) ?? []).compactMap { c in
                (c["rid"] as? String).flatMap { lightNameById[$0] != nil ? $0 : lightIdByOwner[$0] }
            }
            return item
        }
        inv.zones = zones.compactMap { z in
            guard let id = z["id"] as? String, let n = (z["metadata"] as? JSON)?["name"] as? String else { return nil }
            var item = HueInventory.Item(id: id, name: n, groupedLightId: groupedLight(z))
            item.details = ["lights: " + (members(z).joined(separator: ", ").isEmpty ? "none" : members(z).joined(separator: ", "))]
            item.lightIds = ((z["children"] as? [JSON]) ?? []).compactMap { c in
                (c["rid"] as? String).flatMap { lightNameById[$0] != nil ? $0 : lightIdByOwner[$0] }
            }
            return item
        }
        let groupNames = named(rooms).merging(named(zones)) { a, _ in a }
        inv.scenes = scenes.compactMap { s in
            guard let id = s["id"] as? String, let n = (s["metadata"] as? JSON)?["name"] as? String else { return nil }
            let group = (s["group"] as? JSON)?["rid"] as? String
            let mireks = ((s["actions"] as? [JSON]) ?? []).compactMap {
                (((($0["action"] as? JSON)?["color_temperature"]) as? JSON)?["mirek"]) as? Int
            }
            var item = HueInventory.SceneItem(id: id, name: n, groupName: group.flatMap { groupNames[$0] })
            if let lo = mireks.max(), let hi = mireks.min() {   // high mirek = low kelvin
                let a = Int((1_000_000 / Double(lo)).rounded()), b = Int((1_000_000 / Double(hi)).rounded())
                item.temperature = a == b ? "\(a) K" : "\(a)–\(b) K"
            }
            return item
        }
        lock.withLock { cache = inv }
        return inv
    }
}

/// Lets at most `limit` operations run at once; the rest wait their turn.
actor RequestGate {
    private let limit: Int
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    init(limit: Int) { self.limit = limit }

    func run<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
        if running >= limit { await withCheckedContinuation { waiting.append($0) } }
        else { running += 1 }
        defer { release() }
        return try await body()
    }

    private func release() {
        if waiting.isEmpty { running -= 1 } else { waiting.removeFirst().resume() }   // hand the slot straight to the next waiter
    }
}
