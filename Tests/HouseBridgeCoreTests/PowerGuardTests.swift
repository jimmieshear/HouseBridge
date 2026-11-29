import XCTest
@testable import HouseBridgeCore

final class PowerGuardTests: XCTestCase {
    private let power = LutronPower(switchName: "Hall Wired", lights: ["H1", "H2"], rooms: ["Hall"], settleSeconds: 5)
    private func needed(_ a: Action) -> Int { PowerGuard.needed(by: a, in: [power]).count }

    func testOnActionsNeedPower() {
        XCTAssertEqual(needed(.light(HueTarget(lights: ["h1"]), LightState(on: true))), 1)          // case-insensitive
        XCTAssertEqual(needed(.light(HueTarget(rooms: ["Hall"]), LightState(brightness: 30))), 1)   // brightness turns it on
        XCTAssertEqual(needed(.scene(name: "S", room: "Hall", zone: nil, brightness: nil)), 1)
        XCTAssertEqual(needed(.cycleScenes(room: "Hall", zone: nil, scenes: [], step: 1)), 1)
        XCTAssertEqual(needed(.toggle(HueTarget(lights: ["H2"]))), 1)
        XCTAssertEqual(needed(.alarm(.start(exceptRooms: [], accentLights: [], accentColor: "red", brightness: 100))), 1)
        XCTAssertEqual(needed(.holiday(.start(colors: [], brightness: nil))), 1)
    }

    func testZonesAndVerification() {
        let porch = LutronPower(switchName: "Porch Wired", lights: ["Front Porch"], zones: ["PorchZone"], settleSeconds: 5)
        let action = Action.light(HueTarget(zones: ["porchzone"]), LightState(on: true, brightness: 100))
        XCTAssertEqual(PowerGuard.needed(by: action, in: [porch]).count, 1)
        XCTAssertEqual(PowerGuard.needed(by: .scene(name: "S", room: nil, zone: "PorchZone", brightness: nil), in: [porch]).count, 1)
        XCTAssertTrue(PowerGuard.verifiable(action))
        XCTAssertFalse(PowerGuard.verifiable(.toggle(HueTarget(zones: ["PorchZone"]))))
    }

    func testOnMeansConnectedAndOn() {
        func light(_ on: Bool) -> [JSON] { [["metadata": ["name": "P"], "owner": ["rid": "d"], "on": ["on": on]]] }
        let up: [JSON] = [["owner": ["rid": "d"], "status": "connected"]]
        let down: [JSON] = [["owner": ["rid": "d"], "status": "connectivity_issue"]]
        XCTAssertTrue(HueClient.allOn(names: ["p"], lights: light(true), connectivity: up))
        XCTAssertFalse(HueClient.allOn(names: ["P"], lights: light(false), connectivity: up))
        XCTAssertFalse(HueClient.allOn(names: ["P"], lights: light(true), connectivity: down))   // Hue remembers "on" for a dead bulb
    }

    func testRetryAddressesTheBulbsThemselves() {
        let zoneOn = Action.light(HueTarget(zones: ["PorchZone"]), LightState(on: true, brightness: 80, offAfterSeconds: 60))
        guard case .light(let target, let state) = PowerGuard.direct(zoneOn, lights: ["Front Porch"]) else { return XCTFail("not a light action") }
        XCTAssertEqual(target.lights, ["Front Porch"]); XCTAssertTrue(target.zones.isEmpty)
        XCTAssertEqual(state.brightness, 80); XCTAssertNil(state.offAfterSeconds)     // the engine owns the auto-off timer
        guard case .light(let t2, let s2) = PowerGuard.direct(.scene(name: "S", room: "Hall", zone: nil, brightness: 50), lights: ["H1"]) else { return XCTFail() }
        XCTAssertEqual(t2.lights, ["H1"]); XCTAssertEqual(s2.on, true)
    }

