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
        private var statusCodes: [String: Int]
        private var handler: (@Sendable (URL) -> (Data, Int)?)?
        private var requested: [URL] = []

        init(
            responses: [String: Data],
            statusCodes: [String: Int] = [:],
            handler: (@Sendable (URL) -> (Data, Int)?)? = nil
        ) {
            self.responses = responses
            self.statusCodes = statusCodes
            self.handler = handler
        }

        func setResponse(_ data: Data, statusCode: Int = 200, for path: String) {
            lock.withLock {
                responses[path] = data
                statusCodes[path] = statusCode
            }
        }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            let url = request.url ?? URL(string: "https://api.torn.com")!
            let (payload, status): (Data, Int) = lock.withLock {
                requested.append(url)
                if let handled = handler?(url) {
                    return handled
                }
                return (responses[url.path] ?? Data("{}".utf8), statusCodes[url.path] ?? 200)
            }
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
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
            "/v2/torn/honors": Data(#"{"honors":[{"id":1,"name":"First Crime","description":"Commit 10 crimes","type":{"id":12,"title":"crimes"},"circulation":100000},{"id":2,"name":"Smooth Criminal","description":"Commit 5,000 crimes","type":{"id":12,"title":"crimes"},"circulation":14000},{"id":3,"name":"Frequent Flyer","description":"Travel 50 times","type":{"id":5,"title":"travel"},"circulation":18000}]}"#.utf8),
            "/v2/torn/medals": Data(#"{"medals":[{"id":10,"name":"Rookie","description":"Commit 5 crimes","type":{"id":"CRM","title":"crime"},"circulation":100000},{"id":11,"name":"Hardcore","description":"Commit 1,000 crimes","type":{"id":"CRM","title":"crime"},"circulation":25000}]}"#.utf8),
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
        XCTAssertNil(app.companion.userHonors)
        XCTAssertNil(app.companion.userMedals)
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

    func testHonorsCatalogPaginatesAcrossOffsetsAndCachesCompleteCatalog() async {
        let totalHonors = 205
        let session = PathRoutingSession(responses: sampleResponses()) { url in
            guard url.path == "/v2/torn/honors" else { return nil }
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let limit = Int(items.first { $0.name == "limit" }?.value ?? "20") ?? 20
            let offset = Int(items.first { $0.name == "offset" }?.value ?? "0") ?? 0
            let upper = min(totalHonors, offset + limit)
            let rows: [String] = (offset..<upper).map { idx in
                let id = idx + 1
                return #"{"id":\#(id),"name":"Honor \#(id)","description":"Commit \#(id * 10) crimes","type":{"id":12,"title":"crimes"},"circulation":1000}"#
            }
            return (Data(#"{"honors":[\#(rows.joined(separator: ","))]}"#.utf8), 200)
        }
        let app = makeApp(session: session)

        let fetched = await app.referenceCatalog.fetchHonorsCatalog()
        XCTAssertTrue(fetched)
        XCTAssertEqual(app.referenceCatalog.honorsCatalog.count, totalHonors)
        XCTAssertEqual(session.requestCount(for: "/v2/torn/honors"), 3)
        XCTAssertNotNil(app.referenceCatalog.honorsCatalogFetchedAt)
    }

    func testHonorsCatalogMidPaginationFailureDoesNotCachePartialCatalog() async {
        let session = PathRoutingSession(responses: sampleResponses()) { url in
            guard url.path == "/v2/torn/honors" else { return nil }
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let offset = Int(items.first { $0.name == "offset" }?.value ?? "0") ?? 0
            if offset == 0 {
                let rows = (1...100).map { id in
                    #"{"id":\#(id),"name":"Honor \#(id)","description":"Commit \#(id * 10) crimes","type":{"id":12,"title":"crimes"},"circulation":1000}"#
                }
                return (Data(#"{"honors":[\#(rows.joined(separator: ","))]}"#.utf8), 200)
            }
            return (Data("Server Error".utf8), 500)
        }
        let app = makeApp(session: session)

        let fetched = await app.referenceCatalog.fetchHonorsCatalog()
        XCTAssertFalse(fetched)
        XCTAssertTrue(app.referenceCatalog.honorsCatalog.isEmpty)
        XCTAssertNil(app.referenceCatalog.honorsCatalogFetchedAt)
    }

    func testMalformedOrDeniedUserHonorsDoesNotShowAllHonorsAsUnearned() async {
        var responses = sampleResponses()
        responses["/v2/user/honors"] = Data(#"{"unexpected":true}"#.utf8)
        let session = PathRoutingSession(responses: responses)
        let app = makeApp(session: session)

        app.companion.setEnabled(.awards, true)
        app.companion.start()
        await waitForAwards(app)

        XCTAssertNil(app.companion.userHonors)
        XCTAssertNotNil(app.companion.errors["user.honors"])
        XCTAssertNil(app.companion.awardsSummary?.achievedHonors)
        // Honors must NOT appear as unearned when user/honors failed to decode.
        XCTAssertTrue(app.companion.awardsSummary?.upcoming.filter { $0.awardID.kind == .honor }.isEmpty ?? false)
        // Medals still succeeded and remain available.
        XCTAssertEqual(app.companion.awardsSummary?.achievedMedals, 1)
    }

    func testAuthoritativeCategoryDetailsPopulateProgressWithoutPersonalStats() async {
        let session = PathRoutingSession(responses: sampleResponses()) { url in
            let cat = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "cat" }?.value
            if url.path == "/v2/user/honors", cat == "crimes" {
                let payload = #"{"honors":[{"id":2,"name":"Smooth Criminal","description":"Commit 5,000 crimes","is_unlocked":false,"is_tracked":true,"timestamp":null,"progress":{"current":4950,"target":5000}}]}"#
                return (Data(payload.utf8), 200)
            }
            if url.path == "/v2/user/medals", cat == "crimes" {
                let payload = #"{"medals":[{"id":11,"name":"Hardcore","description":"Commit 1,000 crimes","is_unlocked":false,"timestamp":null,"progress":{"current":990,"target":1000}}]}"#
                return (Data(payload.utf8), 200)
            }
            return nil
        }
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
        await app.companion.refreshAwardCategoryDetails(for: .crimes)

        let summary = app.companion.awardsSummary
        XCTAssertEqual(summary?.hasPersonalStats, false)
        XCTAssertEqual(summary?.hasAuthoritativeProgress, true)
        let smooth = summary?.upcoming.first { $0.awardID == AwardID(kind: .honor, numericID: 2) }
        XCTAssertEqual(smooth?.current, 4950)
        XCTAssertEqual(smooth?.target, 5000)
        let hardcore = summary?.upcoming.first { $0.awardID == AwardID(kind: .medal, numericID: 11) }
        XCTAssertEqual(hardcore?.current, 990)
        XCTAssertEqual(hardcore?.target, 1000)
    }

    func testFiveCompletedPinnedGoalsArePrunedOnAuthoritativeRefreshAllowingNewPins() async {
        let time = MutableTimeSource()
        var responses = sampleResponses()
        responses["/v2/torn/honors"] = Data(#"{"honors":[{"id":1,"name":"H1","description":"Commit 10 crimes","type":{"id":12,"title":"crimes"}},{"id":2,"name":"H2","description":"Commit 20 crimes","type":{"id":12,"title":"crimes"}},{"id":3,"name":"H3","description":"Commit 30 crimes","type":{"id":12,"title":"crimes"}},{"id":4,"name":"H4","description":"Commit 40 crimes","type":{"id":12,"title":"crimes"}},{"id":5,"name":"H5","description":"Commit 50 crimes","type":{"id":12,"title":"crimes"}},{"id":6,"name":"H6","description":"Commit 5000 crimes","type":{"id":12,"title":"crimes"}}]}"#.utf8)
        responses["/v2/user/honors"] = Data(#"{"honors":[]}"#.utf8)
        let session = PathRoutingSession(responses: responses)
        let app = makeApp(session: session, time: time)

        app.companion.setEnabled(.awards, true)
        app.companion.start()
        await waitForAwards(app)

        for id in 1...5 {
            XCTAssertTrue(app.companion.togglePinnedAward(AwardID(kind: .honor, numericID: id)))
        }
        XCTAssertEqual(app.companion.pinnedAwardIDs.count, CompanionStore.maxPinnedAwards)
        XCTAssertFalse(app.companion.togglePinnedAward(AwardID(kind: .honor, numericID: 6)))

        // All 5 pinned honors are now confirmed earned on the next refresh.
        session.setResponse(
            Data(#"{"honors":[{"id":1,"timestamp":1},{"id":2,"timestamp":2},{"id":3,"timestamp":3},{"id":4,"timestamp":4},{"id":5,"timestamp":5}]}"#.utf8),
            for: "/v2/user/honors"
        )
        time.advance(901)
        app.companion.start()
        await waitForAwards(app)

        // Confirmed earned pins are pruned so the user is never deadlocked at 5 pins.
        XCTAssertTrue(app.companion.pinnedAwardIDs.isEmpty)
        XCTAssertTrue(app.companion.togglePinnedAward(AwardID(kind: .honor, numericID: 6)))
        XCTAssertEqual(app.companion.pinnedAwardIDs, [AwardID(kind: .honor, numericID: 6)])
    }

    func testMissingCatalogPreservesPinsAsUnavailableAndAllowsUnpinRecovery() async {
        let session = PathRoutingSession(
            responses: sampleResponses(),
            statusCodes: [
                "/v2/torn/honors": 500,
                "/v2/torn/medals": 500,
                "/v2/user/honors": 500,
                "/v2/user/medals": 500,
            ]
        )
        let app = makeApp(session: session)
        app.companion.setEnabled(.awards, true)

        // Pin 5 awards before the catalog is available.
        for id in 1...5 {
            XCTAssertTrue(app.companion.togglePinnedAward(AwardID(kind: .honor, numericID: id)))
        }
        app.companion.start()
        await waitForAwards(app)

        // Failed catalog/user reads must NOT prune pins, and all 5 remain visible for unpinning.
        XCTAssertEqual(app.companion.pinnedAwardIDs.count, 5)
        XCTAssertEqual(app.companion.awardsSummary?.pinned.count, 5)
        XCTAssertTrue(app.companion.awardsSummary?.pinned.allSatisfy {
            if case .unavailable = $0.state { return true }
            return false
        } ?? false)

        // Unpinning one frees a slot immediately for recovery.
        XCTAssertTrue(app.companion.togglePinnedAward(AwardID(kind: .honor, numericID: 1)))
        XCTAssertEqual(app.companion.pinnedAwardIDs.count, 4)
        XCTAssertTrue(app.companion.togglePinnedAward(AwardID(kind: .honor, numericID: 99)))
        XCTAssertEqual(app.companion.pinnedAwardIDs.count, 5)
    }
}
