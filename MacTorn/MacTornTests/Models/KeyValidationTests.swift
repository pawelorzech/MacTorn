import XCTest
@testable import MacTorn

/// Etap C / ISC-16 — key-info decoding, the pure availability validator, and
/// `AppState.validateKey` over a mock session. The wire shape is pinned to the verified
/// Torn v2 `/key/info` schema.
final class KeyValidationTests: XCTestCase {

    private let fullUserSelections = [
        "basic", "bars", "cooldowns", "travel", "profile", "money", "battlestats",
        "properties", "stocks", "icons", "organizedcrime", "refills", "education", "bounties",
        "notifications", "events", "attacks",
    ]

    /// Builds a spec-accurate `/key/info` payload.
    private func keyInfoJSON(level: Int,
                             type: String,
                             userSelections: [String],
                             factionAccess: Bool = true,
                             factionSelections: [String] = ["basic", "chain"],
                             marketSelections: [String] = ["itemmarket", "bazaar"],
                             tornSelections: [String] = ["stocks"],
                             forumSelections: [String] = [],
                             companyAccess: Bool = true,
                             companySelections: [String] = ["profile", "employees", "stock"],
                             playerID: Int = 42,
                             factionID: Int? = 100,
                             companyID: Int? = 200) -> [String: Any] {
        [
            "info": [
                "access": ["level": level, "type": type, "faction": factionAccess, "company": companyAccess,
                           "log": ["custom_permissions": false, "available": []]],
                "user": ["id": playerID,
                         "faction_id": factionID.map { $0 as Any } ?? NSNull(),
                         "company_id": companyID.map { $0 as Any } ?? NSNull()],
                "selections": [
                    "user": userSelections,
                    "faction": factionSelections,
                    "market": marketSelections,
                    "property": [],
                    "torn": tornSelections,
                    "racing": [],
                    "forum": forumSelections,
                    "key": ["info"],
                    "company": companySelections,
                ],
            ],
        ]
    }

    private func decode(_ json: [String: Any]) throws -> TornKeyInfo {
        let data = try JSONSerialization.data(withJSONObject: json)
        return try JSONDecoder().decode(TornKeyInfo.Response.self, from: data).info
    }

    // MARK: - Decoding

    func testDecodesVerifiedSchema() throws {
        let info = try decode(keyInfoJSON(level: 4, type: "Full Access", userSelections: fullUserSelections))
        XCTAssertEqual(info.access.type, "Full Access")
        XCTAssertEqual(info.access.level, 4)
        XCTAssertTrue(info.access.faction)
        XCTAssertEqual(info.user.id, 42)
        XCTAssertEqual(info.user.factionId, 100)
        XCTAssertTrue(info.selections.user.contains("battlestats"))
        XCTAssertEqual(info.selections.market, ["itemmarket", "bazaar"])
    }

    func testDecodesNullFactionId() throws {
        let info = try decode(keyInfoJSON(level: 3, type: "Limited Access",
                                          userSelections: fullUserSelections, factionID: nil))
        XCTAssertNil(info.user.factionId)
    }

    // MARK: - Validator

    func testFullKeyMakesEveryEndpointAvailable() throws {
        let info = try decode(keyInfoJSON(level: 4, type: "Full Access", userSelections: fullUserSelections))
        let result = KeyValidator.validate(info)
        XCTAssertTrue(result.availability.allSatisfy(\.available))
        XCTAssertEqual(result.playerID, 42)
        XCTAssertTrue(result.inFaction)
    }