    func testDescribeSaysWhatHueSees() {
        let lights: [JSON] = [["metadata": ["name": "P"], "owner": ["rid": "d"], "on": ["on": false]]]
        let conn: [JSON] = [["owner": ["rid": "d"], "status": "connectivity_issue"]]
        XCTAssertEqual(HueClient.describe(names: ["P", "Q"], lights: lights, connectivity: conn), "P: connectivity_issue, off; Q: not found in Hue")
    }

    func testOffAndUnrelatedActionsDoNot() {
        XCTAssertEqual(needed(.light(HueTarget(lights: ["H1"]), LightState(on: false))), 0)
        XCTAssertEqual(needed(.light(HueTarget(lights: ["H1"]), LightState(brightness: 0))), 0)
        XCTAssertEqual(needed(.light(HueTarget(lights: ["Other"]), LightState(on: true))), 0)
        XCTAssertEqual(needed(.scene(name: "S", room: "Kitchen", zone: nil, brightness: nil)), 0)
        XCTAssertEqual(needed(.alarm(.start(exceptRooms: ["Hall"], accentLights: [], accentColor: "red", brightness: 100))), 0)
        XCTAssertEqual(needed(.alarm(.end(accentLights: [], kelvin: 3000))), 0)
        XCTAssertEqual(needed(.dim(HueTarget(lights: ["H1"]), delta: 10, repeatWhileHeld: false, intervalMs: 0)), 0)
        XCTAssertEqual(needed(.lutron(device: "Hall Wired", on: true, offAfterSeconds: nil)), 0)
    }

    func testConnectivityNeedsEveryNamedLight() {
        let lights: [JSON] = [
            ["metadata": ["name": "H1"], "owner": ["rid": "d1"]],
            ["metadata": ["name": "H2"], "owner": ["rid": "d2"]],
        ]
        func conn(_ a: String, _ b: String) -> [JSON] {
            [["owner": ["rid": "d1"], "status": a], ["owner": ["rid": "d2"], "status": b]]
        }
        XCTAssertTrue(HueClient.allConnected(names: ["h1", "H2"], lights: lights, connectivity: conn("connected", "connected")))
        XCTAssertFalse(HueClient.allConnected(names: ["H1", "H2"], lights: lights, connectivity: conn("connected", "connectivity_issue")))
        XCTAssertFalse(HueClient.allConnected(names: ["H1", "Missing"], lights: lights, connectivity: conn("connected", "connected")))
    }

    func testConfigParsing() throws {
        let base = """
        lutron:
          host: 1.1.1.1
          ca: /tmp/a
          cert: /tmp/b
          key: /tmp/c
          powers:
            - { switch: Hall Wired, lights: [H1, H2], rooms: Hall, settle_seconds: 12 }
        hue: { host: 2.2.2.2 }
        rules: []
        """
        let cfg = try ConfigLoader.parse(base)
        XCTAssertEqual(cfg.lutron?.powers, [LutronPower(switchName: "Hall Wired", lights: ["H1", "H2"], rooms: ["Hall"], settleSeconds: 12)])
        XCTAssertThrowsError(try ConfigLoader.parse(base.replacingOccurrences(of: "lights: [H1, H2], ", with: "")))      // lights required
        XCTAssertThrowsError(try ConfigLoader.parse(base.replacingOccurrences(of: "settle_seconds: 12", with: "settle: 12")))   // typo
    }
}

final class HueNamesTests: XCTestCase {
    func testIdsBecomeNames() {
        let names = ["5d874749-ccad-41b2-89a7-66706fa32994": "Hue outdoor wall 1"]
        XCTAssertEqual(HueClient.readable(path: "/resource/light/5d874749-ccad-41b2-89a7-66706fa32994", names: names), "light ‘Hue outdoor wall 1’")
        XCTAssertEqual(HueClient.readable(path: "/resource/light/unknown", names: names), "/resource/light/unknown")
        XCTAssertEqual(HueClient.readable("device (light) 5d874749-ccad-41b2-89a7-66706fa32994 has communication issues", names: names),
                       "device (light) ‘Hue outdoor wall 1’ has communication issues")
        XCTAssertEqual(HueClient.readable("nothing to replace", names: [:]), "nothing to replace")
    }
}
