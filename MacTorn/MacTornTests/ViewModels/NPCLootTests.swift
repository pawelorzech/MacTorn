import XCTest
@testable import MacTorn

private final class NPCLootMockSession: NetworkSession, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedRequests: [URLRequest] = []
    private var handlers: [String: (URLRequest) async throws -> (Data, URLResponse)] = [:]

    func setResponse(
        for host: String,
        statusCode: Int = 200,
        headers: [String: String]? = nil,
        body: Data
    ) {
        lock.withLock {
            handlers[host] = { request in
                let response = HTTPURLResponse(
                    url: request.url ?? URL(string: "https://\(host)")!,
                    statusCode: statusCode,
                    httpVersion: nil,
                    headerFields: headers
                )!
                return (body, response)
            }
        }
    }

    func setHandler(
        for host: String,
        handler: @escaping (URLRequest) async throws -> (Data, URLResponse)
    ) {
        lock.withLock {
            handlers[host] = handler
        }
    }

    func setError(for host: String, error: Error) {
        lock.withLock {
            handlers[host] = { _ in throw error }
        }
    }

    var requests: [URLRequest] {
        lock.withLock { recordedRequests }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let handler = lock.withLock { () -> ((URLRequest) async throws -> (Data, URLResponse))? in
            recordedRequests.append(request)
            let host = request.url?.host ?? ""
            return handlers[host]
        }
        guard let handler else {
            throw MockNetworkError.connectionFailed
        }
        return try await handler(request)
    }
}

@MainActor
final class NPCLootTests: XCTestCase {

    private static let baseNow = 1_700_050_000

    private static var sampleLootRangersPayload: Data {
        Data("""
        {
          "npcs": {
            "4": {
              "name": "Duke",
              "hosp_out": \(baseNow - 13_000),
              "next": true,
              "clear": 0
            },
            "15": {
              "name": "Leslie",
              "hosp_out": \(baseNow - 11_760),
              "next": true,
              "clear": 0
            },
            "19": {
              "name": "Jimmy",
              "hosp_out": \(baseNow + 2_400),
              "next": true,
              "clear": 0
            }
          },
          "time": {
            "current": \(baseNow),
            "clear": \(baseNow + 1_100),
            "reason": ""
          },
          "order": [4, 15, 19]
        }
        """.utf8)
    }

    private static var sampleYATAPayload: Data {
        Data("""
        {
          "hosp_out": {
            "4": \(baseNow - 13_000),
            "15": \(baseNow - 5_000),
            "99": \(baseNow + 1_800)
          },
          "next_update": \(baseNow + 300),
          "timestamp": \(baseNow)
        }
        """.utf8)
    }

    // MARK: - Feed Parsing & Bounds

    func testParsesLootRangersPayloadWithOrderAndSchedule() throws {
        let fetchedAt = Date(timeIntervalSince1970: TimeInterval(Self.baseNow))
        let snapshot = try XCTUnwrap(
            NPCLootFeedParser.parse(data: Self.sampleLootRangersPayload, provider: .lootRangers, fetchedAt: fetchedAt)
        )

        XCTAssertEqual(snapshot.provider, .lootRangers)
        XCTAssertEqual(snapshot.feedTimestamp, Self.baseNow)
        XCTAssertEqual(snapshot.npcs.count, 3)

        let duke = try XCTUnwrap(snapshot.npc(id: 4))
        XCTAssertEqual(duke.name, "Duke")
        XCTAssertEqual(duke.hospOut, Self.baseNow - 13_000)
        XCTAssertTrue(duke.inNextAttack)

        let schedule = try XCTUnwrap(snapshot.lootRangers)
        XCTAssertEqual(schedule.attackAt, Self.baseNow + 1_100)
        XCTAssertEqual(schedule.order, [4, 15, 19])
        XCTAssertTrue(schedule.isUpcoming(at: Self.baseNow))
        XCTAssertEqual(snapshot.orderedLootRangersNPCs().map(\.name), ["Duke", "Leslie", "Jimmy"])
    }