    func testMissingUserSelectionBlocksTheCriticalFastPoll() throws {
        // A Custom key that omits money blocks user.fast.
        let withoutMoney = fullUserSelections.filter { $0 != "money" }
        let moneyInfo = try decode(keyInfoJSON(level: 3, type: "Custom", userSelections: withoutMoney))
        let moneyResult = KeyValidator.validate(moneyInfo)

        let fast = try XCTUnwrap(moneyResult.availability.first { $0.endpointID == "user.fast" })
        XCTAssertFalse(fast.available)
        XCTAssertEqual(fast.missingSelections, ["money"])

        // A Custom key that omits battlestats blocks user.slow while keeping user.fast available.
        let withoutBattleStats = fullUserSelections.filter { $0 != "battlestats" }
        let slowInfo = try decode(keyInfoJSON(level: 3, type: "Custom", userSelections: withoutBattleStats))
        let slowResult = KeyValidator.validate(slowInfo)

        let fastWithBattleStatsMissing = try XCTUnwrap(slowResult.availability.first { $0.endpointID == "user.fast" })
        XCTAssertTrue(fastWithBattleStatsMissing.available)
        let slow = try XCTUnwrap(slowResult.availability.first { $0.endpointID == "user.slow" })
        XCTAssertFalse(slow.available)
        XCTAssertEqual(slow.missingSelections, ["battlestats"])
    }

    func testCustomKeyWithoutIconsStillHasTheFastPoll() throws {
        let selections = fullUserSelections.filter { $0 != "icons" }
        let info = try decode(keyInfoJSON(level: 3, type: "Custom", userSelections: selections))
        let fast = try XCTUnwrap(KeyValidator.validate(info).availability.first { $0.endpointID == "user.fast" })

        XCTAssertTrue(fast.available)
        XCTAssertEqual(fast.missingSelections, [])
    }

    func testEmptyFactionSelectionsBlocksFaction() throws {
        let info = try decode(keyInfoJSON(level: 3, type: "Limited Access",
                                          userSelections: fullUserSelections, factionSelections: []))
        let result = KeyValidator.validate(info)
        let faction = try XCTUnwrap(result.availability.first { $0.endpointID == "faction.basic" })
        XCTAssertFalse(faction.available)
        XCTAssertEqual(Set(faction.missingSelections), Set(["basic", "chain"]))
    }

    func testParameterizedEndpointsAreAvailableRegardlessOfSelections() throws {
        // A public-only key with no user selections still reaches selection-less endpoints.
        let info = try decode(keyInfoJSON(level: 1, type: "Public Only", userSelections: []))
        let result = KeyValidator.validate(info)
        for id in ["forum.thread", "forum.threads", "faction.rankedwars", "key.info"] {
            let ep = try XCTUnwrap(result.availability.first { $0.endpointID == id })
            XCTAssertTrue(ep.available, "\(id) takes no selections and should be available")
        }
    }

    func testPublicOnlyKeyCannotUseMinimalDedicatedUserEndpoint() throws {
        let info = try decode(keyInfoJSON(level: 1, type: "Public Only", userSelections: []))
        let virus = try XCTUnwrap(KeyValidator.validate(info).availability.first {
            $0.endpointID == "user.virus"
        })
        XCTAssertFalse(virus.available)
        let races = try XCTUnwrap(KeyValidator.validate(info).availability.first {
            $0.endpointID == "user.races"
        })
        XCTAssertFalse(races.available)
    }

    func testCustomKeyRequiresRacesSelectionForRacingEndpoint() throws {
        let withoutRaces = try decode(keyInfoJSON(level: 3, type: "Custom", userSelections: fullUserSelections))
        let missingRaces = try XCTUnwrap(KeyValidator.validate(withoutRaces).availability.first {
            $0.endpointID == "user.races"
        })
        XCTAssertFalse(missingRaces.available)
        XCTAssertEqual(missingRaces.missingSelections, ["races"])

        let withRaces = try decode(keyInfoJSON(level: 3, type: "Custom", userSelections: fullUserSelections + ["races"]))
        let grantedRaces = try XCTUnwrap(KeyValidator.validate(withRaces).availability.first {
            $0.endpointID == "user.races"
        })
        XCTAssertTrue(grantedRaces.available)
    }

