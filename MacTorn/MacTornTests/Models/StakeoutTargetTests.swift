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

    // MARK: - Notes, Source Metadata, 50-Target Cap & Import/Sync

    func testStakeoutConfig_maxTargetsRaisedTo50() {
        XCTAssertEqual(StakeoutConfig.maxTargets, 50)
    }

    func testStakeoutTarget_encodesAndDecodesOptionalNoteSourceAndLastSyncedAt() throws {
        let syncedAt = Date(timeIntervalSince1970: 1_750_000_000)
        let target = StakeoutTarget(
            id: 4,
            name: "Duke",
            alertOnOkay: false,
            alertOnLanded: true,
            alertOnOnline: true,
            note: "  Chain filler, low defense  ",
            source: .yata,
            lastSyncedAt: syncedAt
        )
        XCTAssertEqual(target.note, "Chain filler, low defense")
        XCTAssertEqual(target.source, .yata)
        XCTAssertEqual(target.lastSyncedAt, syncedAt)

        let data = try JSONEncoder().encode(target)
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(raw["note"] as? String, "Chain filler, low defense")
        XCTAssertEqual(raw["source"] as? String, "yata")
        XCTAssertNotNil(raw["lastSyncedAt"])

        let roundTripped = try JSONDecoder().decode(StakeoutTarget.self, from: data)
        XCTAssertEqual(roundTripped, target)
    }

    func testStakeoutTarget_tolerantDecodingIgnoresUnknownSourceAndBlankNotes() throws {
        let json = """
        {
            "id": 21,
            "name": "Tiny",
            "note": "   \\n  ",
            "source": "future_source"
        }
        """
        let decoded = try decode(StakeoutTarget.self, from: json)
        XCTAssertEqual(decoded.id, 21)
        XCTAssertEqual(decoded.name, "Tiny")
        XCTAssertNil(decoded.note)
        XCTAssertNil(decoded.source)
        XCTAssertNil(decoded.lastSyncedAt)
    }

    @MainActor
    func testStakeoutService_updateNotePreservesAlertFlagsAndPersists() {
        let defaults = UserDefaults.createMockDefaults()
        let service = StakeoutService(defaults: defaults)
        XCTAssertEqual(service.add(playerID: 4, name: "Duke"), .added(4))
        service.toggleAlert(.okay, for: 4)
        service.toggleAlert(.landed, for: 4)
        service.toggleAlert(.online, for: 4)

        service.updateNote("  Chain filler  ", for: 4)
        XCTAssertEqual(service.targets.first?.note, "Chain filler")
        XCTAssertEqual(service.targets.first?.alertOnOkay, false)
        XCTAssertEqual(service.targets.first?.alertOnLanded, true)
        XCTAssertEqual(service.targets.first?.alertOnOnline, true)

        let reloaded = StakeoutService(defaults: defaults)
        reloaded.load()
        XCTAssertEqual(reloaded.targets.first?.note, "Chain filler")

        service.updateNote("   ", for: 4)
        XCTAssertNil(service.targets.first?.note)
    }

    func testDecodeTornTargetList_supportsArrayDictionaryEmptyAndRejectsMalformed() {
        let arrayJSON: [String: Any] = [
            "list": [
                ["id": 4, "name": "Duke"],
                ["id": 21, "name": "Tiny", "note": "Watch hosp"],
                ["id": 4, "name": "Duplicate Duke"],
                ["id": 0, "name": "Invalid"]
            ]
        ]
        let arrayParsed = StakeoutService.decodeTornTargetList(Data(), arrayJSON)
        XCTAssertEqual(arrayParsed, [
            ImportedStakeoutTarget(id: 4, name: "Duke", note: nil),
            ImportedStakeoutTarget(id: 21, name: "Tiny", note: "Watch hosp")
        ])

        let dictJSON: [String: Any] = [
            "list": [
                "15": ["name": "Leslie"],
                "4": ["id": 4, "name": "Duke"]
            ]
        ]
        let dictParsed = StakeoutService.decodeTornTargetList(Data(), dictJSON)
        XCTAssertEqual(dictParsed, [
            ImportedStakeoutTarget(id: 4, name: "Duke", note: nil),
            ImportedStakeoutTarget(id: 15, name: "Leslie", note: nil)
        ])

        let emptyParsed = StakeoutService.decodeTornTargetList(Data(), ["list": []])
        XCTAssertEqual(emptyParsed, [])

        XCTAssertNil(StakeoutService.decodeTornTargetList(Data(), [:]))
    }

    @MainActor
    func testPreviewAndApplyImport_preservesAlertFlagsAndTruncatesDeterministicallyAt50() {
        let defaults = UserDefaults.createMockDefaults()
        let service = StakeoutService(defaults: defaults)
        let now = Date(timeIntervalSince1970: 1_750_000_123)

        // Seed 48 existing targets; target 1 has custom alert flags.
        service.targets = [
            StakeoutTarget(
                id: 1,
                name: "Duke",
                alertOnOkay: false,
                alertOnLanded: true,
                alertOnOnline: true,
                note: "Old note",
                source: .manual
            )
        ] + (2...48).map { StakeoutTarget(id: $0, name: "Player\($0)") }

        let incoming = [
            ImportedStakeoutTarget(id: 1, name: "Duke", note: "Updated YATA note"),
            ImportedStakeoutTarget(id: 2, name: "Player2", note: nil),
            ImportedStakeoutTarget(id: 100, name: "NewOne", note: "Easy target"),
            ImportedStakeoutTarget(id: 101, name: "NewTwo", note: nil),
            ImportedStakeoutTarget(id: 102, name: "OverCapOne", note: nil),
            ImportedStakeoutTarget(id: 103, name: "OverCapTwo", note: nil)
        ]

        let preview = service.previewImport(incoming, source: .yata)
        XCTAssertEqual(preview.added.map(\.id), [100, 101])
        XCTAssertEqual(preview.updated.map(\.id), [1])
        XCTAssertEqual(preview.skippedCount, 2)
        XCTAssertEqual(preview.unchangedCount, 1)
        XCTAssertEqual(preview.resultingTotalCount, 50)

        let result = service.applyImport(incoming, source: .yata, at: now)
        XCTAssertEqual(result.addedIDs, [100, 101])
        XCTAssertEqual(result.updatedCount, 1)
        XCTAssertEqual(result.skippedCount, 2)
        XCTAssertEqual(service.targets.count, 50)

        let duke = service.targets.first { $0.id == 1 }
        XCTAssertEqual(duke?.note, "Updated YATA note")
        XCTAssertEqual(duke?.alertOnOkay, false, "import must preserve existing alertOnOkay")
        XCTAssertEqual(duke?.alertOnLanded, true, "import must preserve existing alertOnLanded")
        XCTAssertEqual(duke?.alertOnOnline, true, "import must preserve existing alertOnOnline")
        XCTAssertEqual(duke?.lastSyncedAt, now)

        let newOne = service.targets.first { $0.id == 100 }
        XCTAssertEqual(newOne?.name, "NewOne")
        XCTAssertEqual(newOne?.note, "Easy target")
        XCTAssertEqual(newOne?.source, .yata)
        XCTAssertEqual(newOne?.lastSyncedAt, now)
        XCTAssertFalse(service.isWatching(102))
        XCTAssertFalse(service.isWatching(103))
    }

    func testYATATargetSyncService_decodesTargetsErrorsAndEncodesExportPayload() throws {
        let exportJSON = """
        {
            "targets": {
                "21": { "name": "Tiny", "note": "Revive contract", "color": 2 },
                "4": { "name": "Duke", "note": "Chain filler", "color": 1 },
                "bad": { "name": "Ignore" }
            }
        }
        """
        let decoded = try XCTUnwrap(YATATargetSyncService.decodeYATATargets(from: Data(exportJSON.utf8)))
        XCTAssertEqual(decoded, [
            ImportedStakeoutTarget(id: 4, name: "Duke", note: "Chain filler", color: 1),
            ImportedStakeoutTarget(id: 21, name: "Tiny", note: "Revive contract", color: 2)
        ])

        let errDict = Data(#"{"error":{"code":2,"error":"Incorrect key"}}"#.utf8)
        XCTAssertEqual(YATATargetSyncService.decodeYATAError(from: errDict), "Incorrect key")

        let errStr = Data(#"{"error":"Rate limited"}"#.utf8)
        XCTAssertEqual(YATATargetSyncService.decodeYATAError(from: errStr), "Rate limited")

        // Omitted local note and omitted color must not be serialized as "" or 0.
        let targets = [
            StakeoutTarget(id: 4, name: "Duke", note: "Chain filler"),
            StakeoutTarget(id: 21, name: "Tiny", note: nil)
        ]
        let payloadData = try YATATargetSyncService.encodeExportPayload(targets: targets, apiKey: "test-key")
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: payloadData) as? [String: Any])
        XCTAssertEqual(payload["key"] as? String, "test-key")
        XCTAssertEqual(payload["user"] as? String, "MacTorn")
        let encodedTargets = try XCTUnwrap(payload["targets"] as? [String: [String: Any]])
        XCTAssertEqual(encodedTargets["4"]?["note"] as? String, "Chain filler")
        XCTAssertNil(encodedTargets["4"]?["color"], "color must be omitted when not specified")
        XCTAssertNil(encodedTargets["21"]?["note"], "nil note must be omitted instead of sending empty string")
        XCTAssertNil(encodedTargets["21"]?["color"], "color must be omitted instead of sending 0")

        // Preserved remote color is serialized when explicitly provided.
        let colorPreserving = try YATATargetSyncService.encodeExportPayload(
            targets: [YATAExportTarget(id: 4, note: "Updated", color: 3)],
            apiKey: "test-key"
        )
        let colorPayload = try XCTUnwrap(JSONSerialization.jsonObject(with: colorPreserving) as? [String: Any])
        let colorTargets = try XCTUnwrap(colorPayload["targets"] as? [String: [String: Any]])
        XCTAssertEqual(colorTargets["4"]?["note"] as? String, "Updated")
        XCTAssertEqual(colorTargets["4"]?["color"] as? Int, 3)
    }

    func testYATATargetSyncService_rejectsMalformedOrEmpty2xxExportResponses() async {
        let invalidPayloads: [Data] = [
            Data(),
            Data("<html>Cloudflare challenge</html>".utf8),
            Data("{not-json".utf8),
            Data("[]".utf8),
            Data("{}".utf8),
            Data(#"{"message":""}"#.utf8),
            Data(#"{"message":"   "}"#.utf8),
            Data(#"{"message":123}"#.utf8)
        ]

        for body in invalidPayloads {
            let session = MockNetworkSession(
                mockData: body,
                mockResponse: HTTPURLResponse(
                    url: YATATargetSyncService.importURL,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )
            )
            let service = YATATargetSyncService(session: session)
            let result = await service.exportTargets(
                [YATAExportTarget(id: 4, note: "Test", color: nil)],
                apiKey: "test-key"
            )
            if case .failed = result {
                // Expected failure for non-conforming 2xx payload.
            } else {
                XCTFail("Expected malformed 2xx payload to fail, got \(result)")
            }
        }

        let validSession = MockNetworkSession(
            mockData: Data(#"{"message":"Targets updated"}"#.utf8),
            mockResponse: HTTPURLResponse(
                url: YATATargetSyncService.importURL,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )
        )
        let validService = YATATargetSyncService(session: validSession)
        let validResult = await validService.exportTargets(
            [YATAExportTarget(id: 4, note: "Test", color: nil)],
            apiKey: "test-key"
        )
        XCTAssertEqual(validResult, .exported(count: 1, message: "Targets updated"))
    }
}