    func testParsesYATAPayloadWithKnownAndFallbackNames() throws {
        let fetchedAt = Date(timeIntervalSince1970: TimeInterval(Self.baseNow))
        let snapshot = try XCTUnwrap(
            NPCLootFeedParser.parse(data: Self.sampleYATAPayload, provider: .yata, fetchedAt: fetchedAt)
        )

        XCTAssertEqual(snapshot.provider, .yata)
        XCTAssertNil(snapshot.lootRangers)
        XCTAssertEqual(snapshot.npcs.count, 3)
        XCTAssertEqual(snapshot.npc(id: 4)?.name, "Duke")
        XCTAssertEqual(snapshot.npc(id: 15)?.name, "Leslie")
        XCTAssertEqual(snapshot.npc(id: 99)?.name, "NPC #99")
    }

    func testParserRejectsMalformedAndBoundsHostilePayloads() throws {
        let fetchedAt = Date(timeIntervalSince1970: TimeInterval(Self.baseNow))
        XCTAssertNil(NPCLootFeedParser.parse(data: Data("not json".utf8), provider: .lootRangers, fetchedAt: fetchedAt))
        XCTAssertNil(NPCLootFeedParser.parse(data: Data("{}".utf8), provider: .lootRangers, fetchedAt: fetchedAt))
        XCTAssertNil(NPCLootFeedParser.parse(data: Data("{}".utf8), provider: .yata, fetchedAt: fetchedAt))

        var npcEntries: [String] = []
        for id in 1...(NPCLootLimits.maxNPCs + 20) {
            let longName = String(repeating: "A", count: 120)
            npcEntries.append("\"\(id)\": {\"name\": \"\(longName)\", \"hosp_out\": \(Self.baseNow), \"next\": true}")
        }
        npcEntries.append("\"-5\": {\"name\": \"Invalid\", \"hosp_out\": \(Self.baseNow)}")
        npcEntries.append("\"999999999\": {\"name\": \"OverflowID\", \"hosp_out\": \(Self.baseNow)}")
        npcEntries.append("\"400\": {\"name\": \"BadTime\", \"hosp_out\": 999999999999}")

        let hostileJSON = Data("{\"npcs\": {\(npcEntries.joined(separator: ","))}}".utf8)
        let snapshot = try XCTUnwrap(
            NPCLootFeedParser.parse(data: hostileJSON, provider: .lootRangers, fetchedAt: fetchedAt)
        )
        XCTAssertEqual(snapshot.npcs.count, NPCLootLimits.maxNPCs)
        XCTAssertTrue(snapshot.npcs.allSatisfy { $0.name.count <= NPCLootLimits.maxNameLength })
        XCTAssertNil(snapshot.npc(id: -5))
        XCTAssertNil(snapshot.npc(id: 999_999_999))
    }

    // MARK: - Loot Level Progression & Sorting

    func testLootLevelOffsetsAndTransitionsMatchTornSchedule() {
        let hospOut = 1_700_000_000
        let npc = NPCLootEntry(id: 4, name: "Duke", hospOut: hospOut, inNextAttack: true, clear: 0)

        XCTAssertEqual(npc.levelTimestamp(.level1), hospOut)
        XCTAssertEqual(npc.levelTimestamp(.level2), hospOut + 1_800)   // +30m
        XCTAssertEqual(npc.levelTimestamp(.level3), hospOut + 5_400)   // +90m
        XCTAssertEqual(npc.levelTimestamp(.level4), hospOut + 12_600)  // +210m
        XCTAssertEqual(npc.levelTimestamp(.level5), hospOut + 27_000)  // +450m

        XCTAssertEqual(npc.currentLevel(at: hospOut - 1), .hospital)
        XCTAssertTrue(npc.isInHospital(at: hospOut - 1))
        XCTAssertEqual(npc.currentLevel(at: hospOut), .level1)
        XCTAssertEqual(npc.currentLevel(at: hospOut + 1_800), .level2)
        XCTAssertEqual(npc.currentLevel(at: hospOut + 5_400), .level3)
        XCTAssertEqual(npc.currentLevel(at: hospOut + 12_600), .level4)
        XCTAssertTrue(npc.isLootReady(at: hospOut + 12_600))
        XCTAssertEqual(npc.currentLevel(at: hospOut + 27_000), .level5)
        XCTAssertNil(npc.nextMilestone(at: hospOut + 27_000))

        let nextFromIII = npc.nextMilestone(at: hospOut + 6_000)
        XCTAssertEqual(nextFromIII?.level, .level4)
        XCTAssertEqual(nextFromIII?.timestamp, hospOut + 12_600)
    }