    func testFactionNewsRequiresFactionAPIAccessPermission() throws {
        let info = try decode(keyInfoJSON(level: 2, type: "Minimal Access",
                                          userSelections: [], factionAccess: false))
        let news = try XCTUnwrap(KeyValidator.validate(info).availability.first {
            $0.endpointID == "faction.news"
        })
        XCTAssertFalse(news.available)
        XCTAssertEqual(news.unavailabilityReason, .factionAPIAccessDisabled)
    }

    func testFullAccessInFactionPresentationIsReady() throws {
        let info = try decode(keyInfoJSON(level: 4, type: "Full Access", userSelections: fullUserSelections))
        let result = KeyValidator.validate(info)
        XCTAssertTrue(result.keyLimitedEndpoints.isEmpty)
        XCTAssertTrue(result.factionUnavailableEndpoints.isEmpty)

        let presentation = KeyValidationPresentation(result: result)
        XCTAssertEqual(presentation.tone, .ready)
        XCTAssertFalse(presentation.hasKeyLimits)
        XCTAssertEqual(presentation.message, "Full Access, player ID 42")
        XCTAssertEqual(presentation.detail, "All MacTorn features are available with this key.")
        XCTAssertEqual(presentation.announcement, "Full Access, player ID 42. All MacTorn features are available with this key.")
    }

    func testFactionlessFullAccessKeyClassifiesFactionEndpointsAsNotInFaction() throws {
        let info = try decode(keyInfoJSON(level: 4, type: "Full Access",
                                          userSelections: fullUserSelections,
                                          factionAccess: false,
                                          factionID: nil))
        let result = KeyValidator.validate(info)

        XCTAssertFalse(result.inFaction)
        XCTAssertTrue(result.keyLimitedEndpoints.isEmpty)
        let expectedFactionIDs: Set<String> = [
            "faction.basic", "faction.rankedwars", "faction.news", "user.recruiting",
        ]
        XCTAssertEqual(Set(result.factionUnavailableEndpoints.map(\.endpointID)), expectedFactionIDs)
        XCTAssertTrue(result.factionUnavailableEndpoints.allSatisfy {
            !$0.available && $0.unavailabilityReason == .notInFaction
        })
        let nonFaction = result.availability.filter { !expectedFactionIDs.contains($0.endpointID) }
        XCTAssertTrue(nonFaction.allSatisfy { $0.available && $0.unavailabilityReason == nil })

        let presentation = KeyValidationPresentation(result: result)
        XCTAssertEqual(presentation.tone, .ready)
        XCTAssertFalse(presentation.hasKeyLimits)
        XCTAssertTrue(presentation.detail.contains("You are not in a faction"))
        XCTAssertFalse(presentation.detail.contains("Limited by your key"))
        XCTAssertFalse(presentation.detail.contains("Use a key with higher access"))
        XCTAssertTrue(presentation.announcement.contains("You are not in a faction"))
        XCTAssertFalse(presentation.announcement.contains("Limited by your key"))
    }

    func testFactionlessLimitedKeySeparatesKeyLimitsFromFactionStatus() throws {
        let info = try decode(keyInfoJSON(level: 2, type: "Minimal Access",
                                          userSelections: ["basic", "bars", "cooldowns", "travel", "profile"],
                                          factionAccess: false,
                                          factionSelections: [],
                                          marketSelections: [],
                                          tornSelections: [],
                                          factionID: nil))
        let result = KeyValidator.validate(info)

        let expectedFactionIDs: Set<String> = [
            "faction.basic", "faction.rankedwars", "faction.news", "user.recruiting",
        ]
        XCTAssertEqual(Set(result.factionUnavailableEndpoints.map(\.endpointID)), expectedFactionIDs)
        XCTAssertFalse(result.keyLimitedEndpoints.isEmpty)
        XCTAssertTrue(result.keyLimitedEndpoints.allSatisfy { $0.unavailabilityReason == .keyScope })
        XCTAssertTrue(Set(result.keyLimitedEndpoints.map(\.endpointID)).isDisjoint(with: expectedFactionIDs))

        let presentation = KeyValidationPresentation(result: result)
        XCTAssertEqual(presentation.tone, .counting)
        XCTAssertTrue(presentation.hasKeyLimits)
        XCTAssertTrue(presentation.detail.contains("Limited by your key."))
        XCTAssertTrue(presentation.detail.contains("Use a key with higher access to get them."))
        XCTAssertTrue(presentation.detail.contains("You are not in a faction, so faction features are skipped."))
        for factionEndpoint in result.factionUnavailableEndpoints {
            XCTAssertFalse(presentation.detail.contains(factionEndpoint.name),
                           "faction endpoint \(factionEndpoint.name) must not be blamed on the key")
        }
        XCTAssertTrue(presentation.announcement.contains("Limited by your key."))
        XCTAssertTrue(presentation.announcement.contains("You are not in a faction, so faction features are skipped."))
    }

