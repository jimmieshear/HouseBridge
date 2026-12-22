import Foundation

/// Hue bulbs wired behind a Lutron switch have no power while the switch is off, so a Hue command to turn them on is
/// lost (or comes back 207 "communication issues"). Before such a command, this checks the switch with the Lutron bridge,
/// turns it on if needed, and waits until Hue reports the bulbs connected again; only then does the command go out.
final class PowerGuard: @unchecked Sendable {
    private let powers: [LutronPower]
    private let log: @Sendable (LogEntry) -> Void
    private let lock = NSLock()
    private var inflight: [String: Task<Void, Never>] = [:]
    private var lastCycle: [String: Date] = [:]
    /// How long the switch stays off in a power cycle (long enough for the bulbs to really lose power), and the shortest gap between cycles.
    static let cycleOffSeconds: Double = 5
    static let cycleCooldown: TimeInterval = 240

    init(powers: [LutronPower], log: @escaping @Sendable (LogEntry) -> Void) { self.powers = powers; self.log = log }

    // MARK: Which actions need power

    /// The switches an action needs on: any action that turns on one of their lights or rooms (or lights everything).
    static func needed(by action: Action, in powers: [LutronPower]) -> [LutronPower] {
        func has(_ names: [String], _ wanted: [String]) -> Bool {
            let set = Set(wanted.map { $0.lowercased() })
            return names.contains { set.contains($0.lowercased()) }
        }
        func hits(_ target: HueTarget, _ p: LutronPower) -> Bool {
            has(p.lights, target.lights) || has(p.rooms, target.rooms) || has(p.zones, target.zones)
        }
        switch action {
        case .light(let target, let state):
            let off = state.on == false || (state.brightness.map { $0 <= 0 } ?? false)
            return off ? [] : powers.filter { hits(target, $0) }
        case .toggle(let target):
            return powers.filter { hits(target, $0) }
        case .scene(_, let room, let zone, _), .cycleScenes(let room, let zone, _, _):
            return powers.filter { has($0.rooms, room.map { [$0] } ?? []) || has($0.zones, zone.map { [$0] } ?? []) }
        case .alarm(.start(let except, _, _, _)):
            return powers.filter { $0.rooms.isEmpty || $0.rooms.contains { r in !except.contains { $0.lowercased() == r.lowercased() } } }
        case .holiday(.start), .holiday(.scene):
            return powers
        default:
            return []
        }
    }

    /// Whether Hue showing the lights on afterwards proves the command worked. Not for toggle (repeating it would undo it).
    static func verifiable(_ action: Action) -> Bool {
        if case .toggle = action { return false }
        return true
    }

    // MARK: Making sure

    func ensure(for action: Action, lutron: LutronBridge, lightsConnected: @escaping @Sendable ([String]) async -> Bool) async {
        for power in PowerGuard.needed(by: action, in: powers) {
            await ensure(power, lutron: lutron, lightsConnected: lightsConnected)
        }
    }

    /// After the Hue command: Hue must show every light behind the switch on (and connected). If not within a few seconds,
    /// power is checked again and the lights are commanded one by one (a room or zone command is an unacknowledged Zigbee
    /// broadcast that a bulb can miss; a command to the bulb itself is acknowledged). Returns false, after logging what Hue
    /// reports, if a light is still not on, so the caller can fail the action and let the engine retry it.
    func verify(_ action: Action, lutron: LutronBridge, lightsConnected: @escaping @Sendable ([String]) async -> Bool,
                lightsOn: @Sendable ([String]) async -> Bool, describe: @Sendable ([String]) async -> String,
                retry: @Sendable (Action) async -> Void) async -> String? {
        guard PowerGuard.verifiable(action) else { return nil }
        var failed: [String] = []
        for power in PowerGuard.needed(by: action, in: powers) {
            func settled() async -> Bool {
                for _ in 0..<2 {
                    if await lightsOn(power.lights) { return true }
                    try? await Task.sleep(for: .seconds(2))
                }
                return await lightsOn(power.lights)
            }
            if await settled() { log(LogEntry(category: "lutron", message: "Hue shows the lights behind ‘\(power.switchName)’ on")); continue }
            log(LogEntry(level: .warning, category: "lutron", message: "Hue does not show the lights behind ‘\(power.switchName)’ on (\(await describe(power.lights))); checking power and commanding the bulbs directly"))
            await ensure(power, lutron: lutron, lightsConnected: lightsConnected)
            await retry(PowerGuard.direct(action, lights: power.lights))
            if await settled() { log(LogEntry(category: "lutron", message: "Hue shows the lights behind ‘\(power.switchName)’ on (after commanding them directly)")); continue }
            // Still nothing: assume the bulbs have no power or have dropped off Zigbee, and do what a person would: off, on.
            if await powerCycle(power, lutron: lutron, lightsConnected: lightsConnected) {
                await retry(PowerGuard.direct(action, lights: power.lights))
                if await settled() { log(LogEntry(category: "lutron", message: "Hue shows the lights behind ‘\(power.switchName)’ on (after a power cycle)")); continue }
            }
            let report = await describe(power.lights)
            log(LogEntry(level: .error, category: "lutron", message: "Hue still does not show the lights behind ‘\(power.switchName)’ on: \(report)"))
            failed.append("\(power.switchName): \(report)")
        }
        return failed.isEmpty ? nil : failed.joined(separator: " | ")
    }

