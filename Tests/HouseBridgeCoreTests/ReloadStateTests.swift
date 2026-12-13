import XCTest
@testable import HouseBridgeCore

final class ReloadStateTests: XCTestCase {
    private func light(_ id: String, on: Bool, _ brightness: Double? = 100, mirek: Int? = 333) -> HueLightSnapshot {
        HueLightSnapshot(id: id, name: id, on: on, brightness: brightness, mirek: mirek)
    }

    func testLightSwitchedOffByReloadComesBackWithItsBrightness() {
        let plan = HouseState.plan(saved: [light("a", on: true, 40, mirek: 370)], current: [light("a", on: false)])
        XCTAssertEqual(plan, [HueLightRestore(id: "a", name: "a", on: true, brightness: 40, mirek: 370)])
    }

    func testLightSwitchedOnByReloadGoesBackOff() {
        let plan = HouseState.plan(saved: [light("a", on: false)], current: [light("a", on: true)])
        XCTAssertEqual(plan, [HueLightRestore(id: "a", name: "a", on: false, brightness: nil, mirek: nil)])
    }

    func testUnchangedAndSmallDriftAreLeftAlone() {
        let saved = [light("a", on: true, 50), light("b", on: false), light("c", on: true, 50)]
        let current = [light("a", on: true, 52), light("b", on: false), light("c", on: true, 50)]
        XCTAssertEqual(HouseState.plan(saved: saved, current: current), [])
    }

    func testBrightnessThatMovedIsPutBack() {
        let plan = HouseState.plan(saved: [light("a", on: true, 10)], current: [light("a", on: true, 100)])
        XCTAssertEqual(plan, [HueLightRestore(id: "a", name: "a", on: true, brightness: 10, mirek: nil)])
    }

    func testLightWithoutPowerNowIsSkipped() {
        XCTAssertEqual(HouseState.plan(saved: [light("a", on: true)], current: []), [])
    }

    func testSwitchPlan() {
        let plan = HouseState.switchPlan(saved: ["Hall": true, "Porch": false, "Gone": true], current: ["Hall": false, "Porch": false])
        XCTAssertEqual(plan.map(\.name), ["Hall"])
        XCTAssertEqual(plan.first?.on, true)
    }

    func testSnapshotsKeepOnlyConnectedLights() {
        let lights: [[String: Any]] = [
            ["id": "1", "metadata": ["name": "Powered"], "owner": ["rid": "d1"], "on": ["on": true], "dimming": ["brightness": 30.0],
             "color_temperature": ["mirek": 350, "mirek_valid": true]],
            ["id": "2", "metadata": ["name": "NoPower"], "owner": ["rid": "d2"], "on": ["on": true]],
        ]
        let conn: [[String: Any]] = [["owner": ["rid": "d1"], "status": "connected"], ["owner": ["rid": "d2"], "status": "connectivity_issue"]]
        let snaps = HueClient.snapshots(lights: lights, connectivity: conn)
        XCTAssertEqual(snaps, [HueLightSnapshot(id: "1", name: "Powered", on: true, brightness: 30, mirek: 350)])
    }

    func testUnpoweredBulbFailureIsAWarning() {
        let unpowered = HueError.http(HTTPFailure(status: 207, body: "PUT light ‘A’: Hue refused: device (light) ‘A’ has communication issues"))
        XCTAssertEqual(LogLevel.forFailure(unpowered), .warning)
        XCTAssertEqual(LogLevel.forFailure(HueError.notPaired), .error)
    }
}