    func testInFactionKeyWithDisabledFactionAPIAccessShowsFactionAPIGuidance() throws {
        let info = try decode(keyInfoJSON(level: 4, type: "Full Access",
                                          userSelections: fullUserSelections,
                                          factionAccess: false,
                                          factionID: 100))
        let result = KeyValidator.validate(info)

        XCTAssertTrue(result.inFaction)
        XCTAssertTrue(result.factionUnavailableEndpoints.isEmpty)
        XCTAssertEqual(result.keyLimitedEndpoints.map(\.endpointID), ["faction.news"])
        XCTAssertEqual(result.keyLimitedEndpoints.first?.unavailabilityReason, .factionAPIAccessDisabled)

        let presentation = KeyValidationPresentation(result: result)
        XCTAssertEqual(presentation.tone, .counting)
        XCTAssertTrue(presentation.hasKeyLimits)
        XCTAssertTrue(presentation.detail.contains("Faction API access is disabled for this key."))
        XCTAssertTrue(presentation.detail.contains("Faction news"))
        XCTAssertFalse(presentation.detail.contains("Limited by your key"))
        XCTAssertFalse(presentation.detail.contains("Use a key with higher access"))
        XCTAssertTrue(presentation.announcement.contains("Faction API access is disabled for this key."))
        XCTAssertTrue(presentation.announcement.contains("Faction news"))
    }

    func testInFactionLimitedKeyWithDisabledFactionAPIAccessReportsBothReasons() throws {
        let info = try decode(keyInfoJSON(level: 2, type: "Minimal Access",
                                          userSelections: ["basic", "bars", "cooldowns", "travel", "profile"],
                                          factionAccess: false,
                                          factionSelections: [],
                                          marketSelections: [],
                                          tornSelections: [],
                                          factionID: 100))
        let result = KeyValidator.validate(info)

        XCTAssertTrue(result.factionUnavailableEndpoints.isEmpty)
        XCTAssertTrue(result.keyLimitedEndpoints.contains { $0.unavailabilityReason == .keyScope })
        XCTAssertTrue(result.keyLimitedEndpoints.contains {
            $0.endpointID == "faction.news" && $0.unavailabilityReason == .factionAPIAccessDisabled
        })

        let presentation = KeyValidationPresentation(result: result)
        XCTAssertEqual(presentation.tone, .counting)
        XCTAssertTrue(presentation.hasKeyLimits)
        XCTAssertTrue(presentation.detail.contains("Limited by your key."))
        XCTAssertTrue(presentation.detail.contains("Faction API access is disabled for this key."))
        XCTAssertTrue(presentation.announcement.contains("Limited by your key."))
        XCTAssertTrue(presentation.announcement.contains("Faction API access is disabled for this key."))
    }

