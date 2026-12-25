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

    // MARK: - Parallel Poll Stages (`fetchData`)

    func testColdLaunchWithCachedKeyInfoRunsUserFastBeforeSecondaryAndOverlapsSecondaryWithReference() async throws {
        let session = ControlledPollWaveSession(holdUserFast: true, holdPaths: ["/v2/faction/news"])
        let defaults = UserDefaults.createMockDefaults()
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let apiKey = "wave-\(UUID().uuidString)"

        // Persist cached capabilities for the account.
        let seedApp = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            time: clock
        )
        seedApp.apiKey = apiKey
        seedApp.requester.adopt(TornKeyInfo.testFixture(factionID: 100), at: clock.now)

        let accountSession = AccountSessionStore(
            defaults: defaults,
            credentialStore: InMemoryAPIKeyStore(apiKey),
            hydrateSynchronously: false
        )
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            time: clock,
            accountSession: accountSession
        )
        defer {
            Task { await session.releaseAll() }
            app.stopPolling()
        }

        await app.hydrateCredentialsIfNeeded()

        // Wave 1: user.fast and background /v2/key/info start immediately; secondary endpoints
        // and reference catalogs must NOT start until user.fast settles.
        let firstWaveStarted = await eventually(timeout: 3) {
            let paths = session.snapshotStartedPaths()
            return paths.contains("/user#fast") && paths.contains("/v2/key/info")
        }
        XCTAssertTrue(firstWaveStarted, "user.fast and background key.info must start on returning cold launch")
        await settle(milliseconds: 50)
        // The GitHub update check runs on its own schedule and is not part of the poll waves.
        let beforeUserFastSettles = Set(session.snapshotStartedPaths().filter { !$0.hasSuffix("/releases/latest") })
        XCTAssertEqual(
            beforeUserFastSettles,
            ["/user#fast", "/v2/key/info"],
            "secondary endpoints and reference catalogs must not start before user.fast settles"
        )

        // Release user.fast while keeping faction.news held: Wave 2 must launch all due
        // secondary endpoints AND reference catalogs concurrently before faction.news finishes.
        await session.releaseUserFast()
        let secondWaveStarted = await eventually(timeout: 3) {
            let paths = session.snapshotStartedPaths()
            return paths.contains("/user#slow")
                && paths.contains("/faction")
                && paths.contains("/v2/user")
                && paths.contains("/v2/faction/rankedwars")
                && paths.contains("/v2/faction/news")
                && paths.contains("/user#activity")
                && paths.contains("/v2/user/virus")
                && paths.contains("/v2/user/races")
                && paths.contains("/torn")
                && paths.contains("/v2/torn/items")
        }
        XCTAssertTrue(
            secondWaveStarted,
            "secondary endpoints and reference catalogs must overlap after user.fast loads; started: \(session.snapshotStartedPaths())"
        )

        await session.releaseAll()
        let hydrated = await eventually(timeout: 3) {
            app.player.data != nil
                && app.faction.basic != nil
                && !app.faction.wars.isEmpty
                && !app.faction.news.isEmpty
                && !app.stocksMetadata.isEmpty
                && !app.itemCatalog.isEmpty
        }
        XCTAssertTrue(hydrated, "all primary, secondary, and reference tabs must hydrate")
    }

    func testIsLoadingClearsAfterUserFastCompletesWhileSlowSecondaryEndpointRemainsSuspended() async throws {
        let session = ControlledPollWaveSession(holdUserFast: false, holdPaths: ["/v2/faction/news"])
        let app = makeApp(session)
        app.requester.testKeyInfo = TornKeyInfo.testFixture(factionID: 100)
        defer {
            Task { await session.releaseAll() }
            app.stopPolling()
        }

        XCTAssertTrue(app.fetchData())
        XCTAssertTrue(app.isLoading)

        let newsSuspended = await eventually(timeout: 2) {
            session.snapshotStartedPaths().contains("/v2/faction/news") && app.player.data != nil
        }
        XCTAssertTrue(newsSuspended, "user.fast should publish while faction.news is still suspended")

        // After the 0.5-second spinner display floor, isLoading must become false even though
        // faction.news is still suspended in the mock transport.
        let spinnerCleared = await eventually(timeout: 2) { !app.isLoading }
        XCTAssertTrue(spinnerCleared, "isLoading must clear after user.fast + 0.5s floor even while faction.news is in flight")
        XCTAssertTrue(app.faction.news.isEmpty, "faction.news must still be suspended")

        await session.releaseAll()
        let newsLoaded = await eventually(timeout: 2) { !app.faction.news.isEmpty }
        XCTAssertTrue(newsLoaded, "faction.news should still publish once released")
    }

    func testUserFastFailureNeverStartsSecondaryEndpointsOrConsumesIntervalsOrRaceFinishLatch() async throws {
        // Case 1: Permanent key error (code 2) on user.fast.
        do {
            let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
            let session = ControlledPollWaveSession(
                holdUserFast: false,
                userFastStatusCode: 200,
                userFastOverrideBody: try TornAPIFixtures.toData(TornAPIFixtures.tornErrorInvalidKey)
            )
            let app = makeApp(session, time: clock)
            app.requester.testKeyInfo = TornKeyInfo.testFixture(factionID: 100)
            app.player.racing = RacingStatus(
                activeRace: ActiveRace(id: 10, title: "Parkland", finishesAt: 1_699_999_900)
            )
            defer {
                Task { await session.releaseAll() }
                app.stopPolling()
            }

            XCTAssertTrue(app.fetchData())
            let halted = await eventually(timeout: 2) { app.keyHalted }
            XCTAssertTrue(halted, "code 2 on user.fast must halt the account")
            await settle(milliseconds: 100)

            XCTAssertEqual(session.snapshotStartedPaths(), ["/user#fast"],
                           "failed user.fast must not send any secondary or reference requests")
            XCTAssertTrue(app.requester.isDue("user.slow"), "user.slow interval must not be spent on failed user.fast")
            XCTAssertTrue(app.requester.isDue("user.virus"), "virus interval must not be spent on failed user.fast")
            XCTAssertNil(app.player.lastRacingFinishPolledEpoch, "race-finish poll must not be marked done")
            XCTAssertNil(app.player.data)
            XCTAssertNil(app.faction.basic)
        }

        // Case 2: Transient HTTP 500 error on user.fast preserves secondary intervals and race-finish latch.
        do {
            let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
            let session = ControlledPollWaveSession(
                holdUserFast: false,
                userFastStatusCode: 500,
                userFastOverrideBody: Data("Internal Server Error".utf8)
            )
            let app = makeApp(session, time: clock)
            app.requester.testKeyInfo = TornKeyInfo.testFixture(factionID: 100)
            app.player.racing = RacingStatus(
                activeRace: ActiveRace(id: 10, title: "Parkland", finishesAt: 1_699_999_900)
            )
            defer {
                Task { await session.releaseAll() }
                app.stopPolling()
            }

            XCTAssertTrue(app.fetchData())
            let errored = await eventually(timeout: 2) { app.errorMsg != nil }
            XCTAssertTrue(errored)
            await settle(milliseconds: 100)

            XCTAssertEqual(session.snapshotStartedPaths(), ["/user#fast"],
                           "HTTP 500 on user.fast must not send any secondary or reference requests")
            XCTAssertTrue(app.requester.isDue("user.slow"), "user.slow 300s interval must remain due after failed user.fast")
            XCTAssertTrue(app.requester.isDue("user.virus"), "virus 30-min interval must remain due after failed user.fast")
            XCTAssertNil(app.player.lastRacingFinishPolledEpoch, "race-finish poll must remain unconsumed after failed user.fast")
        }
    }

    func testDeterministic200msMockTransportTimingBenchmark() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let apiKey = "bench-\(UUID().uuidString)"

        // Seed persisted capabilities for returning cold launch.
        let seedApp = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            time: clock
        )
        seedApp.apiKey = apiKey
        seedApp.requester.adopt(TornKeyInfo.testFixture(factionID: 100), at: clock.now)

        let latency = Duration.milliseconds(200)
        let session = ControlledPollWaveSession(latency: latency)
        let accountSession = AccountSessionStore(
            defaults: defaults,
            credentialStore: InMemoryAPIKeyStore(apiKey),
            hydrateSynchronously: false
        )
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            time: clock,
            accountSession: accountSession
        )
        defer { app.stopPolling() }

        // 1. Returning cold launch: wave 1 runs user.fast + background key.info (~200ms) and
        // wave 2 runs all 6 secondary endpoints + 2 reference catalogs in parallel (~200ms),
        // completing in ~400ms instead of 4 serial stages (~800ms).
        let coldStart = ContinuousClock.now
        await app.hydrateCredentialsIfNeeded()
        let coldHydrated = await eventually(timeout: 3) {
            app.player.data != nil
                && app.faction.basic != nil
                && !app.faction.wars.isEmpty
                && !app.faction.news.isEmpty
                && !app.stocksMetadata.isEmpty
                && !app.itemCatalog.isEmpty
        }
        let coldElapsed = coldStart.duration(to: .now)
        XCTAssertTrue(coldHydrated)
        XCTAssertLessThan(
            coldElapsed,
            .milliseconds(650),
            "returning cold launch with 200ms per-endpoint latency should hydrate in ~2 waves (~400ms), not 4 serial waves (~800ms); elapsed: \(coldElapsed)"
        )

        // 2. Manual refresh with a slow secondary endpoint: isLoading clears bounded by the
        // 500ms display floor rather than waiting for secondary endpoints.
        let clearFirstLoading = await eventually(timeout: 2) { !app.isLoading }
        XCTAssertTrue(clearFirstLoading)
        clock.advance(10)
        await session.setHoldPaths(["/faction"])

        let refreshStart = ContinuousClock.now
        app.refreshNow()
        let refreshSpinnerCleared = await eventually(timeout: 2) { !app.isLoading }
        let refreshLoadingElapsed = refreshStart.duration(to: .now)
        XCTAssertTrue(refreshSpinnerCleared)
        XCTAssertGreaterThanOrEqual(refreshLoadingElapsed, .milliseconds(450), "0.5s display floor must be preserved")
        XCTAssertLessThan(refreshLoadingElapsed, .milliseconds(900), "isLoading must not wait for suspended secondary endpoint")
        await session.releaseAll()
    }
}

