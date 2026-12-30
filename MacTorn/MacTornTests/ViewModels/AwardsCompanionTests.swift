import XCTest
@testable import MacTorn

@MainActor
final class AwardsCompanionTests: XCTestCase {
    private final class MutableKeyStore: APIKeyStoring, @unchecked Sendable {
        var key: String
        init(_ key: String = "account-alpha-key") { self.key = key }
        func get() -> String? { key }
        @discardableResult func set(_ value: String) -> Bool { key = value; return true }
    }

    private final class PathRoutingSession: NetworkSession, @unchecked Sendable {
        private let lock = NSLock()
        private var responses: [String: Data]
        private var requested: [URL] = []

        init(responses: [String: Data]) {
            self.responses = responses
        }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            let url = request.url ?? URL(string: "https://api.torn.com")!
            let payload: Data = lock.withLock {
                requested.append(url)
                return responses[url.path] ?? Data("{}".utf8)
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (payload, response)
        }

        func requestCount(for path: String) -> Int {
            lock.withLock { requested.filter { $0.path == path }.count }
        }

        var allURLs: [URL] {
            lock.withLock { requested }
        }
    }

    private func sampleResponses() -> [String: Data] {
        [
            "/v2/torn/honors": Data(#"{"honors":[{"id":1,"name":"First Crime","description":"Commit 10 crimes","type":"Crimes","circulation":100000},{"id":2,"name":"Smooth Criminal","description":"Commit 5,000 crimes","type":"Crimes","circulation":14000},{"id":3,"name":"Frequent Flyer","description":"Travel 50 times","type":"Travel","circulation":18000}]}"#.utf8),
            "/v2/torn/medals": Data(#"{"medals":[{"id":10,"name":"Rookie","description":"Commit 5 crimes","type":"Crimes","circulation":100000},{"id":11,"name":"Hardcore","description":"Commit 1,000 crimes","type":"Crimes","circulation":25000}]}"#.utf8),
            "/v2/user/honors": Data(#"{"honors":[{"id":1,"timestamp":1700000000}]}"#.utf8),
            "/v2/user/medals": Data(#"{"medals":[{"id":10,"timestamp":1700000000}]}"#.utf8),
            "/v2/user/merits": Data(#"{"merits":{"available":4,"used":120,"reset_price":250}}"#.utf8),
            "/v2/user/personalstats": Data(#"{"personalstats":{"crimes":{"total":4820},"travel":{"total":48}}}"#.utf8),
        ]
    }

    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacTornAwardsTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func makeApp(
        session: NetworkSession,
        defaults: UserDefaults = .createMockDefaults(),
        time: TimeSource = MutableTimeSource(),
        keyStore: APIKeyStoring = MutableKeyStore()
    ) -> AppState {
        let dir = makeTempDir()
        return AppState(
            session: session,
            connectivity: ControllableConnectivity(),
            defaults: defaults,
            time: time,
            accountSession: AccountSessionStore(defaults: defaults, credentialStore: keyStore, hydrateSynchronously: true),
            itemCatalogCacheURL: dir.appendingPathComponent("item-catalog-cache.json")
        )
    }

    private func waitForAwards(_ app: AppState) async {
        if let task = app.companion.featureTasks[.awards] {
            await task.value
        }
    }

    func testEnablingAwardsFetchesCatalogsAndUserSelectionsWith900sThrottle() async {
        let session = PathRoutingSession(responses: sampleResponses())
        let time = MutableTimeSource()
        let app = makeApp(session: session, time: time)

        app.companion.setEnabled(.awards, true)
        app.companion.start()
        await waitForAwards(app)

        XCTAssertEqual(session.requestCount(for: "/v2/torn/honors"), 1)
        XCTAssertEqual(session.requestCount(for: "/v2/torn/medals"), 1)
        XCTAssertEqual(session.requestCount(for: "/v2/user/honors"), 1)
        XCTAssertEqual(session.requestCount(for: "/v2/user/medals"), 1)
        XCTAssertEqual(session.requestCount(for: "/v2/user/merits"), 1)
        XCTAssertEqual(session.requestCount(for: "/v2/user/personalstats"), 1)

        // All requests go exclusively to api.torn.com (zero third-party hosts).
        XCTAssertTrue(session.allURLs.allSatisfy { $0.host == "api.torn.com" })

        let summary = app.companion.awardsSummary
        XCTAssertEqual(summary?.achievedHonors, 1)
        XCTAssertEqual(summary?.totalHonors, 3)
        XCTAssertEqual(summary?.achievedMedals, 1)
        XCTAssertEqual(summary?.totalMedals, 2)
        XCTAssertEqual(summary?.unspentMerits, 4)

        // Calling start() before 900s elapses must not re-fetch any user or catalog endpoint.
        time.advance(600)
        app.companion.start()
        await waitForAwards(app)
        XCTAssertEqual(session.requestCount(for: "/v2/user/honors"), 1)
        XCTAssertEqual(session.requestCount(for: "/v2/user/personalstats"), 1)
        XCTAssertEqual(session.requestCount(for: "/v2/torn/honors"), 1)

        // Advancing past 900s re-fetches user endpoints while keeping the 7-day catalog cache.
        time.advance(301)
        app.companion.start()
        await waitForAwards(app)
        XCTAssertEqual(session.requestCount(for: "/v2/user/honors"), 2)
        XCTAssertEqual(session.requestCount(for: "/v2/user/personalstats"), 2)
        XCTAssertEqual(session.requestCount(for: "/v2/torn/honors"), 1)
        XCTAssertEqual(session.requestCount(for: "/v2/torn/medals"), 1)
    }

    func testPinningPersistsPerAccountAndClearsAcrossAccountSwitch() async {
        let defaults = UserDefaults.createMockDefaults()
        let keyStore = MutableKeyStore("account-alpha-key")
        let session = PathRoutingSession(responses: sampleResponses())
        let app = makeApp(session: session, defaults: defaults, keyStore: keyStore)

        app.companion.setEnabled(.awards, true)
        app.companion.start()
        await waitForAwards(app)

        let smoothCriminal = AwardID(kind: .honor, numericID: 2)
        let frequentFlyer = AwardID(kind: .honor, numericID: 3)
        XCTAssertTrue(app.companion.togglePinnedAward(smoothCriminal))
        XCTAssertTrue(app.companion.togglePinnedAward(frequentFlyer))
        XCTAssertEqual(app.companion.pinnedAwardIDs, [smoothCriminal, frequentFlyer])
        XCTAssertEqual(app.companion.awardsSummary?.pinned.map(\.awardID), [smoothCriminal, frequentFlyer])

        // Enforce 5-pin cap.
        for extraID in 100...102 {
            XCTAssertTrue(app.companion.togglePinnedAward(AwardID(kind: .honor, numericID: extraID)))
        }
        XCTAssertEqual(app.companion.pinnedAwardIDs.count, CompanionStore.maxPinnedAwards)
        XCTAssertFalse(app.companion.togglePinnedAward(AwardID(kind: .honor, numericID: 999)))

        // Recreating the store for the same account restores persisted pins.
        let restartedApp = makeApp(session: session, defaults: defaults, keyStore: MutableKeyStore("account-alpha-key"))
        XCTAssertEqual(restartedApp.companion.pinnedAwardIDs.prefix(2), [smoothCriminal, frequentFlyer])

        // Switching to another account clears cached award progress and pins from account alpha.
        let updated = await app.accountSession.updateAPIKey("account-beta-key")
        XCTAssertTrue(updated)
        app.companion.resetForAccountChange()
        XCTAssertNil(app.companion.awardsSummary)
        XCTAssertTrue(app.companion.pinnedAwardIDs.isEmpty)
        XCTAssertTrue(app.companion.userHonors.isEmpty)
        XCTAssertNil(app.companion.userMerits)
    }

    func testCustomKeyMissingPersonalStatsAndMeritsDegradesGracefullyWithModuleIssues() async {
        let session = PathRoutingSession(responses: sampleResponses())
        let app = makeApp(session: session)
        app.requester.testKeyInfo = TornKeyInfo(
            access: .init(level: 2, type: "Custom", faction: false),
            user: .init(id: 42, factionId: nil),
            selections: .init(
                user: ["honors", "medals"],
                faction: [],
                market: [],
                property: [],
                torn: ["honors", "medals"],
                racing: [],
                forum: [],
                key: ["info"],
                company: []
            )
        )

        app.companion.setEnabled(.awards, true)
        app.companion.start()
        await waitForAwards(app)

        // Denied endpoints are never sent over the network, and record user-facing errors for ModuleIssues.
        XCTAssertEqual(session.requestCount(for: "/v2/user/merits"), 0)
        XCTAssertEqual(session.requestCount(for: "/v2/user/personalstats"), 0)
        XCTAssertNotNil(app.companion.errors["user.merits"])
        XCTAssertNotNil(app.companion.errors["user.personalstats"])

        // Granted endpoints still populate achieved honors & medals without blocking.
        XCTAssertEqual(session.requestCount(for: "/v2/user/honors"), 1)
        XCTAssertEqual(session.requestCount(for: "/v2/user/medals"), 1)
        XCTAssertEqual(app.companion.awardsSummary?.achievedHonors, 1)
        XCTAssertEqual(app.companion.awardsSummary?.achievedMedals, 1)
        XCTAssertNil(app.companion.awardsSummary?.unspentMerits)
        XCTAssertEqual(app.companion.awardsSummary?.hasPersonalStats, false)
    }
}
