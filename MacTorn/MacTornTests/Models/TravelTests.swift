import XCTest
@testable import MacTorn

final class TravelTests: XCTestCase {
    func testMalformedExtremeDepartureDoesNotOverflowFlightProgress() {
        let travel = makeTravel(timestamp: Int.max, departed: Int.min, timeLeft: 60)
        XCTAssertEqual(travel.flightProgress(from: Date()), 0)
        XCTAssertEqual(Travel.flightProgress(arrival: Int.max, departure: Int.min, remainingSeconds: 60), 0)
    }

    func testFutureFetchTimeCannotOverflowRelativeCountdown() {
        let now = Date()
        let travel = makeTravel(timeLeft: Int.max)
        XCTAssertEqual(travel.remainingSeconds(from: now.addingTimeInterval(60), now: now), Int.max)
    }

    func testLiveFlightProgressUsesSameCalculationAsModel() {
        let now = Date(timeIntervalSince1970: 1060)
        let travel = makeTravel(timestamp: 1100, departed: 1000, timeLeft: 40)
        XCTAssertEqual(travel.flightProgress(from: now, now: now), 0.6, accuracy: 0.0001)
        XCTAssertEqual(Travel.flightProgress(arrival: 1100, departure: 1000, remainingSeconds: 40), 0.6, accuracy: 0.0001)
    }

    // MARK: - Current travel duration table

    func testFlightTimeFormattingUsesSelectedMethod() {
        XCTAssertEqual(TornDestination.mexico.flightTimeFormatted(method: .standard), "24m")
        XCTAssertEqual(TornDestination.hawaii.flightTimeFormatted(method: .airstrip), "1h 29m")
        XCTAssertEqual(TornDestination.southAfrica.flightTimeFormatted(method: .standard), "4h 42m")
    }

    func testReturnTripFlagDerivesFromFlightMethod() {
        XCTAssertFalse(TornDestination.FlightMethod.standard.usesPrivateIsland)
        XCTAssertTrue(TornDestination.FlightMethod.airstrip.usesPrivateIsland)
        XCTAssertEqual(
            TornDestination.flag(for: "Torn", hasPrivateIsland: TornDestination.FlightMethod.standard.usesPrivateIsland),
            "🏠"
        )
        XCTAssertEqual(
            TornDestination.flag(for: "Torn", hasPrivateIsland: TornDestination.FlightMethod.airstrip.usesPrivateIsland),
            "🏝️"
        )
    }

    func testFlightMethodCasesAndRawValues() {
        XCTAssertEqual(
            TornDestination.FlightMethod.allCases,
            [.standard, .airstrip, .wlt, .businessClass]
        )
        XCTAssertEqual(TornDestination.FlightMethod.standard.rawValue, "Standard")
        XCTAssertEqual(TornDestination.FlightMethod.airstrip.rawValue, "Airstrip + pilot")
        XCTAssertEqual(TornDestination.FlightMethod.wlt.rawValue, "WLT Private Jet")
        XCTAssertEqual(TornDestination.FlightMethod.businessClass.rawValue, "Business Class")
    }

    func testWLTAndBusinessClassDurationTablesCoverAllDestinations() {
        let expectedWLT: [TornDestination: Int] = [
            .mexico: 12,
            .caymanIslands: 17,
            .canada: 20,
            .hawaii: 64,
            .unitedKingdom: 76,
            .argentina: 79,
            .switzerland: 83,
            .japan: 107,
            .china: 115,
            .uae: 129,
            .southAfrica: 141,
        ]
        let expectedBusinessClass: [TornDestination: Int] = [
            .mexico: 7,
            .caymanIslands: 10,
            .canada: 12,
            .hawaii: 38,
            .unitedKingdom: 45,
            .argentina: 47,
            .switzerland: 50,
            .japan: 64,
            .china: 69,
            .uae: 77,
            .southAfrica: 85,
        ]

        XCTAssertEqual(expectedWLT.count, TornDestination.allCases.count)
        XCTAssertEqual(expectedBusinessClass.count, TornDestination.allCases.count)

        for destination in TornDestination.allCases {
            XCTAssertEqual(
                destination.flightTimeMinutes(method: .wlt),
                expectedWLT[destination],
                "Unexpected WLT duration for \(destination.rawValue)"
            )
            XCTAssertEqual(
                destination.flightTimeMinutes(method: .businessClass),
                expectedBusinessClass[destination],
                "Unexpected Business Class duration for \(destination.rawValue)"
            )
        }

        XCTAssertEqual(TornDestination.mexico.flightTimeFormatted(method: .wlt), "12m")
        XCTAssertEqual(TornDestination.hawaii.flightTimeFormatted(method: .wlt), "1h 4m")
        XCTAssertEqual(TornDestination.southAfrica.flightTimeFormatted(method: .wlt), "2h 21m")
        XCTAssertEqual(TornDestination.mexico.flightTimeFormatted(method: .businessClass), "7m")
        XCTAssertEqual(TornDestination.japan.flightTimeFormatted(method: .businessClass), "1h 4m")
        XCTAssertEqual(TornDestination.southAfrica.flightTimeFormatted(method: .businessClass), "1h 25m")
    }