    func testCustomDedicatedEndpointUsesCapabilityList() throws {
        let missing = try decode(keyInfoJSON(level: 4, type: "Custom",
                                             userSelections: fullUserSelections,
                                             marketSelections: [], forumSelections: []))
        let result = KeyValidator.validate(missing)
        XCTAssertFalse(try XCTUnwrap(result.availability.first { $0.endpointID == "market.item" }).available)
        XCTAssertFalse(try XCTUnwrap(result.availability.first { $0.endpointID == "forum.thread" }).available)

        let granted = try decode(keyInfoJSON(level: 4, type: "Custom",
                                             userSelections: fullUserSelections,
                                             marketSelections: ["itemmarket"],
                                             forumSelections: ["thread", "threads"]))
        let grantedResult = KeyValidator.validate(granted)
        XCTAssertTrue(try XCTUnwrap(grantedResult.availability.first { $0.endpointID == "market.item" }).available)
        XCTAssertTrue(try XCTUnwrap(grantedResult.availability.first { $0.endpointID == "forum.thread" }).available)
    }

    func testCategoryMapping() throws {
        func category(_ id: String) throws -> TornKeyInfo.Category {
            try XCTUnwrap(TornEndpointRegistry.endpoint(id: id)).keyCategory
        }
        XCTAssertEqual(try category("user.fast"), .user)
        XCTAssertEqual(try category("user.slow"), .user)
        XCTAssertEqual(try category("user.v2"), .user)
        XCTAssertEqual(try category("faction.basic"), .faction)
        XCTAssertEqual(try category("market.item"), .market)
        XCTAssertEqual(try category("torn.stocks"), .torn)
        XCTAssertEqual(try category("forum.thread"), .forum)
    }

    // MARK: - AppState.validateKey

    @MainActor
    private func makeState(_ mock: MockNetworkSession) -> AppState {
        AppState(session: mock,
                 connectivity: ControllableConnectivity(connected: true),
                 defaults: .createMockDefaults())
    }

    @MainActor
    func testValidateKeyPublishesSuccess() async throws {
        let mock = MockNetworkSession()
        try mock.setSuccessResponse(json: keyInfoJSON(level: 4, type: "Full Access",
                                                      userSelections: fullUserSelections))
        let state = makeState(mock)
        state.apiKey = "sample-onboarding-value"

        await state.validateKey()

        guard case .success(let result) = state.keyValidation else {
            return XCTFail("expected success, got \(state.keyValidation)")
        }
        XCTAssertEqual(result.accessType, "Full Access")
        XCTAssertEqual(result.playerID, 42)
        XCTAssertTrue(result.availability.allSatisfy(\.available))
        XCTAssertNotNil(state.requester.keyInfo)
    }

    @MainActor
    func testValidateKeyClassifiesErrorEnvelope() async throws {
        let mock = MockNetworkSession()
        try mock.setTornAPIErrorV2(code: 2, message: "Incorrect key")
        let state = makeState(mock)
        state.apiKey = "sample-onboarding-value"

        await state.validateKey()

        guard case .failure = state.keyValidation else {
            return XCTFail("expected failure for a bad key")
        }
        XCTAssertNil(state.requester.keyInfo, "a failed validation must not leave stale key info")
    }

    /// A halt belongs to the saved key. Testing a different key in Settings must still reach
    /// Torn, or a user locked out by a bad key could never check its replacement.
    @MainActor
    func testAHaltedAccountCanStillValidateANewKey() async throws {
        let mock = MockNetworkSession()
        try mock.setTornAPIErrorV2(code: 2, message: "Incorrect key")
        let state = makeState(mock)
        state.apiKey = "revoked-key"
        await state.validateKey()
        XCTAssertTrue(state.keyHalted, "precondition: the saved key is halted")

        try mock.setSuccessResponse(json: keyInfoJSON(level: 4, type: "Full Access",
                                                      userSelections: fullUserSelections))
        let before = mock.requestedURLs.count
        await state.validateKey("replacement-key")

        guard case .success = state.keyValidation else {
            return XCTFail("expected the new key to validate, got \(state.keyValidation)")
        }
        XCTAssertEqual(mock.requestedURLs.count, before + 1)
    }

