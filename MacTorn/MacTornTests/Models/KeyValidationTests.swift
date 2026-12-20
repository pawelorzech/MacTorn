import XCTest
@testable import MacTorn

/// Etap C / ISC-16 — key-info decoding, the pure availability validator, and
/// `AppState.validateKey` over a mock session. The wire shape is pinned to the verified
/// Torn v2 `/key/info` schema.
final class KeyValidationTests: XCTestCase {

    private let fullUserSelections = [
        "basic", "bars", "cooldowns", "travel", "profile", "money", "battlestats",
        "properties", "stocks", "organizedcrime", "refills", "education", "bounties",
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
                             playerID: Int = 42,
                             factionID: Int? = 100) -> [String: Any] {
        [
            "info": [
                "access": ["level": level, "type": type, "faction": factionAccess, "company": false,
                           "log": ["custom_permissions": false, "available": []]],
                "user": ["id": playerID,
                         "faction_id": factionID.map { $0 as Any } ?? NSNull(),
                         "company_id": NSNull()],
                "selections": [
                    "user": userSelections,
                    "faction": factionSelections,
                    "market": marketSelections,
                    "property": [],
                    "torn": tornSelections,
                    "racing": [],
                    "forum": forumSelections,
                    "key": ["info"],
                    "company": [],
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
        // A Custom key that omits battlestats.
        let selections = fullUserSelections.filter { $0 != "battlestats" }
        let info = try decode(keyInfoJSON(level: 3, type: "Custom", userSelections: selections))
        let result = KeyValidator.validate(info)

        let fast = try XCTUnwrap(result.availability.first { $0.endpointID == "user.fast" })
        XCTAssertFalse(fast.available)
        XCTAssertEqual(fast.missingSelections, ["battlestats"])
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
