import Foundation

// MARK: - Config

/// `thermostats:` – keeps a HomeKit thermostat Off at night and runs a small frost guard: when it is cold outside and the
/// house itself has got cold, turn the heat on until the house is warm again, then back Off.
public struct ThermostatConfig: Sendable, Equatable {
    /// The thermostat's name in Home.app. Its temperature is the indoor reading, so it must be in `home_sensors: devices:`.
    public var name: String
    /// Minutes after midnight when it is switched Off every night.
    public var offAtMinutes: Int = 23 * 60
    /// Heat starts when the indoor temperature is below this (°F) and the outdoor one is below `outdoorBelowF`.
    public var heatBelowF: Double = 60
    /// The heat target (°F); heating ends when the indoor temperature reaches it.
    public var heatToF: Double = 65
    public var outdoorBelowF: Double = 65
    public init(name: String) { self.name = name }
}

// MARK: - Planning (pure)

public enum ThermostatCommand: Sendable, Equatable {
    case off
    case heat(targetF: Double)
}

/// What to do now, given the temperatures. Pure so the tests can walk through a night. The controller reports a failed
/// command with `failed(_:)` so it is tried again on the next pass.
public struct ThermostatPlanner: Sendable, Equatable {
    public var config: ThermostatConfig
    /// A heating cycle of ours is running (started below `heatBelowF`, ends at `heatToF`).
    public private(set) var heating = false
    /// The nightly Off is due and has not been done yet.
    public private(set) var offPending = false

    public init(config: ThermostatConfig) { self.config = config }

    public mutating func nightFell() { offPending = true }

    public mutating func plan(indoorF: Double?, outdoorF: Double?) -> ThermostatCommand? {
        if heating {
            // The cycle outranks the nightly Off: the house is cold, so keep going until it is warm, then switch Off.
            guard let indoor = indoorF, indoor >= config.heatToF else { return nil }
            heating = false; offPending = false
            return .off
        }
        if let indoor = indoorF, let outdoor = outdoorF, indoor < config.heatBelowF, outdoor < config.outdoorBelowF {
            heating = true; offPending = false
            return .heat(targetF: config.heatToF)
        }
        if offPending { offPending = false; return .off }
        return nil
    }

    /// The command did not reach the thermostat: undo what `plan` assumed.
    public mutating func failed(_ command: ThermostatCommand) {
        switch command {
        case .heat: heating = false
        case .off: offPending = true
        }
    }

    /// True the first time it is called at or after `offAt` each day, for up to an hour after (a restart soon after the
    /// time still does it; a restart at breakfast does not undo the morning's heat). `doneDay` is the day already handled.
    public static func nightlyOffDue(now: Date, offAtMinutes: Int, doneDay: String?, calendar: Calendar = .current) -> (due: Bool, day: String) {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: now)
        let day = "\(c.year ?? 0)-\(c.month ?? 0)-\(c.day ?? 0)"
        let since = (c.hour ?? 0) * 60 + (c.minute ?? 0) - offAtMinutes
        return (since >= 0 && since < 60 && doneDay != day, day)
    }

    public static func fahrenheit(_ celsius: Double) -> Double { celsius * 9 / 5 + 32 }
    public static func celsius(_ fahrenheit: Double) -> Double { (fahrenheit - 32) * 5 / 9 }
}

// MARK: - Weather

/// Current outdoor temperature from Open-Meteo (free, no key): needs the Mac's internet access and `location:`.
public enum Weather {
    public static func url(_ location: GeoLocation) -> URL {
        URL(string: "https://api.open-meteo.com/v1/forecast?latitude=\(location.latitude)&longitude=\(location.longitude)&current=temperature_2m&temperature_unit=fahrenheit")!
    }

    public static func parse(_ data: Data) -> Double? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let current = obj["current"] as? [String: Any],
              let t = (current["temperature_2m"] as? NSNumber)?.doubleValue, t > -90, t < 150 else { return nil }
        return t
    }

    public static func fetch(_ location: GeoLocation) async throws -> Double {
        var request = URLRequest(url: url(location))
        request.timeoutInterval = 15
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, let t = parse(data) else {
            throw NSError(domain: "Weather", code: 1, userInfo: [NSLocalizedDescriptionKey: "Open-Meteo gave no usable temperature"])
        }
        return t
    }
}

// MARK: - Controller

/// Lets the sensor socket (made after the controller) carry its commands.
public final class HelperLineSender: @unchecked Sendable {
    private let lock = NSLock()
    private var server: HomeSensorServer?
    public init() {}
    public func attach(_ server: HomeSensorServer) { lock.withLock { self.server = server } }
    /// False when no helper is connected.
    func send(_ line: String) -> Bool { lock.withLock { server }?.send(line: line) ?? false }
}

public final class ThermostatController: @unchecked Sendable {
    private let configs: [ThermostatConfig]
    private let location: GeoLocation
    private let store: SensorStore
    private let sender: HelperLineSender
    private let log: @Sendable (LogEntry) -> Void
    private let lock = NSLock()
    private var waiters: [String: CheckedContinuation<(ok: Bool, detail: String), Never>] = [:]