    /// The same command, addressed to the named bulbs themselves.
    static func direct(_ action: Action, lights: [String]) -> Action {
        if case .light(_, var state) = action { state.offAfterSeconds = nil; return .light(HueTarget(lights: lights), state) }
        return .light(HueTarget(lights: lights), LightState(on: true))
    }

    /// Callers that arrive while the same switch is being brought up share that one wait.
    private func ensure(_ power: LutronPower, lutron: LutronBridge, lightsConnected: @escaping @Sendable ([String]) async -> Bool) async {
        let key = power.switchName.lowercased()
        let task: Task<Void, Never> = lock.withLock {
            if let running = inflight[key] { return running }
            let created = Task { [self] in
                await bringUp(power, lutron: lutron, lightsConnected: lightsConnected)
                lock.withLock { inflight[key] = nil }
            }
            inflight[key] = created
            return created
        }
        await task.value
    }

    /// Polls Hue until every light behind the switch is connected, or `settleSeconds` have passed.
    private func waitForLights(_ power: LutronPower, lightsConnected: @Sendable ([String]) async -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(power.settleSeconds)
        try await Task.sleep(for: .seconds(min(2, power.settleSeconds)))   // bulbs need a moment to boot and rejoin
        while true {
            if await lightsConnected(power.lights) { return true }
            if Date() >= deadline { return false }
            try await Task.sleep(for: .seconds(2))
        }
    }

    /// Off, a pause, on, then wait for the bulbs: what a person does with an unresponsive bulb. Skipped (false) when the
    /// switch was cycled in the last few minutes, so a failing bulb is not power-cycled on every retry.
    private func powerCycle(_ power: LutronPower, lutron: LutronBridge, lightsConnected: @Sendable ([String]) async -> Bool) async -> Bool {
        let key = power.switchName.lowercased()
        let allowed: Bool = lock.withLock {
            if let last = lastCycle[key], Date().timeIntervalSince(last) < PowerGuard.cycleCooldown { return false }
            lastCycle[key] = Date()
            return true
        }
        guard allowed else {
            log(LogEntry(category: "lutron", message: "‘\(power.switchName)’ was power-cycled a moment ago; not doing it again yet"))
            return false
        }
        do {
            log(LogEntry(level: .warning, category: "lutron", message: "‘\(power.switchName)’: Hue lights unresponsive, so power-cycling the switch (off \(Int(PowerGuard.cycleOffSeconds)) s, then on)"))
            try await lutron.setSwitch(power.switchName, on: false)
            try await Task.sleep(for: .seconds(PowerGuard.cycleOffSeconds))
            try await lutron.setSwitch(power.switchName, on: true)
            let back = try await waitForLights(power, lightsConnected: lightsConnected)
            log(LogEntry(level: back ? .info : .warning, category: "lutron",
                         message: back ? "‘\(power.switchName)’ is back on and its Hue lights reconnected" : "‘\(power.switchName)’ is back on but its Hue lights did not reconnect within \(Int(power.settleSeconds)) s"))
            return true
        } catch {
            // Never leave the lights without power because the cycle itself failed half way.
            try? await lutron.setSwitch(power.switchName, on: true)
            log(LogEntry(level: .warning, category: "lutron", message: "power cycle of ‘\(power.switchName)’ failed: \(describeError(error))"))
            return false
        }
    }

    private func bringUp(_ power: LutronPower, lutron: LutronBridge, lightsConnected: @Sendable ([String]) async -> Bool) async {
        do {
            if try await lutron.isOn(power.switchName) == true { return }
            log(LogEntry(category: "lutron", message: "‘\(power.switchName)’ is off, so its Hue lights have no power: switching it on first"))
            try await lutron.setSwitch(power.switchName, on: true)
            if try await waitForLights(power, lightsConnected: lightsConnected) {
                log(LogEntry(category: "lutron", message: "‘\(power.switchName)’ is on and its Hue lights are connected"))
            } else {
                log(LogEntry(level: .warning, category: "lutron", message: "‘\(power.switchName)’ is on but its Hue lights did not reconnect within \(Int(power.settleSeconds)) s; sending the command anyway"))
            }
        } catch {
            log(LogEntry(level: .warning, category: "lutron", message: "could not check or switch ‘\(power.switchName)’ (\(describeError(error))); sending the Hue command anyway"))
        }
    }
}

struct PowerGuardError: Error, CustomStringConvertible {
    let detail: String
    var description: String { "Hue does not show the lights on after the command (\(detail))" }
}
