import XCTest
@testable import HouseBridgeCore

final class ThermostatTests: XCTestCase {
    private func planner() -> ThermostatPlanner { ThermostatPlanner(config: ThermostatConfig(name: "Downstairs Thermostat")) }

    func testStaysQuietWhenWarmEnoughOrWarmOutside() {
        var p = planner()
        XCTAssertNil(p.plan(indoorF: 61, outdoorF: 50))
        XCTAssertNil(p.plan(indoorF: 58, outdoorF: 70), "cold inside but warm outside: not the rule's business")
        XCTAssertNil(p.plan(indoorF: 58, outdoorF: nil), "no outdoor temperature: do not guess")
        XCTAssertNil(p.plan(indoorF: nil, outdoorF: 50))
    }

    func testHeatsBelowSixtyUntilSixtyFiveThenOff() {
        var p = planner()
        XCTAssertEqual(p.plan(indoorF: 59.5, outdoorF: 55), .heat(targetF: 65))
        XCTAssertNil(p.plan(indoorF: 62, outdoorF: 55), "keeps heating between 60 and 65")
        XCTAssertNil(p.plan(indoorF: 64.9, outdoorF: 55))
        XCTAssertNil(p.plan(indoorF: nil, outdoorF: 55), "a missing reading does not end the cycle")
        XCTAssertEqual(p.plan(indoorF: 65, outdoorF: 55), .off)
        XCTAssertNil(p.plan(indoorF: 63, outdoorF: 55), "and it does not restart until below 60 again")
    }

    func testNightlyOffAndHeatCycleInteraction() {
        var p = planner()
        p.nightFell()
        XCTAssertEqual(p.plan(indoorF: 68, outdoorF: 55), .off)
        XCTAssertNil(p.plan(indoorF: 68, outdoorF: 55), "done once")

        // Cold at 23:00: heating wins, and Off follows when the house is warm.
        p.nightFell()
        XCTAssertEqual(p.plan(indoorF: 58, outdoorF: 50), .heat(targetF: 65))
        p.nightFell()
        XCTAssertNil(p.plan(indoorF: 61, outdoorF: 50), "the nightly Off does not cut a cycle short")
        XCTAssertEqual(p.plan(indoorF: 65.2, outdoorF: 50), .off)
        XCTAssertNil(p.plan(indoorF: 65.2, outdoorF: 50))
    }

    func testFailedCommandsAreRetried() {
        var p = planner()
        p.nightFell()
        let off = p.plan(indoorF: 68, outdoorF: 55)
        XCTAssertEqual(off, .off)
        p.failed(.off)
        XCTAssertEqual(p.plan(indoorF: 68, outdoorF: 55), .off)

        let heat = p.plan(indoorF: 55, outdoorF: 40)
        XCTAssertEqual(heat, .heat(targetF: 65))
        p.failed(.heat(targetF: 65))
        XCTAssertEqual(p.plan(indoorF: 55, outdoorF: 40), .heat(targetF: 65))
    }

    func testNightlyOffWindow() {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        func at(_ h: Int, _ m: Int) -> Date { cal.date(from: DateComponents(year: 2026, month: 11, day: 28, hour: h, minute: m))! }
        let off = 23 * 60
        XCTAssertFalse(ThermostatPlanner.nightlyOffDue(now: at(22, 59), offAtMinutes: off, doneDay: nil, calendar: cal).due)
        let first = ThermostatPlanner.nightlyOffDue(now: at(23, 0), offAtMinutes: off, doneDay: nil, calendar: cal)
        XCTAssertTrue(first.due)
        XCTAssertFalse(ThermostatPlanner.nightlyOffDue(now: at(23, 1), offAtMinutes: off, doneDay: first.day, calendar: cal).due, "once per night")
        XCTAssertTrue(ThermostatPlanner.nightlyOffDue(now: at(23, 40), offAtMinutes: off, doneDay: nil, calendar: cal).due, "a restart soon after still does it")
        XCTAssertFalse(ThermostatPlanner.nightlyOffDue(now: at(5, 30), offAtMinutes: off, doneDay: nil, calendar: cal).due, "but not at breakfast")
    }

    func testUnits() {
        XCTAssertEqual(ThermostatPlanner.celsius(65), 18.333, accuracy: 0.001)
        XCTAssertEqual(ThermostatPlanner.fahrenheit(15.5556), 60, accuracy: 0.001)
    }

    func testWeatherParse() {
        XCTAssertEqual(Weather.parse(Data(#"{"latitude":37.3,"current":{"time":"2026-11-28T20:00","temperature_2m":52.3}}"#.utf8)), 52.3)
        XCTAssertNil(Weather.parse(Data(#"{"error":true}"#.utf8)))
        XCTAssertTrue(Weather.url(GeoLocation(latitude: 37.34, longitude: -121.92)).absoluteString.contains("longitude=-121.92"))
    }

    func testConfig() throws {
        let base = "home_sensors: { devices: [Downstairs Thermostat] }\nlocation: { latitude: 37.3, longitude: -121.9 }\n"
        let c = try ConfigLoader.parse(base + "thermostats:\n  - { name: Downstairs Thermostat, off_at: \"23:00\" }\n")
        XCTAssertEqual(c.thermostats.first?.offAtMinutes, 1380)
        XCTAssertEqual(c.thermostats.first?.heatToF, 65)
        XCTAssertThrowsError(try ConfigLoader.parse("location: { latitude: 37.3, longitude: -121.9 }\nthermostats:\n  - { name: X }\n"), "needs home_sensors")
        XCTAssertThrowsError(try ConfigLoader.parse("home_sensors: { devices: [X] }\nthermostats:\n  - { name: X }\n"), "needs location")
        XCTAssertThrowsError(try ConfigLoader.parse(base + "thermostats:\n  - { name: Downstairs Thermostat, heat_below_f: 66 }\n"))
        XCTAssertThrowsError(try ConfigLoader.parse(base + "thermostats:\n  - { name: Downstairs Thermostat, off_at: 25 }\n"))
    }
}