private final class ControlledPollWaveSession: NetworkSession, @unchecked Sendable {
    private let lock = NSLock()
    private var startedPaths: [String] = []
    private var holdUserFast: Bool
    private var holdPaths: Set<String>
    private var heldContinuations: [UUID: (key: String, continuation: CheckedContinuation<Void, Never>)] = [:]
    private let latency: Duration
    private let userFastStatusCode: Int
    private let userFastOverrideBody: Data?

    init(
        holdUserFast: Bool = false,
        holdPaths: Set<String> = [],
        latency: Duration = .zero,
        userFastStatusCode: Int = 200,
        userFastOverrideBody: Data? = nil
    ) {
        self.holdUserFast = holdUserFast
        self.holdPaths = holdPaths
        self.latency = latency
        self.userFastStatusCode = userFastStatusCode
        self.userFastOverrideBody = userFastOverrideBody
    }

    func snapshotStartedPaths() -> [String] {
        lock.withLock { startedPaths }
    }

    func setHoldPaths(_ paths: Set<String>) async {
        lock.withLock { holdPaths = paths }
    }

    func releaseUserFast() async {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            holdUserFast = false
            let ids = heldContinuations.compactMap { $0.value.key == "/user#fast" ? $0.key : nil }
            return ids.compactMap { heldContinuations.removeValue(forKey: $0)?.continuation }
        }
        for continuation in pending {
            continuation.resume()
        }
    }

    func releaseAll() async {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            holdUserFast = false
            holdPaths.removeAll()
            defer { heldContinuations.removeAll() }
            return heldContinuations.values.map(\.continuation)
        }
        for continuation in pending {
            continuation.resume()
        }
    }

    private func routeKey(for url: URL) -> String {
        if url.path == "/user" {
            let query = url.query ?? ""
            if query.contains("bars") { return "/user#fast" }
            if query.contains("events") || query.contains("attacks") { return "/user#activity" }
            return "/user#slow"
        }
        return url.path
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url ?? URL(string: "https://api.torn.com")!
        let key = routeKey(for: url)
        lock.withLock { startedPaths.append(key) }

        let shouldHold = lock.withLock { () -> Bool in
            (key == "/user#fast" && holdUserFast) || holdPaths.contains(key) || holdPaths.contains(url.path)
        }
        if shouldHold {
            let requestID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let resumeNow = lock.withLock { () -> Bool in
                        if Task.isCancelled { return true }
                        let stillHeld = (key == "/user#fast" && holdUserFast) || holdPaths.contains(key) || holdPaths.contains(url.path)
                        if stillHeld {
                            heldContinuations[requestID] = (key, continuation)
                            return false
                        }
                        return true
                    }
                    if resumeNow { continuation.resume() }
                }
            } onCancel: {
                let continuation = self.lock.withLock { self.heldContinuations.removeValue(forKey: requestID)?.continuation }
                continuation?.resume()
            }
            try Task.checkCancellation()
        }

        if latency > .zero {
            try await Task.sleep(for: latency)
        }

        let body: Data
        let statusCode: Int
        switch key {
        case "/v2/key/info":
            statusCode = 200
            body = try TornAPIFixtures.toData([
                "info": [
                    "access": ["level": 4, "type": "Full Access", "faction": true, "company": false],
                    "user": ["id": 42, "faction_id": 100, "company_id": NSNull()],
                    "selections": [
                        "user": ["basic", "bars", "cooldowns", "travel", "profile", "money",
                                 "battlestats", "properties", "stocks", "organizedcrime",
                                 "refills", "education", "bounties", "notifications",
                                 "events", "attacks"],
                        "faction": ["basic", "chain"],
                        "market": ["itemmarket"],
                        "property": [],
                        "torn": ["stocks", "items"],
                        "racing": [],
                        "forum": [],
                        "key": ["info"],
                        "company": [],
                    ],
                ],
            ])
        case "/user#fast":
            statusCode = userFastStatusCode
            body = try userFastOverrideBody ?? TornAPIFixtures.toData(TornAPIFixtures.validFullResponse())
        case "/user#slow":
            statusCode = 200
            body = try TornAPIFixtures.toData(TornAPIFixtures.validFullResponse())
        case "/user#activity":
            statusCode = 200
            body = Data(#"{"events":{},"attacks":{}}"#.utf8)
        case "/faction":
            statusCode = 200
            body = try TornAPIFixtures.toData([
                "name": "Wave Faction",
                "ID": 100,
                "respect": 12_345,
                "chain": ["current": 5, "max": 100, "timeout": 180, "cooldown": 0, "end": 1_700_000_180],
            ])
        case "/v2/user":
            statusCode = 200
            body = try TornAPIFixtures.toData(TornAPIFixtures.userV2Response())
        case "/v2/faction/rankedwars":
            statusCode = 200
            body = try TornAPIFixtures.toData(TornAPIFixtures.rankedWarsResponse())
        case "/v2/faction/news":
            statusCode = 200
            body = try TornAPIFixtures.toData(TornAPIFixtures.factionNewsResponse)
        case "/v2/user/virus":
            statusCode = 200
            body = Data(#"{"virus":null}"#.utf8)
        case "/v2/user/races":
            statusCode = 200
            body = Data(#"{"races":[]}"#.utf8)
        case "/torn":
            statusCode = 200
            body = Data(#"{"stocks":{"1":{"name":"Torn Stock","acronym":"TSB","current_price":123.45}}}"#.utf8)
        case "/v2/torn/items":
            statusCode = 200
            body = Data(#"{"items":[{"id":1,"name":"Hammer","type":"Melee","value":{"market_price":100}}]}"#.utf8)
        default:
            statusCode = 200
            body = Data("{}".utf8)
        }

        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: nil
        )!
        return (body, response)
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