    @MainActor
    func testRecoverableAccountWidePauseStillAllowsValidatingReplacementKey() async throws {
        let mock = MockNetworkSession()
        try mock.setTornAPIErrorV2(code: 11, message: "Key change error")
        let state = makeState(mock)
        state.apiKey = "saved-key"

        await state.validateKey()
        XCTAssertTrue(state.requester.isPaused("key.info"),
                      "precondition: recoverable account-wide error pauses key.info for the saved key")

        // Retrying the same saved key remains gated by the active account's pause.
        let beforeSameKey = mock.requestedURLs.count
        await state.validateKey("saved-key")
        guard case .failure = state.keyValidation else {
            return XCTFail("expected saved key to remain paused, got \(state.keyValidation)")
        }
        XCTAssertEqual(mock.requestedURLs.count, beforeSameKey,
                       "same saved key must still respect the active account's pause")

        // Testing a replacement key bypasses the saved key's recoverable pause.
        try mock.setSuccessResponse(json: keyInfoJSON(level: 4, type: "Full Access",
                                                      userSelections: fullUserSelections))
        await state.validateKey("replacement-key")

        guard case .success(let result) = state.keyValidation else {
            return XCTFail("expected replacement key to validate, got \(state.keyValidation)")
        }
        XCTAssertEqual(result.accessType, "Full Access")
        XCTAssertEqual(mock.requestedURLs.count, beforeSameKey + 1)
        XCTAssertTrue(state.requester.isPaused("key.info"),
                      "validating a replacement key must not clear the saved key's gate pause")
    }

    @MainActor
    func testFailingUnsavedCandidateKeyDoesNotPauseActiveKeyInfo() async throws {
        let mock = MockNetworkSession()
        try mock.setTornAPIErrorV2(code: 11, message: "Key change error")
        let state = makeState(mock)
        state.apiKey = "saved-key"

        await state.validateKey("bad-key")

        guard case .failure = state.keyValidation else {
            return XCTFail("expected candidate key validation to fail, got \(state.keyValidation)")
        }
        XCTAssertFalse(state.requester.isPaused("key.info"),
                       "a failing unsaved candidate key must not pause key.info for the active account")

        try mock.setSuccessResponse(json: keyInfoJSON(level: 4, type: "Full Access",
                                                      userSelections: fullUserSelections))
        let beforeSecondCandidate = mock.requestedURLs.count
        await state.validateKey("next-key")
        guard case .success = state.keyValidation else {
            return XCTFail("expected another candidate key to validate, got \(state.keyValidation)")
        }
        XCTAssertEqual(mock.requestedURLs.count, beforeSecondCandidate + 1)

        await state.loadKeyInfoIfNeeded()
        XCTAssertNotNil(state.requester.keyInfo,
                        "active account loadKeyInfoIfNeeded must remain unblocked after candidate key failure")
        XCTAssertEqual(mock.requestedURLs.count, beforeSecondCandidate + 2)
    }

    @MainActor
    func testIPBlockStillBlocksOverrideKeyAndRecordsNewIPBlock() async throws {
        let mock = MockNetworkSession()
        try mock.setTornAPIErrorV2(code: 8, message: "IP block")
        let state = makeState(mock)
        state.apiKey = "saved-key"

        // An IP block returned for an unsaved candidate key is network-scoped and must be recorded.
        await state.validateKey("first-key")
        guard case .failure = state.keyValidation else {
            return XCTFail("expected IP block failure, got \(state.keyValidation)")
        }
        XCTAssertTrue(state.requester.isPaused("key.info"),
                      "network-scoped IP block must be recorded in the gate")

        // Subsequent override-key validation must be blocked before hitting the network.
        try mock.setSuccessResponse(json: keyInfoJSON(level: 4, type: "Full Access",
                                                      userSelections: fullUserSelections))
        let beforeSecond = mock.requestedURLs.count
        await state.validateKey("second-key")

        guard case .failure(let message) = state.keyValidation else {
            return XCTFail("expected IP block to prevent override validation, got \(state.keyValidation)")
        }
        XCTAssertEqual(mock.requestedURLs.count, beforeSecond,
                       "override key must not hit the network during an active IP block")
        XCTAssertTrue(message.contains("blocked this network"),
                      "expected IP block explanation, got: \(message)")
    }

