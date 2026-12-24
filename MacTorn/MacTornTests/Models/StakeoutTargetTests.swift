import XCTest
@testable import MacTorn

final class StakeoutTargetTests: XCTestCase {

    // MARK: - Model & Countdown Formatting

    func testStakeoutTarget_tolerantDecodingProvidesDefaultsForMissingFields() throws {
        let json = """
        {"id": 234567}
        """
        let decoded = try decode(StakeoutTarget.self, from: json)
        XCTAssertEqual(decoded.id, 234567)
        XCTAssertEqual(decoded.name, "Player #234567")
        XCTAssertTrue(decoded.alertOnOkay)
        XCTAssertFalse(decoded.alertOnLanded)
        XCTAssertFalse(decoded.alertOnOnline)
        XCTAssertNil(decoded.status.state)
        XCTAssertNil(decoded.status.until)
    }

    func testStakeoutTarget_roundTripPreservesLegacyFlatPersistenceKeys() throws {
        let legacyJSON = """
        {
            "id": 987654,
            "name": "Duke",
            "statusState": "Hospital",
            "statusDescription": "In hospital for 5 mins",
            "statusDetails": "Mugged by Someone",
            "statusUntil": 1700000300,
            "lastActionStatus": "Offline",
            "lastChecked": 700000000,
            "error": "Rate limited",
            "alertOnOkay": true,
            "alertOnLanded": true,
            "alertOnOnline": false
        }
        """

        let decoded = try decode(StakeoutTarget.self, from: legacyJSON)
        XCTAssertEqual(decoded.id, 987654)
        XCTAssertEqual(decoded.name, "Duke")
        XCTAssertEqual(decoded.status.state, "Hospital")
        XCTAssertEqual(decoded.status.description, "In hospital for 5 mins")
        XCTAssertEqual(decoded.status.details, "Mugged by Someone")
        XCTAssertEqual(decoded.status.until, 1_700_000_300)
        XCTAssertEqual(decoded.status.lastActionStatus, "Offline")
        XCTAssertEqual(decoded.error, "Rate limited")
        XCTAssertTrue(decoded.alertOnOkay)
        XCTAssertTrue(decoded.alertOnLanded)
        XCTAssertFalse(decoded.alertOnOnline)

        let encodedData = try JSONEncoder().encode(decoded)
        let rawObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encodedData) as? [String: Any]
        )
        XCTAssertNil(rawObject["status"], "Must encode legacy flat keys rather than a nested status object")
        XCTAssertEqual(rawObject["statusState"] as? String, "Hospital")
        XCTAssertEqual(rawObject["statusDescription"] as? String, "In hospital for 5 mins")
        XCTAssertEqual(rawObject["statusDetails"] as? String, "Mugged by Someone")
        XCTAssertEqual(rawObject["statusUntil"] as? Int, 1_700_000_300)
        XCTAssertEqual(rawObject["lastActionStatus"] as? String, "Offline")

        let roundTripped = try JSONDecoder().decode(StakeoutTarget.self, from: encodedData)
        XCTAssertEqual(roundTripped, decoded)
    }

    func testStakeoutConfig_tolerantDecodingFallsBackForUnknownInterval() throws {
        let json = """
        {"pollingIntervalSeconds": 999, "isPaused": true}
        """
        let decoded = try decode(StakeoutConfig.self, from: json)
        XCTAssertEqual(decoded.pollingIntervalSeconds, StakeoutConfig.defaultPollingInterval)
        XCTAssertTrue(decoded.isPaused)
    }

    func testStatusTextAndReleaseCountdown_usesServerTimestamp() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let hospitalTarget = StakeoutTarget(
            id: 1,
            name: "Duke",
            status: TornPlayerStatus(
                state: "Hospital",
                until: 1_700_000_125
            )
        )
        XCTAssertTrue(hospitalTarget.status.hasActiveCountdown(at: now))
        XCTAssertEqual(hospitalTarget.status.releaseTimeRemaining(at: now), 125)
        XCTAssertEqual(hospitalTarget.statusText(at: now), "Hospital · \(TornFormatter.clock(125))")

        let jailTarget = StakeoutTarget(
            id: 2,
            name: "Tiny",
            status: TornPlayerStatus(
                state: "Jail",
                until: 1_700_000_045
            )
        )
        XCTAssertTrue(jailTarget.status.hasActiveCountdown(at: now))
        XCTAssertEqual(jailTarget.statusText(at: now), "Jail · \(TornFormatter.clock(45))")

        let okayOnline = StakeoutTarget(
            id: 3,
            name: "Chedburn",
            status: TornPlayerStatus(
                state: "Okay",
                lastActionStatus: "Online"
            )
        )
        XCTAssertFalse(okayOnline.status.hasActiveCountdown(at: now))
        XCTAssertEqual(okayOnline.statusText(at: now), "Okay · Online")

        let traveling = StakeoutTarget(
            id: 4,
            name: "Pilot",
            status: TornPlayerStatus(
                state: "Traveling",
                description: "Traveling to Switzerland"
            )
        )
        XCTAssertEqual(traveling.statusText(at: now), "Traveling to Switzerland")
    }

    func testStatusText_confinedZeroRemainingShowsRefreshingOrStale() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let expiredHospital = StakeoutTarget(
            id: 1,
            name: "Duke",
            status: TornPlayerStatus(
                state: "Hospital",
                until: 1_700_000_000
            )
        )
        XCTAssertEqual(expiredHospital.status.releaseTimeRemaining(at: now), 0)
        XCTAssertEqual(expiredHospital.statusText(at: now), "Hospital · Refreshing")
        XCTAssertEqual(expiredHospital.statusText(at: now, isPaused: true), "Hospital · Stale")

        let expiredJail = StakeoutTarget(
            id: 2,
            name: "Tiny",
            status: TornPlayerStatus(
                state: "Jail",
                until: 1_699_999_900
            )
        )
        XCTAssertEqual(expiredJail.status.releaseTimeRemaining(at: now), 0)
        XCTAssertEqual(expiredJail.statusText(at: now, isPaused: false), "Jail · Refreshing")
        XCTAssertEqual(expiredJail.statusText(at: now, isPaused: true), "Jail · Stale")

        let noUntilHospital = StakeoutTarget(
            id: 3,
            name: "Leslie",
            status: TornPlayerStatus(
                state: "Hospital",
                until: nil
            )
        )
        XCTAssertEqual(noUntilHospital.statusText(at: now), "Hospital · Refreshing")
        XCTAssertEqual(noUntilHospital.statusText(at: now, isPaused: true), "Hospital · Stale")
    }

    func testHasAnyAlertEnabled_reflectsPerTargetTriggers() {
        let none = StakeoutTarget(id: 1, name: "A", alertOnOkay: false, alertOnLanded: false, alertOnOnline: false)
        XCTAssertFalse(none.hasAnyAlertEnabled)

        let okay = StakeoutTarget(id: 2, name: "B", alertOnOkay: true, alertOnLanded: false, alertOnOnline: false)
        XCTAssertTrue(okay.hasAnyAlertEnabled)

        let landed = StakeoutTarget(id: 3, name: "C", alertOnOkay: false, alertOnLanded: true, alertOnOnline: false)
        XCTAssertTrue(landed.hasAnyAlertEnabled)

        let online = StakeoutTarget(id: 4, name: "D", alertOnOkay: false, alertOnLanded: false, alertOnOnline: true)
        XCTAssertTrue(online.hasAnyAlertEnabled)
    }

    // MARK: - Input Parsing & List Management

    @MainActor
    func testParsePlayerInput_acceptsNumericIDsProfileURLsAndAttackURLs() {
        let service = StakeoutService(defaults: .createMockDefaults())

        XCTAssertEqual(service.parsePlayerInput("123456"), 123456)
        XCTAssertEqual(service.parsePlayerInput("  987654  "), 987654)
        XCTAssertEqual(service.parsePlayerInput("https://www.torn.com/profiles.php?XID=2105060"), 2105060)
        XCTAssertEqual(service.parsePlayerInput("https://www.torn.com/profiles.php?xid=2105060&foo=bar"), 2105060)
        XCTAssertEqual(service.parsePlayerInput("https://www.torn.com/loader.php?sid=attack&user2ID=445566"), 445566)
        XCTAssertEqual(service.parsePlayerInput("XID=778899"), 778899)

        XCTAssertNil(service.parsePlayerInput(""))
        XCTAssertNil(service.parsePlayerInput("0"))
        XCTAssertNil(service.parsePlayerInput("-42"))
        XCTAssertNil(service.parsePlayerInput("not-a-player"))
        XCTAssertNil(service.parsePlayerInput("https://www.torn.com/index.php"))
    }

    @MainActor
    func testStakeoutService_enforcesDuplicatesCapRestoreAndToggles() {
        let defaults = UserDefaults.createMockDefaults()
        let service = StakeoutService(defaults: defaults)

        XCTAssertEqual(service.add(input: "101", initialName: "Alpha"), .added(101))
        XCTAssertEqual(service.add(input: "101"), .duplicate(101))
        XCTAssertEqual(service.add(input: "bad-input"), .invalidInput)
        XCTAssertTrue(service.isWatching(101))

        service.toggleAlert(.landed, for: 101)
        service.toggleAlert(.online, for: 101)
        service.toggleAlert(.okay, for: 101)
        XCTAssertEqual(service.targets.first?.alertOnOkay, false)
        XCTAssertEqual(service.targets.first?.alertOnLanded, true)
        XCTAssertEqual(service.targets.first?.alertOnOnline, true)

        for id in 102..<(101 + StakeoutConfig.maxTargets) {
            XCTAssertEqual(service.add(playerID: id), .added(id))
        }
        XCTAssertEqual(service.targets.count, StakeoutConfig.maxTargets)
        XCTAssertEqual(service.add(playerID: 9999), .limitReached(StakeoutConfig.maxTargets))

        let removed = service.targets[0]
        service.remove(playerID: removed.id)
        XCTAssertFalse(service.isWatching(removed.id))
        XCTAssertTrue(service.restore(removed, at: 0))
        XCTAssertEqual(service.targets.first?.id, removed.id)

        let reloaded = StakeoutService(defaults: defaults)
        reloaded.load()
        XCTAssertEqual(reloaded.targets.count, StakeoutConfig.maxTargets)
        XCTAssertEqual(reloaded.targets.first?.alertOnLanded, true)
    }

    @MainActor
    func testStakeoutService_watchedPlayerIDsMatchesTargetsAcrossMutations() {
        let defaults = UserDefaults.createMockDefaults()
        let service = StakeoutService(defaults: defaults)

        XCTAssertTrue(service.watchedPlayerIDs.isEmpty)
        XCTAssertFalse(service.isWatching(101))

        XCTAssertEqual(service.add(playerID: 101, name: "Alpha"), .added(101))
        XCTAssertEqual(service.add(playerID: 202, name: "Beta"), .added(202))
        XCTAssertEqual(service.watchedPlayerIDs, [101, 202])
        XCTAssertTrue(service.isWatching(101))
        XCTAssertTrue(service.isWatching(202))
        XCTAssertFalse(service.isWatching(303))

        // Status snapshot update preserves watchedPlayerIDs without dropping membership.
        _ = service.apply(
            StakeoutSnapshot(
                name: "Alpha",
                status: TornPlayerStatus(
                    state: "Hospital",
                    description: "In hospital",
                    details: nil,
                    until: 1_800_000_100,
                    lastActionStatus: "Offline"
                )
            ),
            to: 101
        )
        XCTAssertEqual(service.watchedPlayerIDs, [101, 202])

        // Removing and restoring updates watchedPlayerIDs immediately.
        let removed = service.targets[0]
        service.remove(playerID: removed.id)
        XCTAssertEqual(service.watchedPlayerIDs, [202])
        XCTAssertFalse(service.isWatching(101))

        XCTAssertTrue(service.restore(removed, at: 0))
        XCTAssertEqual(service.watchedPlayerIDs, [101, 202])
        XCTAssertTrue(service.isWatching(101))

        // Reloading from UserDefaults populates watchedPlayerIDs.
        let reloaded = StakeoutService(defaults: defaults)
        reloaded.load()
        XCTAssertEqual(reloaded.watchedPlayerIDs, [101, 202])
        XCTAssertTrue(reloaded.isWatching(101))
        XCTAssertTrue(reloaded.isWatching(202))

        // Direct targets assignment and hydrated targets also keep watchedPlayerIDs in sync.
        reloaded.targets = [StakeoutTarget(id: 303, name: "Gamma")]
        XCTAssertEqual(reloaded.watchedPlayerIDs, [303])
        XCTAssertFalse(reloaded.isWatching(101))
        XCTAssertTrue(reloaded.isWatching(303))

        let hydrated = StakeoutService(defaults: .createMockDefaults())
        hydrated.applyHydratedTargets(
            .decoded([StakeoutTarget(id: 404, name: "Delta")]),
            expectedGeneration: hydrated.targetsHydrationGeneration
        )
        XCTAssertEqual(hydrated.watchedPlayerIDs, [404])
        XCTAssertTrue(hydrated.isWatching(404))
    }

    // MARK: - Profile Decoding

    func testDecodeProfile_supportsV2NestedAndV1TopLevelPayloads() {
        let v2JSON: [String: Any] = [
            "profile": [
                "id": 4242,
                "name": "Duke",
                "status": [
                    "description": "In hospital for 12 mins",
                    "details": "Mugged by <b>Someone</b>",
                    "state": "Hospital",
                    "until": 1_700_000_720
                ],
                "last_action": [
                    "status": "Offline"
                ]
            ]
        ]

        let v2 = StakeoutService.decodeProfile(Data(), v2JSON)
        XCTAssertEqual(v2?.name, "Duke")
        XCTAssertEqual(v2?.status.state, "Hospital")
        XCTAssertEqual(v2?.status.description, "In hospital for 12 mins")
        XCTAssertEqual(v2?.status.details, "Mugged by Someone")
        XCTAssertEqual(v2?.status.until, 1_700_000_720)
        XCTAssertEqual(v2?.status.lastActionStatus, "Offline")

        let v1JSON: [String: Any] = [
            "name": "Tiny",
            "status": [
                "description": "Okay",
                "state": "Okay",
                "until": 0
            ],
            "last_action": [
                "status": "Online"
            ]
        ]

        let v1 = StakeoutService.decodeProfile(Data(), v1JSON)
        XCTAssertEqual(v1?.name, "Tiny")
        XCTAssertEqual(v1?.status.state, "Okay")
        XCTAssertNil(v1?.status.until)
        XCTAssertEqual(v1?.status.lastActionStatus, "Online")

        XCTAssertNil(StakeoutService.decodeProfile(Data(), [:]))
    }

    // MARK: - AlertPreferences Backward Compatibility

    func testAlertPreferences_decodesStakeoutEnabledDefaultTrueWhenAbsent() throws {
        let legacyJSON = """
        {"masterEnabled": true, "energyFullEnabled": true}
        """
        let prefs = try decode(AlertPreferences.self, from: legacyJSON)
        XCTAssertTrue(prefs.stakeoutEnabled)
    }
}
