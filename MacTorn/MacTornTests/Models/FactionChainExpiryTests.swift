import XCTest
@testable import MacTorn

/// Torn's v1 `faction/?selections=chain` sends `timeout` as **seconds remaining** and
/// `end` as the absolute expiry (verified live 2026-09-01). The app's consumers compare
/// `timeout` against the server clock as an absolute timestamp, so the value has to be
/// resolved at the fetch boundary. These tests pin that contract; before the fix the
/// chain card read 0:00, the alert never fired and Next Action pointed at 1970.
@MainActor
final class FactionChainExpiryTests: XCTestCase {
    /// Verbatim live payload shape from 2026-09-01 (server_time 1_788_292_436).
    private let liveChainJSON: [String: Any] = [
        "current": 1,
        "max": 10,
        "timeout": 146,
        "modifier": 1,
        "cooldown": 0,
        "start": 1_788_292_282,
        "end": 1_788_292_582,
    ]

    private func decode(_ json: [String: Any]) throws -> FactionChain {
        let data = try JSONSerialization.data(withJSONObject: json)
        return try JSONDecoder().decode(FactionChain.self, from: data)
    }

    // MARK: - Decoding

    func testDecodesEndAndKeepsRawTimeout() throws {
        let chain = try decode(liveChainJSON)
        XCTAssertEqual(chain.timeout, 146, "raw wire value is seconds remaining")
        XCTAssertEqual(chain.end, 1_788_292_582)
    }

    func testMissingOrZeroEndDecodesAsNil() throws {
        XCTAssertNil(try decode(["current": 1, "max": 10, "timeout": 30, "cooldown": 0]).end)
        XCTAssertNil(try decode(["current": 0, "max": 10, "timeout": 0, "cooldown": 0, "end": 0]).end)
    }

    // MARK: - Resolution

    func testResolvingExpiryPrefersTornEndTimestamp() throws {
        let chain = try decode(liveChainJSON)
        let resolved = chain.resolvingExpiry(fetchedAt: Date(), clock: .synchronized)
        XCTAssertEqual(resolved.timeout, 1_788_292_582, "`end` is Torn's own absolute expiry")
        XCTAssertEqual(resolved.end, 1_788_292_582)
        XCTAssertEqual(resolved.current, 1)
        XCTAssertEqual(resolved.max, 10)
    }

    func testResolvingExpiryAnchorsRelativeTimeoutToServerClockWhenEndIsAbsent() throws {
        let chain = try decode(["current": 42, "max": 100, "timeout": 250, "cooldown": 0])
        let fetchedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = ServerClock(offset: 90)   // Mac is 90 s behind Torn
        let resolved = chain.resolvingExpiry(fetchedAt: fetchedAt, clock: clock)
        XCTAssertEqual(resolved.timeout, 1_700_000_000 + 90 + 250,
                       "seconds remaining are anchored to Torn's now at receipt, not the Mac's")
        XCTAssertEqual(resolved.end, resolved.timeout)
    }

    func testInactiveChainIsLeftUntouched() throws {
        let idle = try decode(["current": 0, "max": 10, "timeout": 0, "cooldown": 0])
        let resolved = idle.resolvingExpiry(fetchedAt: Date(), clock: .synchronized)
        XCTAssertEqual(resolved.timeout, 0, "no chain, no expiry to invent")
        XCTAssertNil(resolved.end)

        let cooling = try decode(["current": 0, "max": 10, "timeout": 0, "cooldown": 3_600])
        XCTAssertEqual(cooling.resolvingExpiry(fetchedAt: Date(), clock: .synchronized).cooldown, 3_600)
    }

    // MARK: - End to end through the fetch boundary

    func testFetchResolvesLiveWireShapeSoChainSurfacesAreAlive() async throws {
        let mock = MockNetworkSession()
        let app = AppState(session: mock)
        app.player.serverClock = .synchronized
        let now = Int(Date().timeIntervalSince1970)
        try mock.setSuccessResponse(json: [
            "name": "The Masters",
            "ID": 11_559,
            "respect": 5_056_869,
            "chain": [
                "current": 1, "max": 10, "timeout": 146, "modifier": 1, "cooldown": 0,
                "start": now - 154, "end": now + 146,
            ],
        ])

        let payload = try await TornAPIClient.loadJSON(from: URL(string: "https://api.torn.com/faction/?selections=basic,chain")!, session: mock, decode: FactionStore.decodeBasic)
        guard case .success(let data, _) = payload else { return XCTFail("expected a decoded faction payload") }
        app.faction.basic = (data.resolvingChainExpiry(fetchedAt: Date(), clock: app.player.serverClock))

        let chain = try XCTUnwrap(app.liveChain)
        XCTAssertTrue(chain.isActive)
        let remaining = chain.timeoutRemaining(at: app.serverNow)
        XCTAssertGreaterThan(remaining, 140, "a 146 s chain must not read as expired")
        XCTAssertLessThanOrEqual(remaining, 146)
        XCTAssertEqual(app.makeNextActionSnapshot().chainTimeoutAt, now + 146,
                       "Next Action sees the absolute expiry, not 146 seconds after 1970")
    }

