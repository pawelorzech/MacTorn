import XCTest
@testable import MacTorn

final class TornPlayerStatusTests: XCTestCase {

    // MARK: - Status Predicates

    func testPredicates_reflectStateAndLastAction() {
        let okayOnline = TornPlayerStatus(state: "Okay", lastActionStatus: "Online")
        XCTAssertTrue(okayOnline.isOkay)
        XCTAssertFalse(okayOnline.isInHospital)
        XCTAssertFalse(okayOnline.isInJail)
        XCTAssertFalse(okayOnline.isTraveling)
        XCTAssertFalse(okayOnline.isAbroad)
        XCTAssertFalse(okayOnline.isAwayFromTorn)
        XCTAssertFalse(okayOnline.isConfined)
        XCTAssertTrue(okayOnline.isOnline)

        let hospital = TornPlayerStatus(state: "Hospital", until: 1_800_000_120, lastActionStatus: "Offline")
        XCTAssertTrue(hospital.isInHospital)
        XCTAssertTrue(hospital.isConfined)
        XCTAssertFalse(hospital.isInJail)
        XCTAssertFalse(hospital.isOkay)
        XCTAssertFalse(hospital.isOnline)

        let jail = TornPlayerStatus(state: "Jail", until: 1_800_000_060, lastActionStatus: "Idle")
        XCTAssertTrue(jail.isInJail)
        XCTAssertTrue(jail.isConfined)
        XCTAssertFalse(jail.isInHospital)
        XCTAssertFalse(jail.isOnline)

        let traveling = TornPlayerStatus(state: "Traveling", description: "Traveling to Japan")
        XCTAssertTrue(traveling.isTraveling)
        XCTAssertTrue(traveling.isAwayFromTorn)
        XCTAssertFalse(traveling.isAbroad)
        XCTAssertFalse(traveling.isConfined)

        let abroad = TornPlayerStatus(state: "Abroad", description: "In Switzerland")
        XCTAssertTrue(abroad.isAbroad)
        XCTAssertTrue(abroad.isAwayFromTorn)
        XCTAssertFalse(abroad.isTraveling)
        XCTAssertFalse(abroad.isConfined)
    }

    // MARK: - Countdowns & Formatting

    func testCountdownHelpers_ignoreNonConfinedAndNonPositiveUntil() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let activeHospital = TornPlayerStatus(state: "Hospital", until: 1_800_000_125)
        XCTAssertEqual(activeHospital.countdownTarget, 1_800_000_125)
        XCTAssertEqual(activeHospital.releaseTimeRemaining(at: now), 125)
        XCTAssertTrue(activeHospital.hasActiveCountdown(at: now))

        let expiredJail = TornPlayerStatus(state: "Jail", until: 1_800_000_000)
        XCTAssertEqual(expiredJail.countdownTarget, 1_800_000_000)
        XCTAssertEqual(expiredJail.releaseTimeRemaining(at: now), 0)
        XCTAssertFalse(expiredJail.hasActiveCountdown(at: now))

        let zeroUntil = TornPlayerStatus(state: "Hospital", until: 0)
        XCTAssertNil(zeroUntil.countdownTarget)
        XCTAssertEqual(zeroUntil.releaseTimeRemaining(at: now), 0)
        XCTAssertFalse(zeroUntil.hasActiveCountdown(at: now))

