import XCTest
@testable import MacTorn

@MainActor
final class PollerConcurrencyTests: XCTestCase {
    private func makeApp(
        _ session: NetworkSession,
        time: TimeSource = MutableTimeSource()
    ) -> AppState {
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(connected: true),
            defaults: .createMockDefaults(),
            time: time
        )
        app.apiKey = "valid_key"
        return app
    }

    private func waitForCompanion(_ app: AppState) async {
        let tasks = Array(app.companion.featureTasks.values)
        for task in tasks {
            await task.value
        }
    }

    // MARK: - Faction v2 (`fetchFactionV2Data`)

    func testFactionV2FetchesRankedWarsAndNewsConcurrentlyInSingleRTTWave() async throws {
        let warsData = try TornAPIFixtures.toData(TornAPIFixtures.rankedWarsResponse())
        let newsData = try TornAPIFixtures.toData(TornAPIFixtures.factionNewsResponse)
        let session = PollerConcurrencySession(
            delay: .milliseconds(120),
            payloads: [
                "/v2/faction/rankedwars": warsData,
                "/v2/faction/news": newsData,
            ]
        )
        let app = makeApp(session)

        let start = ContinuousClock.now
        await app.fetchFactionV2Data()
        let elapsed = start.duration(to: .now)

        let maxInFlight = await session.maxInFlight
        let overlapped = await session.hasOverlap("/v2/faction/rankedwars", "/v2/faction/news")
        let requestedPaths = await session.requestedPaths

        XCTAssertEqual(Set(requestedPaths), ["/v2/faction/rankedwars", "/v2/faction/news"])
        XCTAssertEqual(requestedPaths.count, 2)
        XCTAssertEqual(maxInFlight, 2, "faction.rankedwars and faction.news must run concurrently")
        XCTAssertTrue(overlapped, "faction.rankedwars and faction.news must overlap in flight")
        XCTAssertLessThan(
            elapsed,
            .milliseconds(210),
            "parallel faction v2 fetch should complete in ~1x RTT rather than 2x RTT (elapsed: \(elapsed))"
        )
        XCTAssertEqual(app.faction.wars.count, 2)
        XCTAssertEqual(app.faction.news.count, 2)
    }

    func testFactionV2SkipsNonDueEndpoint() async throws {
        let clock = MutableTimeSource()
        let warsData = try TornAPIFixtures.toData(TornAPIFixtures.rankedWarsResponse())
        let newsData = try TornAPIFixtures.toData(TornAPIFixtures.factionNewsResponse)
        let session = PollerConcurrencySession(
            delay: .zero,
            payloads: [
                "/v2/faction/rankedwars": warsData,
                "/v2/faction/news": newsData,
            ]
        )
        let app = makeApp(session, time: clock)

        await app.fetchFactionV2Data()
        await session.resetMetrics()

        clock.advance(100)
        app.requester.makeDue(["faction.news"])
        await app.fetchFactionV2Data()

        let requestedPaths = await session.requestedPaths
        XCTAssertEqual(requestedPaths, ["/v2/faction/news"])
    }

    // MARK: - Forum Watch (`fetchForumUpdates`)

    func testForumUpdatesOverlapsCategoryListingWithWatchedThreadsInSingleRTTWave() async throws {
        let threadData = try TornAPIFixtures.toData(TornAPIFixtures.forumThreadSuccess)
        let categoryData = Data(#"{"threads":[{"id":900,"title":"Raid tonight"}]}"#.utf8)
        let session = PollerConcurrencySession(
            delay: .milliseconds(120),
            payloads: [
                "/v2/forum/101/thread": threadData,
                "/v2/forum/102/thread": threadData,
                "/v2/forum/103/thread": threadData,
                "/v2/forum/4/threads": categoryData,
            ]
        )
        let app = makeApp(session)
        app.forumWatch.threads = [
            WatchedThread(id: 101, title: "Thread 101", lastKnownPostCount: 1),
            WatchedThread(id: 102, title: "Thread 102", lastKnownPostCount: 1),
            WatchedThread(id: 103, title: "Thread 103", lastKnownPostCount: 1),
        ]
        app.forumWatch.config.factionForumAutoMonitor = true
        app.forumWatch.config.factionForumCategoryId = 4

        let start = ContinuousClock.now
        app.refreshForumWatch()
        let finished = await eventually(timeout: 3) { app.lastForumFetchAt != nil }
        let elapsed = start.duration(to: .now)
        XCTAssertTrue(finished, "forum refresh should complete")

        let maxInFlight = await session.maxInFlight
        let requestedPaths = await session.requestedPaths
        let categoryOverlapped = await session.hasOverlap(
            "/v2/forum/4/threads",
            withAnyOf: ["/v2/forum/101/thread", "/v2/forum/102/thread", "/v2/forum/103/thread"]
        )

        XCTAssertEqual(
            Set(requestedPaths),
            ["/v2/forum/101/thread", "/v2/forum/102/thread", "/v2/forum/103/thread", "/v2/forum/4/threads"]
        )
        XCTAssertEqual(requestedPaths.count, 4)
        XCTAssertEqual(maxInFlight, 4, "3 watched threads + 1 category listing should all overlap within limit 4")
        XCTAssertTrue(categoryOverlapped, "forum.threads must overlap with watched forum.thread calls")
        XCTAssertLessThan(
            elapsed,
            .milliseconds(210),
            "forum poll with 3 threads + category should complete in ~1x RTT (elapsed: \(elapsed))"
        )
        XCTAssertEqual(app.forumWatch.config.seededCategoryId, 4)
    }

    func testForumUpdatesCapsConcurrencyAtDefaultLimitOfFour() async throws {
        let threadData = try TornAPIFixtures.toData(TornAPIFixtures.forumThreadSuccess)
        let categoryData = Data(#"{"threads":[{"id":901,"title":"Recruitment"}]}"#.utf8)
        let session = PollerConcurrencySession(
            delay: .milliseconds(60),
            payloads: [
                "/v2/forum/101/thread": threadData,
                "/v2/forum/102/thread": threadData,
                "/v2/forum/103/thread": threadData,
                "/v2/forum/104/thread": threadData,
                "/v2/forum/105/thread": threadData,
                "/v2/forum/4/threads": categoryData,
            ]
        )
        let app = makeApp(session)
        app.forumWatch.threads = (101...105).map {
            WatchedThread(id: $0, title: "Thread \($0)", lastKnownPostCount: 1)
        }
        app.forumWatch.config.factionForumAutoMonitor = true
        app.forumWatch.config.factionForumCategoryId = 4

        app.refreshForumWatch()
        let finished = await eventually(timeout: 3) { app.lastForumFetchAt != nil }
        XCTAssertTrue(finished)

        let maxInFlight = await session.maxInFlight
        let requestedPaths = await session.requestedPaths
        XCTAssertEqual(requestedPaths.count, 6)
        XCTAssertGreaterThan(maxInFlight, 1, "forum updates must run concurrently")
        XCTAssertLessThanOrEqual(
            maxInFlight,
            ConcurrencyLimiter.defaultLimit,
            "forum updates must never exceed ConcurrencyLimiter.defaultLimit"
        )
    }

    // MARK: - Companion Elimination (`refreshCompetitionStatusAndElimination`)

    private let eliminationCompetitionData = Data(
        #"{"competition":{"name":"Elimination","score":5,"attacks":2,"team":"Red","team_id":4}}"#.utf8
    )
    private let halloweenCompetitionData = Data(
        #"{"competition":{"name":"Halloween","treats_collected":12,"basket":{"id":3,"name":"Pumpkin"}}}"#.utf8
    )
    private let eliminationTeamsData = Data(
        #"{"elimination":[{"id":5,"name":"Blue","participants_left":18,"position":2,"score":6,"lives":9,"eliminated":false,"attacking_summary":[]},{"id":4,"name":"Red","participants_left":23,"position":1,"score":8,"lives":10,"eliminated":false,"attacking_summary":[]}]}"#.utf8
    )
    private let code33Data = Data(
        #"{"error":{"code":33,"error":"No competition available"}}"#.utf8
    )
    private let emptyCalendarData = Data(#"{"calendar":{"competitions":[],"events":[]}}"#.utf8)
    private let userCalendarData = Data(#"{"calendar":{"start_time":"10:30 TCT"}}"#.utf8)

    func testCachedEliminationFetchesCompetitionAndTeamsConcurrentlyInSingleRTTWave() async {
        let clock = MutableTimeSource()
        let session = PollerConcurrencySession(
            delay: .zero,
            payloads: [
                "/v2/user/competition": eliminationCompetitionData,
                "/v2/torn/elimination": eliminationTeamsData,
                "/v2/torn/calendar": emptyCalendarData,
                "/v2/user/calendar": userCalendarData,
            ]
        )
        let app = makeApp(session, time: clock)
        app.companion.setEnabled(.competition, true)

        // Warm-up tick discovers Elimination and fetches 6-hour calendars.
        app.companion.start()
        await waitForCompanion(app)
        XCTAssertEqual(app.companion.competition?.isElimination, true)
        XCTAssertEqual(app.companion.teams.map(\.position), [1, 2])

        // Advance 61s so only user.competition and torn.elimination are due.
        clock.advance(61)
        await session.setDelay(.milliseconds(120))
        await session.resetMetrics()

        let start = ContinuousClock.now
        app.companion.start()
        await waitForCompanion(app)
        let elapsed = start.duration(to: .now)

        let maxInFlight = await session.maxInFlight
        let overlapped = await session.hasOverlap("/v2/user/competition", "/v2/torn/elimination")
        let requestedPaths = await session.requestedPaths

        XCTAssertEqual(Set(requestedPaths), ["/v2/user/competition", "/v2/torn/elimination"])
        XCTAssertEqual(requestedPaths.count, 2)
        XCTAssertEqual(maxInFlight, 2, "cached Elimination must fetch user.competition and torn.elimination concurrently")
        XCTAssertTrue(overlapped, "user.competition and torn.elimination must overlap in flight")
        XCTAssertLessThan(
            elapsed,
            .milliseconds(210),
            "cached Elimination tick should complete in ~1x RTT rather than 2x RTT (elapsed: \(elapsed))"
        )
        XCTAssertEqual(app.companion.competition?.isElimination, true)
        XCTAssertEqual(app.companion.teams.map(\.position), [1, 2])
        app.companion.reset()
    }

    func testCachedEliminationClearsTeamsWhenCompetitionEndsDuringConcurrentPoll() async throws {
        let clock = MutableTimeSource()
        let session = PollerConcurrencySession(
            delay: .milliseconds(80),
            payloads: [
                "/v2/user/competition": halloweenCompetitionData,
                "/v2/torn/elimination": eliminationTeamsData,
                "/v2/torn/calendar": emptyCalendarData,
                "/v2/user/calendar": userCalendarData,
            ]
        )
        let app = makeApp(session, time: clock)
        app.companion.competition = try JSONDecoder().decode(
            CompetitionResponse.self,
            from: eliminationCompetitionData
        ).competition
        app.companion.teams = try JSONDecoder().decode(
            EliminationResponse.self,
            from: eliminationTeamsData
        ).elimination
        app.companion.setEnabled(.competition, true)

        app.companion.start()
        await waitForCompanion(app)

        let overlapped = await session.hasOverlap("/v2/user/competition", "/v2/torn/elimination")
        XCTAssertTrue(overlapped, "cached Elimination should issue both endpoints concurrently")
        XCTAssertEqual(app.companion.competition?.name, "Halloween")
        XCTAssertEqual(app.companion.competition?.isElimination, false)
        XCTAssertTrue(app.companion.teams.isEmpty, "stale elimination teams must be cleared when Elimination ends")
        app.companion.reset()
    }

    func testCachedEliminationClearsStateWhenEitherConcurrentEndpointReturnsCode33() async throws {
        // Case 1: user.competition returns code 33 while torn.elimination still returns teams.
        do {
            let session = PollerConcurrencySession(
                delay: .milliseconds(60),
                payloads: [
                    "/v2/user/competition": code33Data,
                    "/v2/torn/elimination": eliminationTeamsData,
                    "/v2/torn/calendar": emptyCalendarData,
                    "/v2/user/calendar": userCalendarData,
                ]
            )
            let app = makeApp(session)
            app.companion.competition = try JSONDecoder().decode(
                CompetitionResponse.self,
                from: eliminationCompetitionData
            ).competition
            app.companion.teams = try JSONDecoder().decode(
                EliminationResponse.self,
                from: eliminationTeamsData
            ).elimination
            app.companion.setEnabled(.competition, true)

            app.companion.start()
            await waitForCompanion(app)

            XCTAssertNil(app.companion.competition)
            XCTAssertTrue(app.companion.teams.isEmpty)
            app.companion.reset()
        }

        // Case 2: user.competition returns Elimination while torn.elimination returns code 33.
        do {
            let session = PollerConcurrencySession(
                delay: .milliseconds(60),
                payloads: [
                    "/v2/user/competition": eliminationCompetitionData,
                    "/v2/torn/elimination": code33Data,
                    "/v2/torn/calendar": emptyCalendarData,
                    "/v2/user/calendar": userCalendarData,
                ]
            )
            let app = makeApp(session)
            app.companion.competition = try JSONDecoder().decode(
                CompetitionResponse.self,
                from: eliminationCompetitionData
            ).competition
            app.companion.teams = try JSONDecoder().decode(
                EliminationResponse.self,
                from: eliminationTeamsData
            ).elimination
            app.companion.setEnabled(.competition, true)

            app.companion.start()
            await waitForCompanion(app)

            XCTAssertNil(app.companion.competition)
            XCTAssertTrue(app.companion.teams.isEmpty)
            app.companion.reset()
        }
    }

    func testUncachedCompetitionNeverCallsEliminationSpeculatively() async {
        // Non-elimination response with no cached Elimination never requests torn.elimination.
        do {
            let session = PollerConcurrencySession(
                delay: .milliseconds(40),
                payloads: [
                    "/v2/user/competition": halloweenCompetitionData,
                    "/v2/torn/elimination": eliminationTeamsData,
                    "/v2/torn/calendar": emptyCalendarData,
                    "/v2/user/calendar": userCalendarData,
                ]
            )
            let app = makeApp(session)
            app.companion.setEnabled(.competition, true)

            app.companion.start()
            await waitForCompanion(app)

            let paths = await session.requestedPaths
            XCTAssertFalse(paths.contains("/v2/torn/elimination"))
            XCTAssertTrue(app.companion.teams.isEmpty)
            app.companion.reset()
        }

        // Uncached Elimination discovery remains sequential: torn.elimination starts only after user.competition ends.
        do {
            let session = PollerConcurrencySession(
                delay: .milliseconds(40),
                payloads: [
                    "/v2/user/competition": eliminationCompetitionData,
                    "/v2/torn/elimination": eliminationTeamsData,
                    "/v2/torn/calendar": emptyCalendarData,
                    "/v2/user/calendar": userCalendarData,
                ]
            )
            let app = makeApp(session)
            app.companion.setEnabled(.competition, true)

            app.companion.start()
            await waitForCompanion(app)

            let events = await session.events
            let overlapped = await session.hasOverlap("/v2/user/competition", "/v2/torn/elimination")
            let competitionEnd = events.firstIndex(of: "end:/v2/user/competition")
            let eliminationStart = events.firstIndex(of: "start:/v2/torn/elimination")

            XCTAssertFalse(overlapped, "cold-start Elimination discovery must not call torn.elimination speculatively")
            XCTAssertNotNil(competitionEnd)
            XCTAssertNotNil(eliminationStart)
            if let competitionEnd, let eliminationStart {
                XCTAssertLessThan(competitionEnd, eliminationStart)
            }
            XCTAssertEqual(app.companion.teams.map(\.position), [1, 2])
            app.companion.reset()
        }
    }
}

private actor PollerConcurrencySession: NetworkSession {
    private var delay: Duration
    private let payloads: [String: Data]
    private var inFlightPaths: [String] = []
    private(set) var maxInFlight = 0
    private(set) var requestedPaths: [String] = []
    private(set) var events: [String] = []
    private var overlaps: Set<String> = []

    init(delay: Duration, payloads: [String: Data]) {
        self.delay = delay
        self.payloads = payloads
    }

    func setDelay(_ newDelay: Duration) {
        delay = newDelay
    }

    func resetMetrics() {
        maxInFlight = 0
        requestedPaths.removeAll()
        events.removeAll()
        overlaps.removeAll()
    }

    func hasOverlap(_ first: String, _ second: String) -> Bool {
        overlaps.contains("\(first)|\(second)")
    }

    func hasOverlap(_ path: String, withAnyOf others: [String]) -> Bool {
        others.contains { overlaps.contains("\(path)|\($0)") }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let path = request.url?.path ?? ""
        for active in inFlightPaths {
            overlaps.insert("\(active)|\(path)")
            overlaps.insert("\(path)|\(active)")
        }
        inFlightPaths.append(path)
        maxInFlight = max(maxInFlight, inFlightPaths.count)
        requestedPaths.append(path)
        events.append("start:\(path)")
        defer {
            if let index = inFlightPaths.firstIndex(of: path) {
                inFlightPaths.remove(at: index)
            }
            events.append("end:\(path)")
        }

        if delay > .zero {
            try? await Task.sleep(for: delay)
        }

        let body = payloads[path] ?? Data("{}".utf8)
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://api.torn.com")!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: nil
        )!
        return (body, response)
    }
}