    func testSortedNPCsPlacesReadyFirstThenCountingThenHospital() {
        let now = Self.baseNow
        let snapshot = NPCLootSnapshot(
            provider: .lootRangers,
            fetchedAt: Date(timeIntervalSince1970: TimeInterval(now)),
            feedTimestamp: now,
            npcs: [
                NPCLootEntry(id: 19, name: "Jimmy", hospOut: now + 600, inNextAttack: false, clear: 0),      // hospital
                NPCLootEntry(id: 15, name: "Leslie", hospOut: now - 5_000, inNextAttack: false, clear: 0),   // level II
                NPCLootEntry(id: 4, name: "Duke", hospOut: now - 13_000, inNextAttack: false, clear: 0),     // level IV
                NPCLootEntry(id: 10, name: "Scrooge", hospOut: now - 28_000, inNextAttack: false, clear: 0), // level V
            ],
            lootRangers: nil
        )

        XCTAssertEqual(snapshot.sortedNPCs(at: now).map(\.name), ["Scrooge", "Duke", "Leslie", "Jimmy"])
    }

    // MARK: - Service Fallback & Privacy Guardrail

    func testServiceFallsBackToYATAAndNeverTransmitsCredentials() async {
        let session = NPCLootMockSession()
        session.setResponse(for: "api.lzpt.io", statusCode: 503, body: Data())
        session.setResponse(for: "yata.yt", statusCode: 200, body: Self.sampleYATAPayload)

        let service = NPCLootService(session: session)
        let outcome = await service.fetchLatest(now: Date(timeIntervalSince1970: TimeInterval(Self.baseNow)))

        guard case .loaded(let snapshot, let notice, _) = outcome else {
            return XCTFail("Expected YATA fallback snapshot, got \(outcome)")
        }
        XCTAssertEqual(snapshot.provider, .yata)
        XCTAssertNotNil(notice)
        XCTAssertEqual(session.requests.count, 2)

        for request in session.requests {
            let urlString = request.url?.absoluteString ?? ""
            XCTAssertFalse(urlString.contains("key="), "Third-party loot request must never include a Torn API key")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertEqual(request.httpMethod, "GET")
        }
    }

    func testServiceReturnsFailureWhenAllProvidersFail() async {
        let session = NPCLootMockSession()
        session.setError(for: "api.lzpt.io", error: MockNetworkError.connectionFailed)
        session.setResponse(for: "yata.yt", statusCode: 500, body: Data())

        let service = NPCLootService(session: session)
        let outcome = await service.fetchLatest(now: Date(timeIntervalSince1970: TimeInterval(Self.baseNow)))

        guard case .failed(let message, _, _) = outcome else {
            return XCTFail("Expected failure when all providers fail")
        }
        XCTAssertFalse(message.isEmpty)
    }

    // MARK: - Opt-in Gating, Backoff & 429 Retry-After