    func testReturnTripFlagRemainsHouseForWLTAndBusinessClass() {
        XCTAssertFalse(TornDestination.FlightMethod.wlt.usesPrivateIsland)
        XCTAssertFalse(TornDestination.FlightMethod.businessClass.usesPrivateIsland)
        XCTAssertEqual(
            TornDestination.flag(for: "Torn", hasPrivateIsland: TornDestination.FlightMethod.wlt.usesPrivateIsland),
            "🏠"
        )
        XCTAssertEqual(
            TornDestination.flag(for: "Torn", hasPrivateIsland: TornDestination.FlightMethod.businessClass.usesPrivateIsland),
            "🏠"
        )
    }

    func testActiveFlightProgressUsesAPITimestampsNotQuickTravelEstimate() throws {
        let now = Int(Date().timeIntervalSince1970)
        let json: [String: Any] = [
            "destination": TornDestination.japan.rawValue,
            "timestamp": now + 600,
            "departed": now - 900,
            // Deliberately inconsistent with the timestamps. The timestamp remains
            // authoritative while present; static Quick Travel tables are not involved.
            "time_left": 12,
        ]
        let travel = try decode(Travel.self, from: json)
        let refDate = Date(timeIntervalSince1970: TimeInterval(now))

        let remaining = travel.remainingSeconds(from: refDate)
        XCTAssertEqual(remaining, 600)

        let progress = travel.flightProgress(from: refDate)
        XCTAssertEqual(progress, 0.6, accuracy: 0.0001)
    }

    // MARK: - isAbroad Tests

    func testIsAbroad_inTorn() throws {
        let json = TornAPIFixtures.travelInTorn
        let travel = try decode(Travel.self, from: json)

        XCTAssertFalse(travel.isAbroad)
    }

    func testIsAbroad_abroadInMexico() throws {
        let json = TornAPIFixtures.travelAbroad
        let travel = try decode(Travel.self, from: json)

        XCTAssertTrue(travel.isAbroad)
    }

    func testIsAbroad_travelingToDestination() throws {
        let json = TornAPIFixtures.travelTraveling
        let travel = try decode(Travel.self, from: json)

        // Still traveling, not yet abroad
        XCTAssertFalse(travel.isAbroad)
    }

    // MARK: - isTraveling Tests

    func testIsTraveling_notTraveling() throws {
        let json = TornAPIFixtures.travelInTorn
        let travel = try decode(Travel.self, from: json)

        XCTAssertFalse(travel.isTraveling)
    }

    func testIsTraveling_traveling() throws {
        let json = TornAPIFixtures.travelTraveling
        let travel = try decode(Travel.self, from: json)

        XCTAssertTrue(travel.isTraveling)
    }

    func testIsTraveling_abroadNotTraveling() throws {
        let json = TornAPIFixtures.travelAbroad
        let travel = try decode(Travel.self, from: json)

        XCTAssertFalse(travel.isTraveling)
    }

    // MARK: - arrivalDate Tests

    func testArrivalDate_notTraveling() throws {
        let json = TornAPIFixtures.travelInTorn
        let travel = try decode(Travel.self, from: json)

        XCTAssertNil(travel.arrivalDate)
    }

    func testArrivalDate_traveling() throws {
        let json = TornAPIFixtures.travelTraveling
        let travel = try decode(Travel.self, from: json)

        XCTAssertNotNil(travel.arrivalDate)
        // Arrival should be in the future
        XCTAssertGreaterThan(travel.arrivalDate!, Date())
    }

