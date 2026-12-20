import XCTest
@testable import MacTorn

final class TornResponseTests: XCTestCase {

    // MARK: - Full Decoding Tests

    func testDecoding_validFullResponse() throws {
        let data = try TornAPIFixtures.toData(TornAPIFixtures.validFullResponse())
        let response = try JSONDecoder().decode(TornResponse.self, from: data)

        XCTAssertEqual(response.name, "TestPlayer")
        XCTAssertEqual(response.playerId, 123456)
        XCTAssertNotNil(response.energy)
        XCTAssertNotNil(response.nerve)
        XCTAssertNotNil(response.life)
        XCTAssertNotNil(response.happy)
        XCTAssertNotNil(response.cooldowns)
        XCTAssertNotNil(response.travel)
        XCTAssertNotNil(response.status)
        XCTAssertNotNil(response.events)
    }

    // MARK: - Bars Computed Property Tests

    func testBars_allBarsPresent() throws {
        let data = try TornAPIFixtures.toData(TornAPIFixtures.validFullResponse())
        let response = try JSONDecoder().decode(TornResponse.self, from: data)

        let bars = response.bars
        XCTAssertNotNil(bars)
        XCTAssertEqual(bars?.energy.current, 100)
        XCTAssertEqual(bars?.nerve.current, 50)
        XCTAssertEqual(bars?.life.current, 7500)
        XCTAssertEqual(bars?.happy.current, 5000)
    }

    func testBars_missingBar() throws {
        let json: [String: Any] = [
            "name": "TestPlayer",
            "player_id": 123456,
            "energy": TornAPIFixtures.energyFull,
            "nerve": TornAPIFixtures.energyHalf
            // Missing life and happy
        ]
        let data = try TornAPIFixtures.toData(json)
        let response = try JSONDecoder().decode(TornResponse.self, from: data)

        XCTAssertNil(response.bars) // Should be nil because not all bars present
    }

    // MARK: - Error Response Tests

    func testDecoding_errorResponse() throws {
        let data = try TornAPIFixtures.toData(TornAPIFixtures.tornErrorInvalidKey)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(tornAPIError(in: json)?.tornCode, 2)
    }

    // MARK: - TornEvent Tests