    func testLiveChainIsAvailableEvenWhenUserLastUpdatedIsNil() async throws {
        let mock = MockNetworkSession()
        let app = AppState(session: mock)
        app.player.serverClock = .synchronized
        let now = Int(Date().timeIntervalSince1970)
        try mock.setSuccessResponse(json: [
            "name": "The Masters",
            "ID": 11_559,
            "respect": 5_056_869,
            "chain": [
                "current": 5, "max": 10, "timeout": 120, "cooldown": 0,
                "start": now - 180, "end": now + 120,
            ],
        ])

        let payload = try await TornAPIClient.loadJSON(from: URL(string: "https://api.torn.com/faction/?selections=basic,chain")!, session: mock, decode: FactionStore.decodeBasic)
        guard case .success(let data, _) = payload else { return XCTFail("expected a decoded faction payload") }
        app.faction.basic = (data.resolvingChainExpiry(fetchedAt: Date(), clock: app.player.serverClock))

        XCTAssertNil(app.player.lastUpdated, "User poll has not run yet, lastUpdated must be nil")
        let chain = try XCTUnwrap(app.liveChain)
        XCTAssertTrue(chain.isActive)
        XCTAssertEqual(chain.current, 5)
    }

    func testFetchDataResolvesSameChainExpiryWhetherFactionBasicFinishesBeforeOrAfterUserFast() async throws {
        let localNow = Date(timeIntervalSince1970: 1_700_000_000)
        let serverOffsetSeconds = 90
        let serverTime = Int(localNow.timeIntervalSince1970) + serverOffsetSeconds
        let relativeTimeout = 200
        let expectedExpiry = serverTime + relativeTimeout

        func runPoll(factionBeforeUser: Bool) async throws -> Int {
            let session = OrderedUserAndFactionSession(
                factionBeforeUser: factionBeforeUser,
                serverTime: serverTime,
                relativeChainTimeout: relativeTimeout
            )
            let app = AppState(
                session: session,
                connectivity: ControllableConnectivity(connected: true),
                defaults: .createMockDefaults(),
                time: MutableTimeSource(localNow)
            )
            defer { app.stopPolling() }
            app.apiKey = "clock-order-\(UUID().uuidString)"
            app.requester.testKeyInfo = TornKeyInfo.testFixture(factionID: 100)

            XCTAssertTrue(app.fetchData())
            let done = await eventually(timeout: 3) {
                app.player.data != nil && app.faction.basic != nil
            }
            XCTAssertTrue(done)
            return try XCTUnwrap(app.faction.basic?.chain.timeout)
        }

        let expiryFactionFirst = try await runPoll(factionBeforeUser: true)
        let expiryUserFirst = try await runPoll(factionBeforeUser: false)

        XCTAssertEqual(expiryFactionFirst, expectedExpiry, "faction.basic finishing before user.fast must still use user.fast's serverClock")
        XCTAssertEqual(expiryUserFirst, expectedExpiry, "faction.basic finishing after user.fast must use user.fast's serverClock")
        XCTAssertEqual(expiryFactionFirst, expiryUserFirst)
    }
}

private final class OrderedUserAndFactionSession: NetworkSession, @unchecked Sendable {
    private let factionBeforeUser: Bool
    private let serverTime: Int
    private let relativeChainTimeout: Int

    init(factionBeforeUser: Bool, serverTime: Int, relativeChainTimeout: Int) {
        self.factionBeforeUser = factionBeforeUser
        self.serverTime = serverTime
        self.relativeChainTimeout = relativeChainTimeout
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url ?? URL(string: "https://api.torn.com")!
        let isUserFast = url.path == "/user" && (url.query ?? "").contains("bars")
        if factionBeforeUser && isUserFast {
            try await Task.sleep(for: .milliseconds(80))
        } else if !factionBeforeUser && url.path == "/faction" {
            try await Task.sleep(for: .milliseconds(80))
        }

        let body: Data
        if isUserFast {
            var userJSON = TornAPIFixtures.validFullResponse()
            userJSON["server_time"] = serverTime
            body = try TornAPIFixtures.toData(userJSON)
        } else if url.path == "/faction" {
            body = try TornAPIFixtures.toData([
                "name": "Clock Test Faction",
                "ID": 100,
                "respect": 5_000,
                "chain": [
                    "current": 12,
                    "max": 100,
                    "timeout": relativeChainTimeout,
                    "cooldown": 0,
                ],
            ])
        } else {
            body = Data("{}".utf8)
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (body, response)
    }
}