    // Only touched from `run`.
    private var planners: [ThermostatPlanner]
    private var doneDay: [String?]
    private var outdoor: (fahrenheit: Double, date: Date)?
    private var lastWeatherTry = Date.distantPast
    private var warned = Set<String>()

    static let indoorMaxAge: TimeInterval = 30 * 60
    static let outdoorMaxAge: TimeInterval = 90 * 60

    public init(configs: [ThermostatConfig], location: GeoLocation, store: SensorStore, sender: HelperLineSender,
                log: @escaping @Sendable (LogEntry) -> Void) {
        self.configs = configs; self.location = location; self.store = store; self.sender = sender; self.log = log
        planners = configs.map { ThermostatPlanner(config: $0) }
        doneDay = Array(repeating: nil, count: configs.count)
    }

    /// Called for every line from the helper; picks out the answers to our commands.
    public func handle(line: String) {
        guard let data = line.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["t"] as? String == "result", let id = obj["id"] as? String else { return }
        let answer = (ok: obj["ok"] as? Bool ?? false, detail: obj["detail"] as? String ?? "")
        lock.withLock { waiters.removeValue(forKey: id) }?.resume(returning: answer)
    }

    public func run() async {
        // Let the helper connect and the first readings arrive, or the first pass only logs warnings about their absence.
        try? await Task.sleep(nanoseconds: 20_000_000_000)
        while !Task.isCancelled {
            await tick(now: Date())
            try? await Task.sleep(nanoseconds: 60_000_000_000)
        }
    }

    func tick(now: Date) async {
        await refreshWeather(now: now)
        let outdoorF = outdoor.flatMap { now.timeIntervalSince($0.date) < Self.outdoorMaxAge ? $0.fahrenheit : nil }
        for i in configs.indices {
            let config = configs[i]
            let night = ThermostatPlanner.nightlyOffDue(now: now, offAtMinutes: config.offAtMinutes, doneDay: doneDay[i])
            if night.due { doneDay[i] = night.day; planners[i].nightFell() }
            let indoorF = store.readings.first {
                $0.kind == "temperature" && $0.reachable && $0.name.caseInsensitiveCompare(config.name) == .orderedSame
                    && now.timeIntervalSince($0.date) < Self.indoorMaxAge
            }.map { ThermostatPlanner.fahrenheit($0.value) }
            if indoorF == nil { warnOnce("indoor:\(config.name)", "no recent temperature from '\(config.name)'; not heating until it reports") }
            else { warned.remove("indoor:\(config.name)") }
            if outdoorF == nil { warnOnce("outdoor", "no outdoor temperature (weather unavailable); not starting heat") }
            else { warned.remove("outdoor") }
            guard let command = planners[i].plan(indoorF: indoorF, outdoorF: outdoorF) else { continue }
            let why: String
            switch command {
            case .heat: why = String(format: "indoor %.1f°F, outdoor %.1f°F", indoorF ?? 0, outdoorF ?? 0)
            case .off: why = indoorF.map { String(format: "indoor %.1f°F", $0) } ?? "nightly"
            }
            let result = await send(command, to: config.name)
            if result.ok {
                log(LogEntry(category: "thermostat", message: "\(config.name): \(describe(command)) (\(why))"))
            } else {
                planners[i].failed(command)
                log(LogEntry(level: .warning, category: "thermostat", message: "\(config.name): could not set \(describe(command)): \(result.detail); will retry"))
            }
        }
    }

    private func describe(_ c: ThermostatCommand) -> String {
        switch c {
        case .off: return "Off"
        case .heat(let f): return String(format: "Heat to %.0f°F", f)
        }
    }

    private func warnOnce(_ key: String, _ message: String) {
        if warned.insert(key).inserted { log(LogEntry(level: .warning, category: "thermostat", message: message)) }
    }

    private func refreshWeather(now: Date) async {
        let age = outdoor.map { now.timeIntervalSince($0.date) } ?? .infinity
        guard age > 10 * 60, now.timeIntervalSince(lastWeatherTry) > 120 else { return }
        lastWeatherTry = now
        do { outdoor = (try await Weather.fetch(location), now) }
        catch { log(LogEntry(level: .warning, category: "thermostat", message: "outdoor temperature: \(error.localizedDescription)")) }
    }

    /// Sends the command to the helper and waits up to 30 s for its answer.
    private func send(_ command: ThermostatCommand, to name: String) async -> (ok: Bool, detail: String) {
        let id = UUID().uuidString
        var object: [String: Any] = ["t": "thermostat", "id": id, "name": name]
        switch command {
        case .off: object["mode"] = "off"
        case .heat(let f): object["mode"] = "heat"; object["target_c"] = ThermostatPlanner.celsius(f)
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object), let line = String(data: data, encoding: .utf8) else { return (false, "bad command") }
        return await withCheckedContinuation { (continuation: CheckedContinuation<(ok: Bool, detail: String), Never>) in
            lock.withLock { waiters[id] = continuation }
            guard sender.send(line) else {
                lock.withLock { waiters.removeValue(forKey: id) }?.resume(returning: (false, "the HomeKit helper is not connected"))
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 30) { [self] in
                lock.withLock { waiters.removeValue(forKey: id) }?.resume(returning: (false, "no answer from the helper in 30 s"))
            }
        }
    }
}