    func testTornEvent_cleanEvent() throws {
        let json: [String: Any] = [
            "timestamp": 1700000000,
            "event": "You received a message from <a href='profile.php?XID=12345'>SomePlayer</a>.",
            "seen": 0
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        let event = try JSONDecoder().decode(TornEvent.self, from: data)

        XCTAssertEqual(event.cleanEvent, "You received a message from SomePlayer.")
    }

    func testTornEvent_cleanEvent_decodesHTMLEntities() throws {
        let json: [String: Any] = [
            "timestamp": 1700000000,
            "event": "You bought 5x Xanax from <a href='bazaar.php?userId=123'>Bob&#039;s</a> &amp; Alice&apos;s bazaar &quot;Cheap&quot; &lt;deal&gt;.",
            "seen": 0
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        let event = try JSONDecoder().decode(TornEvent.self, from: data)

        XCTAssertEqual(event.cleanEvent, "You bought 5x Xanax from Bob's & Alice's bazaar \"Cheap\" <deal>.")
    }

    /// Event bodies carry another player's name and message, so they are attacker-influenced
    /// text on a string that reaches both Text and the VoiceOver label.
    private func event(_ body: String) throws -> TornEvent {
        let data = try JSONSerialization.data(withJSONObject: [
            "timestamp": 1700000000, "event": body, "seen": 0
        ])
        return try JSONDecoder().decode(TornEvent.self, from: data)
    }

    func testTornEvent_cleanEvent_stripsBidiOverrides() throws {
        // U+202E flips the following run right-to-left, which is how a display name is made
        // to read as something other than what it is.
        let spoof = try event("You were mugged by \u{202E}revilEvil\u{202C} for $500.")
        XCTAssertEqual(spoof.cleanEvent, "You were mugged by revilEvil for $500.")
        XCTAssertFalse(spoof.cleanEvent.unicodeScalars.contains { $0.value == 0x202E })
    }

    func testTornEvent_cleanEvent_stripsControlCharactersAndNewlines() throws {
        let noisy = try event("Attack\u{0}ed by\n\rSomeone\u{1}\u{7}!")
        XCTAssertEqual(noisy.cleanEvent, "Attacked bySomeone!")
        XCTAssertFalse(noisy.cleanEvent.contains("\n"))
    }

    func testTornEvent_cleanEvent_stripsZeroWidthCharacters() throws {
        let hidden = try event("Some\u{200B}Player attacked you")
        XCTAssertEqual(hidden.cleanEvent, "SomePlayer attacked you")
    }

    func testTornEvent_cleanEvent_capsLength() throws {
        let long = try event(String(repeating: "x", count: 500))
        XCTAssertEqual(long.cleanEvent.count, 120)
    }

    /// The cap must measure what the user sees. Tags are stripped first, so markup does not
    /// eat the budget and truncate legible text.
    func testTornEvent_cleanEvent_capMeasuresVisibleTextNotMarkup() throws {
        let padded = "<a href='" + String(repeating: "z", count: 300) + "'>Player</a> attacked you"
        XCTAssertEqual(try event(padded).cleanEvent, "Player attacked you")
    }

    func testTornEvent_cleanEvent_leavesOrdinaryTextAlone() throws {
        let plain = "You were mugged by SomePlayer for $500."
        XCTAssertEqual(try event(plain).cleanEvent, plain)
    }

    /// U+200D is category Cf like the bidi overrides, but it is the glue in every emoji ZWJ
    /// sequence. Stripping it decomposes one grapheme into several, which is corruption of
    /// legitimate content rather than defence against spoofing.
    func testTornEvent_cleanEvent_preservesEmojiZWJSequences() throws {
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"      // 👨‍👩‍👧
        let flag = "\u{1F3F3}\u{FE0F}\u{200D}\u{1F308}"                 // 🏳️‍🌈
        XCTAssertEqual(try event("Gift from \(family)").cleanEvent, "Gift from \(family)")
        XCTAssertEqual(try event("Joined \(flag)").cleanEvent, "Joined \(flag)")
        XCTAssertEqual(try event(family).cleanEvent.count, 1, "stays one grapheme")
    }

    /// The ZWJ exception must be exactly one scalar wide — every other format character
    /// that enables spoofing has to keep going.
    func testTornEvent_cleanEvent_zwjExceptionDoesNotLeakToOtherFormatChars() throws {
        let noisy = try event("a\u{200B}b\u{202E}c\u{2066}d\u{200F}e")
        XCTAssertEqual(noisy.cleanEvent, "abcde",
                       "ZWSP, RLO, LRI and RLM must still be stripped")
    }

    /// Variation selectors and keycap marks are neither Cc nor Cf, so they were never at
    /// risk — pinned so a future widening of the filter cannot quietly break them.
    func testTornEvent_cleanEvent_preservesVariationSelectorsAndKeycaps() throws {
        let keycap = "1\u{FE0F}\u{20E3}"                                 // 1️⃣
        let thumbsUpToned = "\u{1F44D}\u{1F3FD}"                         // 👍🏽
        XCTAssertEqual(try event(keycap).cleanEvent, keycap)
        XCTAssertEqual(try event(thumbsUpToned).cleanEvent, thumbsUpToned)
    }

    func testTornEvent_date() throws {
        let json: [String: Any] = [
            "timestamp": 1700000000,
            "event": "Test event",
            "seen": 0
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        let event = try JSONDecoder().decode(TornEvent.self, from: data)

        XCTAssertEqual(event.date, Date(timeIntervalSince1970: 1700000000))
    }

    // MARK: - V1 Model Equatable Conformance

    func testV1Models_conformToEquatableAndAttackResultIgnoresFallbackUUID() throws {
        let data = try TornAPIFixtures.toData(TornAPIFixtures.validFullResponse())
        let responseA = try JSONDecoder().decode(TornResponse.self, from: data)
        let responseB = try JSONDecoder().decode(TornResponse.self, from: data)
        XCTAssertEqual(responseA, responseB)

        let timestampOnlyA = TornResponse(
            name: "Tester", playerId: 1, energy: Bar(current: 100, maximum: 150),
            nerve: nil, life: nil, happy: nil, cooldowns: nil, travel: nil, status: nil,
            events: nil, serverTimestamp: 1_700_000_000, legacyTimestamp: nil
        )
        let timestampOnlyB = TornResponse(
            name: "Tester", playerId: 1, energy: Bar(current: 100, maximum: 150),
            nerve: nil, life: nil, happy: nil, cooldowns: nil, travel: nil, status: nil,
            events: nil, serverTimestamp: 1_700_000_030, legacyTimestamp: nil
        )
        XCTAssertNotEqual(timestampOnlyA, timestampOnlyB)
        XCTAssertTrue(timestampOnlyA.equalsIgnoringTimestamps(timestampOnlyB))
        XCTAssertEqual(timestampOnlyA.scheduleInputs, timestampOnlyB.scheduleInputs)

        let eventA = try event("Hello").identified(by: "ev1")
        let eventB = try event("Hello").identified(by: "ev1")
        let eventC = try event("Hello").identified(by: "ev2")
        XCTAssertEqual(eventA, eventB)
        XCTAssertNotEqual(eventA, eventC)

        let statsA = BattleStats(strength: 100, defense: 200, speed: 300, dexterity: 400)
        let statsB = BattleStats(strength: 100, defense: 200, speed: 300, dexterity: 400)
        let statsC = BattleStats(strength: 101, defense: 200, speed: 300, dexterity: 400)
        XCTAssertEqual(statsA, statsB)
        XCTAssertNotEqual(statsA, statsC)

        // Nil-code AttackResult generates a fallback UUID for `id`, which must not break equality.
        let attackA = AttackResult(
            code: nil, timestampStarted: 1000, timestampEnded: 1005,
            attackerId: 1, attackerName: "Alice", defenderId: 2, defenderName: "Bob",
            result: "Attacked", respect: 2.5
        )
        let attackB = AttackResult(
            code: nil, timestampStarted: 1000, timestampEnded: 1005,
            attackerId: 1, attackerName: "Alice", defenderId: 2, defenderName: "Bob",
            result: "Attacked", respect: 2.5
        )
        let attackDifferent = AttackResult(
            code: nil, timestampStarted: 1000, timestampEnded: 1005,
            attackerId: 1, attackerName: "Alice", defenderId: 2, defenderName: "Bob",
            result: "Mugged", respect: 2.5
        )
        XCTAssertNotEqual(attackA.id, attackB.id)
        XCTAssertEqual(attackA, attackB)
        XCTAssertNotEqual(attackA, attackDifferent)

        let chainA = FactionChain(current: 10, max: 100, timeout: 1_700_000_300, cooldown: 0, end: 1_700_000_300)
        let chainB = FactionChain(current: 10, max: 100, timeout: 1_700_000_300, cooldown: 0, end: 1_700_000_300)
        let chainC = FactionChain(current: 11, max: 100, timeout: 1_700_000_300, cooldown: 0, end: 1_700_000_300)
        XCTAssertEqual(chainA, chainB)
        XCTAssertNotEqual(chainA, chainC)

        let factionA = FactionData(name: "Guild", factionId: 42, respect: 5000, chain: chainA)
        let factionB = FactionData(name: "Guild", factionId: 42, respect: 5000, chain: chainB)
        let factionC = FactionData(name: "Guild", factionId: 42, respect: 5001, chain: chainB)
        XCTAssertEqual(factionA, factionB)
        XCTAssertNotEqual(factionA, factionC)
    }
}

// MARK: - URL Redactor (F-02)

final class TornRedactedURLTests: XCTestCase {
    /// Documents the exact bug F-02 fixes. The previous code logged
    /// `url.absoluteString.prefix(80)`; for a short Torn API key (16 chars)
    /// the entire key landed in os_log. The redactor must never emit values.
    func testRedactor_doesNotLeakAPIKey() {
        let secret = "AbCdEfGhIjKlMnOp"
        let url = URL(string: "https://api.torn.com/user/?selections=basic,bars&key=\(secret)")!
        let redacted = tornRedactedURL(url)
        XCTAssertFalse(redacted.contains(secret), "redactor leaked API key: \(redacted)")
    }

    func testRedactor_keepsHostAndPath() {
        // URL.path strips the trailing slash in Foundation, so the redacted form is
        // .../user (no trailing slash). What we actually care about is that host + path
        // survive intact and only values are dropped.
        let url = URL(string: "https://api.torn.com/user/?selections=basic&key=XYZ")!
        let out = tornRedactedURL(url)
        XCTAssertTrue(out.contains("api.torn.com"))
        XCTAssertTrue(out.contains("/user"))
        XCTAssertFalse(out.contains("XYZ"))
    }

    func testRedactor_listsQueryKeysSorted() {
        let url = URL(string: "https://api.torn.com/v2/market/123?selections=itemmarket&key=XYZ")!
        XCTAssertEqual(tornRedactedURL(url), "https://api.torn.com/v2/market/123?[key,selections]")
    }

    func testRedactor_handlesNoQueryString() {
        let url = URL(string: "https://api.torn.com/v2/market/123")!
        XCTAssertEqual(tornRedactedURL(url), "https://api.torn.com/v2/market/123")
    }

    func testRedactor_doesNotLeakKeyEvenWithSpecialChars() {
        let secret = "Ab&Cd=Ef Gh"
        let raw = "https://api.torn.com/user/?selections=basic&key=\(secret)"
        guard let url = URL(string: raw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? raw) else {
            return XCTFail("could not build URL")
        }
        XCTAssertFalse(tornRedactedURL(url).contains("Ef"))
    }
}

// MARK: - Notification Sanitizer (F-08)

final class NotificationSanitizerTests: XCTestCase {
    /// `String.prefix(_:)` has a precondition of `maxLength >= 0` and traps below it. No
    /// caller passes a negative today, but the sanitiser is a shared `String` helper now, so
    /// a future caller computing a limit must get an empty string rather than a crash.
    func testSanitize_negativeMaxLengthDoesNotTrap() {
        XCTAssertEqual("Travel: Mexico".sanitizedForDisplay(limit: -1), "")
        XCTAssertEqual("Travel: Mexico".sanitizedForDisplay(limit: 0), "")
    }
}

// MARK: - KeychainStore (F-01)

final class KeychainStoreTests: XCTestCase {
    /// A per-process service, so the real "com.mactorn.app" entry is never touched.
    private let store = KeychainAPIKeyStore(service: "com.mactorn.app.tests.\(ProcessInfo.processInfo.processIdentifier)")

    override func setUp() {
        super.setUp()
        KeychainStore.delete(service: store.service)
    }

    override func tearDown() {
        KeychainStore.delete(service: store.service)
        super.tearDown()
    }

    func testKeychain_setAndGetRoundtrip() {
        store.set("AbCdEfGh12345678")
        XCTAssertEqual(store.get(), "AbCdEfGh12345678")
    }

    func testKeychain_setOverwrites() {
        store.set("first")
        store.set("second")
        XCTAssertEqual(store.get(), "second")
    }

    func testKeychain_deleteClears() {
        store.set("xyz")
        KeychainStore.delete(service: store.service)
        XCTAssertNil(store.get())
    }

    func testKeychain_setEmptyDeletes() {
        store.set("xyz")
        store.set("")
        XCTAssertNil(store.get())
    }
}

// MARK: - Torn API Error Envelope Contract

/// Contract tests for `tornAPIError(in:)` against the two error envelopes
/// documented by Torn: the legacy v1 nested form and the v2 top-level form (per the
/// official OpenAPI spec at https://api.torn.com/v2). Mocks mirror the documented
/// schema exactly — `code` (int) + `error` (string), siblings in v2, nested in v1.
final class TornAPIErrorEnvelopeTests: XCTestCase {

    func testV2Envelope_topLevelCodeAndErrorString() {
        // Per spec ErrorTooManyRequests: {"code":5,"error":"Too many requests"}
        let json: [String: Any] = ["code": 5, "error": "Too many requests"]
        XCTAssertEqual(tornAPIError(in: json)?.tornCode, 5)
    }

    func testV2Envelope_incorrectKey() {
        let json: [String: Any] = ["code": 2, "error": "Incorrect key"]
        XCTAssertEqual(tornAPIError(in: json)?.tornCode, 2)
    }

    func testV1Envelope_nestedErrorObject() {
        // Legacy v1: {"error":{"code":2,"error":"Incorrect Key"}}
        let json: [String: Any] = ["error": ["code": 2, "error": "Incorrect Key"]]
        XCTAssertEqual(tornAPIError(in: json)?.tornCode, 2)
    }

    func testSuccessPayload_v2Market_returnsNil() {
        // A real /v2/market/{id} success has no error envelope.
        let json: [String: Any] = ["itemmarket": ["listings": [["price": 1000, "amount": 5]]]]
        XCTAssertNil(tornAPIError(in: json))
    }

    func testSuccessPayload_v2Forum_returnsNil() {
        let json: [String: Any] = ["thread": ["title": "Topic", "posts": 42]]
        XCTAssertNil(tornAPIError(in: json))
    }

    func testEmptyObject_returnsNil() {
        XCTAssertNil(tornAPIError(in: [:]))
    }

    /// A bare top-level `error` string without a sibling `code` is NOT treated as the
    /// v2 envelope — guards against false positives from unrelated `error` fields.
    func testTopLevelErrorStringWithoutCode_returnsNil() {
        let json: [String: Any] = ["error": "some unrelated field"]
        XCTAssertNil(tornAPIError(in: json))
    }
}

// MARK: - Main user snapshot semantic contract

final class UserSnapshotContractTests: XCTestCase {
    private let requested = [
        "basic", "bars", "cooldowns", "travel", "profile", "money",
        "battlestats", "properties", "stocks",
    ]

    func testFullCapabilitiesAcceptARealSnapshot() async throws {
        let service = UserSnapshotService(session: MockNetworkSession())
        let data = try TornAPIFixtures.toData(TornAPIFixtures.validFullResponse())
        let result = await service.parseSnapshot(
            data: data,
            requestedSelections: requested,
            grantedSelections: requested
        )
        guard case .success = result else {
            return XCTFail("Expected .success for full snapshot, got \(result)")
        }
    }

    func testCustomProfileCapabilityDoesNotArbitrarilyRequireBars() async throws {
        let service = UserSnapshotService(session: MockNetworkSession())
        let profileOnly: [String: Any] = [
            "name": "CustomKeyPlayer",
            "player_id": 42,
        ]
        let data = try TornAPIFixtures.toData(profileOnly)
        let result = await service.parseSnapshot(
            data: data,
            requestedSelections: requested,
            grantedSelections: ["profile"]
        )
        guard case .success = result else {
            return XCTFail("Expected .success for profile-only snapshot, got \(result)")
        }
    }

    func testUnderprivilegedKeyWithoutRequestedCapabilitiesRejectsPayload() async throws {
        let service = UserSnapshotService(session: MockNetworkSession())
        let data = try TornAPIFixtures.toData(["name": "Unexpected"])
        let result = await service.parseSnapshot(
            data: data,
            requestedSelections: requested,
            grantedSelections: []
        )
        guard case .malformed = result else {
            return XCTFail("Expected .malformed when no capabilities are granted, got \(result)")
        }
    }

    func testEmptyObjectIsNeverASuccessfulSnapshot() async throws {
        let service = UserSnapshotService(session: MockNetworkSession())
        let data = try TornAPIFixtures.toData([:])
        let result = await service.parseSnapshot(
            data: data,
            requestedSelections: requested,
            grantedSelections: nil
        )
        guard case .malformed = result else {
            return XCTFail("Expected .malformed for empty object, got \(result)")
        }
    }
}