    // MARK: - Decoding Tests

    func testDecoding_allFields() throws {
        let json: [String: Any] = [
            "destination": "Japan",
            "timestamp": 1700000000,
            "departed": 1699999000,
            "time_left": 1000
        ]
        let travel = try decode(Travel.self, from: json)

        XCTAssertEqual(travel.destination, "Japan")
        XCTAssertEqual(travel.timestamp, 1700000000)
        XCTAssertEqual(travel.departed, 1699999000)
        XCTAssertEqual(travel.timeLeft, 1000)
    }

    func testDecoding_nullFields() throws {
        let json: [String: Any?] = [
            "destination": nil,
            "timestamp": nil,
            "departed": nil,
            "time_left": nil
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        let travel = try JSONDecoder().decode(Travel.self, from: data)

        XCTAssertNil(travel.destination)
        XCTAssertNil(travel.timestamp)
        XCTAssertNil(travel.departed)
        XCTAssertNil(travel.timeLeft)
    }

    // MARK: - Edge Cases

    func testIsAbroad_nilDestination() throws {
        let json: [String: Any] = [
            "time_left": 0
        ]
        let travel = try decode(Travel.self, from: json)
        XCTAssertFalse(travel.isAbroad)
    }

    func testIsTraveling_nilTimeLeft() throws {
        let json: [String: Any] = [
            "destination": "Mexico"
        ]
        let travel = try decode(Travel.self, from: json)
        XCTAssertFalse(travel.isTraveling)
    }

    // MARK: - remainingSeconds Tests

    func testRemainingSeconds_usesTimestampDirectly() throws {
        // Set arrival time 60 seconds in the future
        let futureTimestamp = Int(Date().timeIntervalSince1970) + 60
        let json: [String: Any] = [
            "destination": "Japan",
            "timestamp": futureTimestamp,
            "departed": futureTimestamp - 1000,
            "time_left": 60
        ]
        let travel = try decode(Travel.self, from: json)

        // Even with a stale fetchTime, should use timestamp directly
        let staleFetchTime = Date().addingTimeInterval(-300) // 5 minutes ago
        let remaining = travel.remainingSeconds(from: staleFetchTime)

        // Should be approximately 60 seconds (allow 1-2 seconds tolerance for test execution)
        XCTAssertGreaterThanOrEqual(remaining, 58)
        XCTAssertLessThanOrEqual(remaining, 62)
    }

    func testRemainingSeconds_fallsBackToTimeLeftWhenTimestampNil() throws {
        let json: [String: Any] = [
            "destination": "Japan",
            "time_left": 120
        ]
        let travel = try decode(Travel.self, from: json)

        let fetchTime = Date()
        let remaining = travel.remainingSeconds(from: fetchTime)

        // Should use timeLeft since timestamp is nil
        XCTAssertGreaterThanOrEqual(remaining, 118)
        XCTAssertLessThanOrEqual(remaining, 120)
    }

    func testRemainingSeconds_fallsBackToTimeLeftWhenTimestampZero() throws {
        let json: [String: Any] = [
            "destination": "Japan",
            "timestamp": 0,
            "time_left": 90
        ]
        let travel = try decode(Travel.self, from: json)

        let fetchTime = Date()
        let remaining = travel.remainingSeconds(from: fetchTime)

        // Should use timeLeft since timestamp is 0
        XCTAssertGreaterThanOrEqual(remaining, 88)
        XCTAssertLessThanOrEqual(remaining, 90)
    }

    func testRemainingSeconds_returnsZeroWhenArrivalPassed() throws {
        // Set arrival time in the past
        let pastTimestamp = Int(Date().timeIntervalSince1970) - 60
        let json: [String: Any] = [
            "destination": "Japan",
            "timestamp": pastTimestamp,
            "departed": pastTimestamp - 1000,
            "time_left": 0
        ]
        let travel = try decode(Travel.self, from: json)

        let remaining = travel.remainingSeconds(from: Date())
        XCTAssertEqual(remaining, 0)
    }

    func testRemainingSeconds_zeroWhenNotTraveling() throws {
        let json: [String: Any] = [
            "destination": "Torn",
            "time_left": 0
        ]
        let travel = try decode(Travel.self, from: json)

        let remaining = travel.remainingSeconds(from: Date())
        XCTAssertEqual(remaining, 0)
    }
}