    func testDisabledByDefaultGatesForegroundManualBackgroundAndNextUp() async {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(Self.baseNow)))
        let session = NPCLootMockSession()
        session.setResponse(for: "api.lzpt.io", statusCode: 200, body: Self.sampleLootRangersPayload)
        let notifier = RecordingNotifier()
        let appState = AppState(
            session: session,
            defaults: .createMockDefaults(),
            time: clock,
            notifier: notifier,
            hydratePersistedStateSynchronously: true
        )

        XCTAssertFalse(appState.npcLoot.isEnabled)
        appState.alertPreferences.masterEnabled = true
        appState.alertPreferences.npcLootLevel4Enabled = true
        XCTAssertFalse(appState.isNPCLootBackgroundPollingEligible)

        await appState.npcLoot.refreshIfDue(isConnected: true)
        appState.npcLoot.refreshManually(isConnected: true)
        await appState.npcLoot.fetchTask?.value
        appState.refreshNPCLootInBackground()

        XCTAssertTrue(session.requests.isEmpty, "disabled NPC loot must make zero third-party requests")
        XCTAssertNil(appState.npcLoot.snapshot)

        let snapshot = NPCLootSnapshot(
            provider: .lootRangers,
            fetchedAt: clock.now,
            feedTimestamp: Self.baseNow,
            npcs: [
                NPCLootEntry(id: 15, name: "Leslie", hospOut: Self.baseNow - 11_760, inNextAttack: true, clear: 0),
            ],
            lootRangers: LootRangersSchedule(attackAt: Self.baseNow + 600, order: [15], reason: nil)
        )
        appState.npcLoot.adoptSnapshotForTesting(snapshot)
        XCTAssertTrue(appState.nextEvents(now: clock.now).isEmpty)
        XCTAssertTrue(notifier.scheduledEntries.isEmpty)

        // Enabling opts into Next Up, background polling eligibility, and scheduled alerts.
        appState.npcLoot.setEnabled(true)
        XCTAssertTrue(appState.isNPCLootBackgroundPollingEligible)
        XCTAssertEqual(appState.nextEvents(now: clock.now).first?.category, .npcLoot)
        XCTAssertEqual(notifier.scheduledEntries.map(\.identifier), ["npcLoot.15.4"])

        // Disabling cancels pending notifications and removes Next Up entry.
        appState.npcLoot.setEnabled(false)
        XCTAssertFalse(appState.isNPCLootBackgroundPollingEligible)
        XCTAssertTrue(appState.nextEvents(now: clock.now).isEmpty)
        XCTAssertTrue(notifier.cancelled.flatMap { $0 }.contains("npcLoot.15.4"))
    }

    func testDisablingCancelsInFlightRequestImmediately() async {
        let session = NPCLootMockSession()
        let started = expectation(description: "request started")
        session.setHandler(for: "api.lzpt.io") { _ in
            started.fulfill()
            try await Task.sleep(for: .seconds(5))
            return (
                Self.sampleLootRangersPayload,
                HTTPURLResponse(
                    url: NPCLootProvider.lootRangers.url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
            )
        }
        let store = NPCLootStore(
            session: session,
            defaults: .createMockDefaults(),
            time: MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(Self.baseNow)))
        )
        store.setEnabled(true)
        store.refreshManually(isConnected: true)
        await fulfillment(of: [started], timeout: 2)

        store.setEnabled(false)
        XCTAssertFalse(store.isEnabled)
        XCTAssertFalse(store.isLoading)
        XCTAssertNil(store.snapshot)
    }

    func testCancelAndBackgroundCancelInvalidateInFlightTasksViaGenerationTokens() async {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(Self.baseNow)))
        let session = NPCLootMockSession()
        let store = NPCLootStore(session: session, defaults: .createMockDefaults(), time: clock)
        store.setEnabled(true)

        // 1. Direct cancel() invalidates an in-flight foreground fetch and suppresses stale completion.
        let foregroundGate = NPCLootFetchGate()
        session.setHandler(for: "api.lzpt.io") { _ in
            await foregroundGate.waitForRelease()
            return (
                Self.sampleLootRangersPayload,
                HTTPURLResponse(
                    url: NPCLootProvider.lootRangers.url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
            )
        }

        store.refreshManually(isConnected: true)
        let staleForegroundTask = store.fetchTask
        await foregroundGate.waitUntilEntered()
        XCTAssertTrue(store.isLoading)
        XCTAssertEqual(store.activeFetchOrigin, .foreground)

        // Background cancellation must leave foreground loads untouched.
        store.cancelBackgroundPollingFetch()
        XCTAssertTrue(store.isLoading)
        XCTAssertEqual(store.activeFetchOrigin, .foreground)

        store.cancel()
        XCTAssertFalse(store.isLoading)
        XCTAssertNil(store.fetchTask)
        XCTAssertNil(store.activeFetchOrigin)

        await foregroundGate.release()
        await staleForegroundTask?.value
        XCTAssertNil(store.snapshot, "cancelled foreground fetch must not publish stale snapshot")

        // 2. cancelBackgroundPollingFetch() cancels background fetches and suppresses stale completion.
        clock.advance(NPCLootStore.minimumRefreshCooldown)
        let backgroundGate = NPCLootFetchGate()
        session.setHandler(for: "api.lzpt.io") { _ in
            await backgroundGate.waitForRelease()
            return (
                Self.sampleLootRangersPayload,
                HTTPURLResponse(
                    url: NPCLootProvider.lootRangers.url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
            )
        }

        let backgroundTask = Task { @MainActor in
            await store.refreshIfDue(isConnected: true, origin: .backgroundPolling)
        }
        await backgroundGate.waitUntilEntered()
        XCTAssertTrue(store.isLoading)
        XCTAssertEqual(store.activeFetchOrigin, .backgroundPolling)

        store.cancelBackgroundPollingFetch()
        XCTAssertFalse(store.isLoading)
        XCTAssertNil(store.fetchTask)
        XCTAssertNil(store.activeFetchOrigin)

        await backgroundGate.release()
        await backgroundTask.value
        XCTAssertNil(store.snapshot, "cancelled background fetch must not publish stale snapshot")
    }

    func testFailureBackoffEscalatesAndResetsOnSuccess() async {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(Self.baseNow)))
        let session = NPCLootMockSession()
        session.setError(for: "api.lzpt.io", error: MockNetworkError.connectionFailed)
        session.setError(for: "yata.yt", error: MockNetworkError.connectionFailed)

        let store = NPCLootStore(session: session, defaults: .createMockDefaults(), time: clock)
        store.setEnabled(true)

        // 1st failure -> 120s backoff
        await store.refreshIfDue(isConnected: true)
        XCTAssertEqual(store.consecutiveFailures, 1)
        XCTAssertEqual(store.secondsUntilNextRefresh(), 120)
        XCTAssertEqual(session.requests.count, 2)

        // At +60s (normal cooldown), backoff still blocks retry.
        clock.advance(60)
        await store.refreshIfDue(isConnected: true)
        XCTAssertEqual(session.requests.count, 2)

        // At +120s, 2nd failure -> 300s backoff.
        clock.advance(60)
        await store.refreshIfDue(isConnected: true)
        XCTAssertEqual(store.consecutiveFailures, 2)
        XCTAssertEqual(store.secondsUntilNextRefresh(), 300)
        XCTAssertEqual(session.requests.count, 4)

        // At +300s, 3rd failure -> 600s backoff.
        clock.advance(300)
        await store.refreshIfDue(isConnected: true)
        XCTAssertEqual(store.consecutiveFailures, 3)
        XCTAssertEqual(store.secondsUntilNextRefresh(), 600)

        // At +600s, 4th failure -> 1800s backoff.
        clock.advance(600)
        await store.refreshIfDue(isConnected: true)
        XCTAssertEqual(store.consecutiveFailures, 4)
        XCTAssertEqual(store.secondsUntilNextRefresh(), 1_800)

        // Recovery resets backoff to standard 60s cooldown.
        clock.advance(1_800)
        session.setResponse(for: "api.lzpt.io", statusCode: 200, body: Self.sampleLootRangersPayload)
        await store.refreshIfDue(isConnected: true)
        XCTAssertEqual(store.consecutiveFailures, 0)
        XCTAssertEqual(store.secondsUntilNextRefresh(), 60)
        XCTAssertNotNil(store.snapshot)
    }

    func testRetryAfterHeaderParsingDeltaSecondsHTTPDateAndClamping() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(NPCLootService.parseRetryAfter("180", now: now), 180)
        XCTAssertEqual(NPCLootService.parseRetryAfter(" 45 ", now: now), 45)
        XCTAssertNil(NPCLootService.parseRetryAfter("0", now: now))
        XCTAssertNil(NPCLootService.parseRetryAfter("-10", now: now))
        XCTAssertEqual(
            NPCLootService.parseRetryAfter("99999", now: now),
            NPCLootService.maxRetryAfterSeconds
        )
        XCTAssertNil(NPCLootService.parseRetryAfter("not-a-date", now: now))

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let futureHeader = formatter.string(from: now.addingTimeInterval(240))
        XCTAssertEqual(NPCLootService.parseRetryAfter(futureHeader, now: now), 240)

        let pastHeader = formatter.string(from: now.addingTimeInterval(-60))
        XCTAssertNil(NPCLootService.parseRetryAfter(pastHeader, now: now))
    }

    func testHTTP429RetryAfterDefersRefreshAndSkipsRateLimitedProvider() async {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(Self.baseNow)))
        let session = NPCLootMockSession()
        session.setResponse(
            for: "api.lzpt.io",
            statusCode: 429,
            headers: ["Retry-After": "300"],
            body: Data()
        )
        session.setResponse(for: "yata.yt", statusCode: 200, body: Self.sampleYATAPayload)

        let store = NPCLootStore(session: session, defaults: .createMockDefaults(), time: clock)
        store.setEnabled(true)

        // Primary returns 429 (Retry-After: 300), fallback succeeds.
        await store.refreshIfDue(isConnected: true)
        XCTAssertEqual(store.snapshot?.provider, .yata)
        XCTAssertTrue(store.statusNotice?.contains("rate-limited") == true)
        XCTAssertEqual(session.requests.map { $0.url?.host }, ["api.lzpt.io", "yata.yt"])

        // After 61s, primary is still rate-limited so only YATA is queried.
        clock.advance(61)
        await store.refreshIfDue(isConnected: true)
        XCTAssertEqual(session.requests.map { $0.url?.host }, ["api.lzpt.io", "yata.yt", "yata.yt"])

        // When both providers return 429 with Retry-After, store waits for the earliest Retry-After.
        clock.advance(250) // 311s total -> api.lzpt.io cooldown expired
        session.setResponse(
            for: "api.lzpt.io",
            statusCode: 429,
            headers: ["Retry-After": "400"],
            body: Data()
        )
        session.setResponse(
            for: "yata.yt",
            statusCode: 429,
            headers: ["Retry-After": "250"],
            body: Data()
        )
        await store.refreshIfDue(isConnected: true)
        XCTAssertEqual(store.secondsUntilNextRefresh(), 250)
        XCTAssertTrue(store.statusNotice?.contains("rate-limited") == true)
    }

    // MARK: - Store Cooldown & Snapshot Preservation

    func testStoreRespectsCooldownAndPreservesLastValidSnapshotOnFailure() async {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(Self.baseNow)))
        let session = NPCLootMockSession()
        session.setResponse(for: "api.lzpt.io", statusCode: 200, body: Self.sampleLootRangersPayload)

        let store = NPCLootStore(session: session, defaults: .createMockDefaults(), time: clock)
        store.setEnabled(true)
        await store.refreshIfDue(isConnected: true)

        XCTAssertNotNil(store.snapshot)
        XCTAssertEqual(store.snapshot?.provider, .lootRangers)
        XCTAssertEqual(session.requests.count, 1)
        XCTAssertFalse(store.canRefreshNow)

        // Within 60s cooldown: second refresh is ignored.
        clock.advance(30)
        await store.refreshIfDue(isConnected: true)
        XCTAssertEqual(session.requests.count, 1)

        // After 60s cooldown, provider failure preserves existing snapshot with a notice.
        clock.advance(31)
        session.setError(for: "api.lzpt.io", error: MockNetworkError.connectionFailed)
        session.setError(for: "yata.yt", error: MockNetworkError.connectionFailed)
        await store.refreshIfDue(isConnected: true)

        XCTAssertNotNil(store.snapshot, "Last valid snapshot must remain visible on transient fetch failure")
        XCTAssertTrue(store.statusNotice?.contains("Showing the last valid timers") == true)
    }

    // MARK: - Next Up Integration

    func testNextActionIncludesSoonestNPCLootAndHonorsHiddenCategories() {
        let now = Self.baseNow
        var snap = NextActionSnapshot(now: now)
        snap.npcLootAt = now + 900
        snap.npcLootTitle = "Leslie · Loot IV"
        snap.energyFullAt = now + 1_800

        let events = NextActionEngine().events(from: snap)
        XCTAssertEqual(events.map(\.category), [.npcLoot, .energy])
        XCTAssertEqual(events.first?.title, "Leslie · Loot IV")
        XCTAssertEqual(events.first?.eta, 900)
        XCTAssertEqual(NextActionCategory.npcLoot.label, "NPC loot")
        XCTAssertEqual(NextActionCategory.npcLoot.systemImage, "target")

        let hiddenEvents = NextActionEngine().events(from: snap, hidden: [.npcLoot])
        XCTAssertEqual(hiddenEvents.map(\.category), [.energy])
    }

    func testAppStateNextEventsUpdatesWhenNPCLootSnapshotChanges() {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(Self.baseNow)))
        let appState = AppState(session: NPCLootMockSession(), defaults: .createMockDefaults(), time: clock)
        appState.npcLoot.setEnabled(true)

        let snapshot = NPCLootSnapshot(
            provider: .lootRangers,
            fetchedAt: clock.now,
            feedTimestamp: Self.baseNow,
            npcs: [
                NPCLootEntry(id: 15, name: "Leslie", hospOut: Self.baseNow - 11_700, inNextAttack: true, clear: 0),
            ],
            lootRangers: LootRangersSchedule(attackAt: Self.baseNow + 600, order: [15], reason: nil)
        )
        appState.npcLoot.adoptSnapshotForTesting(snapshot)

        let events = appState.nextEvents(now: clock.now)
        XCTAssertEqual(events.first?.category, .npcLoot)
        XCTAssertEqual(events.first?.title, "Loot Rangers attack")
        XCTAssertEqual(events.first?.eta, 600)
    }

    // MARK: - Advance Notifications, Deep-Link URLs & Deduplication

    func testScheduledContentEmbedsPerNPCAttackURL() {
        let attackURL = TornLink.attack(4)
        let content = NotificationManager.scheduledContent(
            title: "Duke · Loot Level IV in 6m",
            body: "Duke reaches Loot Level IV in 6 minutes.",
            type: .npcLoot,
            url: attackURL,
            sound: .default
        )

        XCTAssertEqual(content.categoryIdentifier, NotificationType.npcLoot.rawValue)
        XCTAssertEqual(content.userInfo["customURL"] as? String, attackURL.absoluteString)
        XCTAssertEqual(NotificationType.npcLoot.url, TornLink.hospital)
        XCTAssertEqual(NotificationType.lootRangers.url, TornLink.hospital)
    }

    func testAdvanceNPCLootAlertsScheduleDeduplicateAndCancelCleanly() {
        let defaults = UserDefaults.createMockDefaults()
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(Self.baseNow)))
        let notifier = RecordingNotifier()
        let appState = AppState(
            session: NPCLootMockSession(),
            defaults: defaults,
            time: clock,
            notifier: notifier,
            hydratePersistedStateSynchronously: true
        )

        appState.npcLoot.setEnabled(true)
        appState.alertPreferences.masterEnabled = true
        appState.alertPreferences.npcLootLevel4Enabled = true
        appState.alertPreferences.npcLootLevel5Enabled = true
        appState.alertPreferences.lootRangersEnabled = true
        appState.alertPreferences.npcLootLeadMinutes = 6

        // Leslie reaches Level IV in 14m (+840s) and Level V in 254m; Loot Rangers attack in 18m (+1080s).
        let leslieHospOut = Self.baseNow - 11_760
        let snapshot = NPCLootSnapshot(
            provider: .lootRangers,
            fetchedAt: clock.now,
            feedTimestamp: Self.baseNow,
            npcs: [
                NPCLootEntry(id: 15, name: "Leslie", hospOut: leslieHospOut, inNextAttack: true, clear: 0),
            ],
            lootRangers: LootRangersSchedule(attackAt: Self.baseNow + 1_080, order: [15], reason: nil)
        )

        appState.npcLoot.adoptSnapshotForTesting(snapshot)

        XCTAssertEqual(notifier.scheduledEntries.count, 3)
        let level4Entry = notifier.scheduledEntries.first { $0.identifier == "npcLoot.15.4" }
        XCTAssertEqual(level4Entry?.type, .npcLoot)
        XCTAssertEqual(level4Entry?.url, TornLink.attack(15))
        XCTAssertEqual(
            level4Entry?.date.timeIntervalSince1970,
            TimeInterval(leslieHospOut + 12_600 - 360)
        )

        let rangersEntry = notifier.scheduledEntries.first { $0.identifier == "lootRangers" }
        XCTAssertEqual(rangersEntry?.type, .lootRangers)
        XCTAssertEqual(rangersEntry?.url, TornLink.attack(15))
        XCTAssertEqual(
            rangersEntry?.date.timeIntervalSince1970,
            TimeInterval(Self.baseNow + 1_080 - 360)
        )

        // Repeated snapshot sync must deduplicate via NotificationCoordinator.
        appState.syncScheduledNPCLootNotifications()
        XCTAssertEqual(notifier.scheduledEntries.count, 3)

        // Changing lead time to 10m re-schedules with updated fire times.
        appState.alertPreferences.npcLootLeadMinutes = 10
        XCTAssertEqual(notifier.scheduledEntries.count, 6)

        // Simulated restart with same UserDefaults must not duplicate already-scheduled epochs.
        let relaunchedNotifier = RecordingNotifier()
        let relaunched = AppState(
            session: NPCLootMockSession(),
            defaults: defaults,
            time: clock,
            notifier: relaunchedNotifier,
            hydratePersistedStateSynchronously: true
        )
        relaunched.npcLoot.adoptSnapshotForTesting(snapshot)
        XCTAssertTrue(relaunchedNotifier.scheduledEntries.isEmpty)

        // Disabling NPC loot alerts cancels pending identifiers.
        appState.alertPreferences.npcLootLevel4Enabled = false
        appState.alertPreferences.npcLootLevel5Enabled = false
        appState.alertPreferences.lootRangersEnabled = false
        XCTAssertTrue(notifier.cancelled.flatMap { $0 }.contains("npcLoot.15.4"))
        XCTAssertTrue(notifier.cancelled.flatMap { $0 }.contains("lootRangers"))
    }

    func testPendingNPCLootAlertsStayCancellableAfterRelaunchAndRescheduleAfterReset() {
        let defaults = UserDefaults.createMockDefaults()
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(Self.baseNow)))
        let snapshot = NPCLootSnapshot(
            provider: .lootRangers,
            fetchedAt: clock.now,
            feedTimestamp: Self.baseNow,
            npcs: [NPCLootEntry(id: 15, name: "Leslie", hospOut: Self.baseNow - 11_760, inNextAttack: true, clear: 0)],
            lootRangers: nil
        )
        func makeApp(_ notifier: RecordingNotifier) -> AppState {
            AppState(session: NPCLootMockSession(), defaults: defaults, time: clock,
                     notifier: notifier, hydratePersistedStateSynchronously: true)
        }

        let first = makeApp(RecordingNotifier())
        first.npcLoot.setEnabled(true)
        first.alertPreferences.masterEnabled = true
        first.alertPreferences.npcLootLevel4Enabled = true
        first.npcLoot.adoptSnapshotForTesting(snapshot)

        let notifier = RecordingNotifier()
        let relaunched = makeApp(notifier)
        relaunched.notifications.resetForAccountChange()
        XCTAssertTrue(notifier.cancelled.flatMap { $0 }.contains("npcLoot.15.4"))
        relaunched.npcLoot.adoptSnapshotForTesting(snapshot)
        XCTAssertEqual(notifier.scheduledEntries.map(\.identifier), ["npcLoot.15.4"])

        let afterSecondRelaunch = RecordingNotifier()
        let again = makeApp(afterSecondRelaunch)
        again.alertPreferences.npcLootLevel4Enabled = false
        XCTAssertTrue(afterSecondRelaunch.cancelled.flatMap { $0 }.contains("npcLoot.15.4"))
    }

    func testAlertPreferencesTolerantDecodingAndLeadTimeValidation() throws {
        let legacyJSON = Data("{\"masterEnabled\": true}".utf8)
        let decoded = try JSONDecoder().decode(AlertPreferences.self, from: legacyJSON)
        XCTAssertFalse(decoded.npcLootLevel4Enabled)
        XCTAssertFalse(decoded.npcLootLevel5Enabled)
        XCTAssertFalse(decoded.lootRangersEnabled)
        XCTAssertEqual(decoded.npcLootLeadMinutes, 6)
        XCTAssertFalse(decoded.hasAnyNPCLootAlertEnabled)

        let invalidLeadJSON = Data("{\"npcLootLevel4Enabled\": true, \"npcLootLeadMinutes\": 99}".utf8)
        let normalized = try JSONDecoder().decode(AlertPreferences.self, from: invalidLeadJSON)
        XCTAssertTrue(normalized.npcLootLevel4Enabled)
        XCTAssertEqual(normalized.npcLootLeadMinutes, 6)
        XCTAssertEqual(normalized.effectiveNPCLootLeadMinutes, 6)
        XCTAssertTrue(normalized.hasAnyNPCLootAlertEnabled)
    }

    func testNotificationCoordinatorNPCLootAlertKeysAreDistinct() {
        let coord = NotificationCoordinator(defaults: .createMockDefaults())
        let l4Key = AlertKey.npcLoot(npcID: 4, level: 4)
        let l5Key = AlertKey.npcLoot(npcID: 4, level: 5)
        let rangersKey = AlertKey.lootRangers

        XCTAssertNotEqual(l4Key, l5Key)
        XCTAssertNotEqual(l4Key, rangersKey)
        XCTAssertTrue(coord.shouldFireOnce(l4Key, epoch: "1700012600:6:default"))
        XCTAssertFalse(coord.shouldFireOnce(l4Key, epoch: "1700012600:6:default"))
        XCTAssertTrue(coord.shouldFireOnce(l5Key, epoch: "1700027000:6:default"))
        XCTAssertTrue(coord.shouldFireOnce(rangersKey, epoch: "1700051100:4,15:6:default"))
    }
}

private actor NPCLootFetchGate {
    private var entered = false
    private var released = false
    private var enterWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            enterWaiter = continuation
        }
    }

    func waitForRelease() async {
        entered = true
        enterWaiter?.resume()
        enterWaiter = nil
        if released { return }
        await withCheckedContinuation { continuation in
            releaseWaiter = continuation
        }
    }

    func release() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}