    @MainActor
    func testPerMinuteCapStillBlocksOverrideKey() async throws {
        let mock = MockNetworkSession()
        try mock.setSuccessResponse(json: keyInfoJSON(level: 4, type: "Full Access",
                                                      userSelections: fullUserSelections))
        let state = makeState(mock)
        state.apiKey = "saved-key"

        // Even when the saved key also has a key-scoped pause, the per-minute cap still blocks
        // override validation and surfaces the per-minute cap explanation.
        state.requester.gate.noteAccountWideFailure(TornAPIError.classify(code: 11, message: "Key change error"))
        let endpoint = try XCTUnwrap(TornEndpointRegistry.endpoint(id: "key.info"))
        for _ in 0..<state.requester.budget.hardCapPerMinute {
            state.requester.budget.record(endpoint)
        }

        let before = mock.requestedURLs.count
        await state.validateKey("replacement-key")

        guard case .failure(let message) = state.keyValidation else {
            return XCTFail("expected per-minute cap to block override validation, got \(state.keyValidation)")
        }
        XCTAssertEqual(mock.requestedURLs.count, before,
                       "override key must still respect the shared per-minute request cap")
        XCTAssertEqual(message, TornEndpointDenial.perMinuteCapReached.userExplanation)
    }

    @MainActor
    func testValidateKeyWithEmptyKeyFailsWithoutNetwork() async {
        let mock = MockNetworkSession()
        let state = makeState(mock)
        state.apiKey = ""

        await state.validateKey()

        guard case .failure = state.keyValidation else {
            return XCTFail("empty key should fail fast")
        }
        XCTAssertTrue(mock.requestedURLs.isEmpty, "no request should be made for an empty key")
    }

    /// "Test Connection" on a typed-but-unsaved key reports on that key only. It used to
    /// write the candidate's capabilities into `keyInfo`, which the endpoint gate reads
    /// for the *saved* key — so testing a limited key narrowed the active account's polls.
    /// (Audit F-02.)
    @MainActor
    func testValidatingAnUnsavedKeyDoesNotReplaceTheActiveKeyInfo() async throws {
        let mock = MockNetworkSession()
        try mock.setSuccessResponse(json: keyInfoJSON(level: 4, type: "Full Access",
                                                      userSelections: fullUserSelections))
        let state = makeState(mock)
        state.apiKey = "sample-saved-value"
        await state.validateKey()
        XCTAssertEqual(state.requester.keyInfo?.access.level, 4, "precondition: the saved key's info")

        try mock.setSuccessResponse(json: keyInfoJSON(level: 1, type: "Public Only",
                                                      userSelections: ["basic"]))
        await state.validateKey("sample-typed-value")

        guard case .success(let result) = state.keyValidation else {
            return XCTFail("the typed key's result must still be reported, got \(state.keyValidation)")
        }
        XCTAssertEqual(result.accessType, "Public Only")
        XCTAssertEqual(state.requester.keyInfo?.access.level, 4,
                       "the active account's capabilities must not be replaced by an unsaved key's")
    }

    @MainActor
    func testChangingKeyResetsValidation() async throws {
        let mock = MockNetworkSession()
        try mock.setSuccessResponse(json: keyInfoJSON(level: 4, type: "Full Access",
                                                      userSelections: fullUserSelections))
        let state = makeState(mock)
        state.apiKey = "sample-onboarding-value"
        await state.validateKey()
        XCTAssertNotNil(state.requester.keyInfo)

        state.apiKey = "sample-different-value"
        XCTAssertEqual(state.keyValidation, .idle)
        XCTAssertNil(state.requester.keyInfo)
    }
}