        let okayWithStaleUntil = TornPlayerStatus(state: "Okay", until: 1_800_000_500)
        XCTAssertNil(okayWithStaleUntil.countdownTarget)
        XCTAssertEqual(okayWithStaleUntil.releaseTimeRemaining(at: now), 0)
        XCTAssertFalse(okayWithStaleUntil.hasActiveCountdown(at: now))
    }

    func testStatusText_coversActiveExpiredAwayAndFallbackVariants() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        XCTAssertEqual(
            TornPlayerStatus(state: "Okay", lastActionStatus: "Online").statusText(at: now, expiredLabel: "Stale"),
            "Okay · Online"
        )
        XCTAssertEqual(
            TornPlayerStatus(state: "Okay").statusText(at: now, expiredLabel: "Stale"),
            "Okay"
        )

        let activeHospital = TornPlayerStatus(state: "Hospital", until: 1_800_000_125)
        XCTAssertEqual(
            activeHospital.statusText(at: now, expiredLabel: "Stale"),
            "Hospital · \(TornFormatter.clock(125))"
        )

        let expiredHospital = TornPlayerStatus(state: "Hospital", until: 1_799_999_990)
        XCTAssertEqual(expiredHospital.statusText(at: now, expiredLabel: "Refreshing"), "Hospital · Refreshing")
        XCTAssertEqual(expiredHospital.statusText(at: now, expiredLabel: "Stale"), "Hospital · Stale")

        let activeJail = TornPlayerStatus(state: "Jail", until: 1_800_000_045)
        XCTAssertEqual(
            activeJail.statusText(at: now, expiredLabel: "Stale"),
            "Jail · \(TornFormatter.clock(45))"
        )

        let expiredJail = TornPlayerStatus(state: "Jail", until: nil)
        XCTAssertEqual(expiredJail.statusText(at: now, expiredLabel: "Refreshing"), "Jail · Refreshing")
        XCTAssertEqual(expiredJail.statusText(at: now, expiredLabel: "Stale"), "Jail · Stale")

        XCTAssertEqual(
            TornPlayerStatus(state: "Traveling", description: "Traveling to Japan").statusText(at: now, expiredLabel: "Stale"),
            "Traveling to Japan"
        )
        XCTAssertEqual(
            TornPlayerStatus(state: "Abroad").statusText(at: now, expiredLabel: "Stale"),
            "Abroad"
        )
        XCTAssertEqual(
            TornPlayerStatus(state: "Federal").statusText(at: now, expiredLabel: "Stale"),
            "Federal"
        )

        let empty = TornPlayerStatus()
        XCTAssertEqual(empty.statusText(at: now, expiredLabel: "Stale"), "Unavailable")
        XCTAssertEqual(
            empty.statusText(at: now, expiredLabel: "Stale", emptyFallback: "Checking…"),
            "Checking…"
        )
    }

    // MARK: - JSON Decoding & Sanitization

    func testDecode_parsesIntAndStringUntilAndEnforcesLengthLimits() {
        let longState = String(repeating: "S", count: 50)
        let longDescription = String(repeating: "D", count: 150)
        let longDetails = String(repeating: "X", count: 200)
        let longLastAction = String(repeating: "L", count: 40)

        let jsonWithIntUntil: [String: Any] = [
            "status": [
                "state": "  <b>\(longState)</b>  ",
                "description": longDescription,
                "details": longDetails,
                "until": 1_800_000_500,
            ],
            "last_action": [
                "status": longLastAction,
            ],
        ]

        let decodedInt = TornPlayerStatus.decode(from: jsonWithIntUntil)
        XCTAssertEqual(decodedInt.state?.count, 32)
        XCTAssertEqual(decodedInt.description?.count, 120)
        XCTAssertEqual(decodedInt.details?.count, 160)
        XCTAssertEqual(decodedInt.until, 1_800_000_500)
        XCTAssertEqual(decodedInt.lastActionStatus?.count, 32)

        let jsonWithStringUntil: [String: Any] = [
            "status": [
                "state": "Hospital",
                "details": "Mugged by <b>Someone</b>",
                "until": "1800000702",
            ],
            "last_action": [
                "status": "Idle",
            ],
        ]

        let decodedString = TornPlayerStatus.decode(from: jsonWithStringUntil)
        XCTAssertEqual(decodedString.state, "Hospital")
        XCTAssertEqual(decodedString.details, "Mugged by Someone")
        XCTAssertEqual(decodedString.until, 1_800_000_702)
        XCTAssertEqual(decodedString.lastActionStatus, "Idle")
    }

    func testDecode_normalizesNonPositiveAndMalformedUntilToNil() {
        for rawUntil in [0, -10, "0", "-5", "not-a-number", NSNull()] as [Any] {
            let decoded = TornPlayerStatus.decode(from: [
                "status": [
                    "state": "Hospital",
                    "until": rawUntil,
                ]
            ])
            XCTAssertNil(decoded.until, "Expected nil until for raw value \(rawUntil)")
        }

        let emptyDecoded = TornPlayerStatus.decode(from: [:])
        XCTAssertEqual(emptyDecoded, TornPlayerStatus())
    }

    func testBoundedText_stripsHTMLWhitespaceAndRejectsEmptyOrNonStrings() {
        XCTAssertEqual(TornPlayerStatus.boundedText("  <i>Duke</i>  "), "Duke")
        XCTAssertNil(TornPlayerStatus.boundedText("   \n\t  "))
        XCTAssertNil(TornPlayerStatus.boundedText("<b></b>"))
        XCTAssertNil(TornPlayerStatus.boundedText(12345))
        XCTAssertNil(TornPlayerStatus.boundedText(nil))
    }
}
