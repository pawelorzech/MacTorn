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

        let duke = try XCTUnwrap(snapshot.npcs.first { $0.id == 4 })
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
        XCTAssertEqual(snapshot.npcs.first { $0.id == 4 }?.name, "Duke")
        XCTAssertEqual(snapshot.npcs.first { $0.id == 15 }?.name, "Leslie")
        XCTAssertEqual(snapshot.npcs.first { $0.id == 99 }?.name, "NPC #99")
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
        XCTAssertNil(snapshot.npcs.first { $0.id == -5 })
        XCTAssertNil(snapshot.npcs.first { $0.id == 999_999_999 })
    }

    // MARK: - Loot Level Progression & Sorting

    func testLootLevelOffsetsAndTransitionsMatchTornSchedule() {
        let hospOut = 1_700_000_000
        let npc = NPCLootEntry(id: 4, name: "Duke", hospOut: hospOut, inNextAttack: true)

        XCTAssertEqual(npc.levelTimestamp(.level1), hospOut)
        XCTAssertEqual(npc.levelTimestamp(.level2), hospOut + 1_800)   // +30m
        XCTAssertEqual(npc.levelTimestamp(.level3), hospOut + 5_400)   // +90m
        XCTAssertEqual(npc.levelTimestamp(.level4), hospOut + 12_600)  // +210m
        XCTAssertEqual(npc.levelTimestamp(.level5), hospOut + 27_000)  // +450m

        XCTAssertEqual(npc.currentLevel(at: hospOut - 1), .hospital)
        XCTAssertEqual(npc.currentLevel(at: hospOut), .level1)
        XCTAssertEqual(npc.currentLevel(at: hospOut + 1_800), .level2)
        XCTAssertEqual(npc.currentLevel(at: hospOut + 5_400), .level3)
        XCTAssertEqual(npc.currentLevel(at: hospOut + 12_600), .level4)
        XCTAssertEqual(npc.currentLevel(at: hospOut + 27_000), .level5)
    }

    func testSortedNPCsPlacesReadyFirstThenCountingThenHospital() {
        let now = Self.baseNow
        let snapshot = NPCLootSnapshot(
            provider: .lootRangers,
            fetchedAt: Date(timeIntervalSince1970: TimeInterval(now)),
            feedTimestamp: now,
            npcs: [
                NPCLootEntry(id: 19, name: "Jimmy", hospOut: now + 600, inNextAttack: false),      // hospital
                NPCLootEntry(id: 15, name: "Leslie", hospOut: now - 5_000, inNextAttack: false),   // level II
                NPCLootEntry(id: 4, name: "Duke", hospOut: now - 13_000, inNextAttack: false),     // level IV
                NPCLootEntry(id: 10, name: "Scrooge", hospOut: now - 28_000, inNextAttack: false), // level V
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
                NPCLootEntry(id: 15, name: "Leslie", hospOut: Self.baseNow - 11_760, inNextAttack: true),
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
                NPCLootEntry(id: 15, name: "Leslie", hospOut: Self.baseNow - 11_700, inNextAttack: true),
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
                NPCLootEntry(id: 15, name: "Leslie", hospOut: leslieHospOut, inNextAttack: true),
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
            npcs: [NPCLootEntry(id: 15, name: "Leslie", hospOut: Self.baseNow - 11_760, inNextAttack: true)],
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

    func testPrePollSuppressionToggleAndSoundChangesCancelPersistedNPCLootAlerts() {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(Self.baseNow)))
        let snapshot = NPCLootSnapshot(
            provider: .lootRangers,
            fetchedAt: clock.now,
            feedTimestamp: Self.baseNow,
            npcs: [
                NPCLootEntry(id: 15, name: "Leslie", hospOut: Self.baseNow - 11_760, inNextAttack: true),
            ],
            lootRangers: LootRangersSchedule(attackAt: Self.baseNow + 1_080, order: [15], reason: nil)
        )
        let allIdentifiers: Set<String> = [
            NotificationSettingsStore.npcLootNotificationIdentifier(npcID: 15, level: .level4),
            NotificationSettingsStore.npcLootNotificationIdentifier(npcID: 15, level: .level5),
            NotificationSettingsStore.lootRangersNotificationIdentifier,
        ]

        func seedAndRelaunch() -> (appState: AppState, notifier: RecordingNotifier) {
            let defaults = UserDefaults.createMockDefaults()
            let seedNotifier = RecordingNotifier()
            let first = AppState(
                session: NPCLootMockSession(),
                connectivity: ControllableConnectivity(connected: false),
                defaults: defaults,
                time: clock,
                notifier: seedNotifier,
                hydratePersistedStateSynchronously: true
            )
            first.npcLoot.setEnabled(true)
            first.alertPreferences.masterEnabled = true
            first.alertPreferences.npcLootLevel4Enabled = true
            first.alertPreferences.npcLootLevel5Enabled = true
            first.alertPreferences.lootRangersEnabled = true
            first.alertPreferences.npcLootLeadMinutes = 6
            first.npcLoot.adoptSnapshotForTesting(snapshot)
            XCTAssertEqual(Set(seedNotifier.scheduled), allIdentifiers)

            let relaunchedNotifier = RecordingNotifier()
            let relaunched = AppState(
                session: NPCLootMockSession(),
                connectivity: ControllableConnectivity(connected: false),
                defaults: defaults,
                time: clock,
                notifier: relaunchedNotifier,
                hydratePersistedStateSynchronously: true
            )
            XCTAssertNil(relaunched.npcLoot.snapshot)
            return (relaunched, relaunchedNotifier)
        }

        // 1. Quick Mute before first feed fetch cancels persisted alerts; resuming + fetching reschedules them.
        do {
            let (appState, notifier) = seedAndRelaunch()
            appState.muteAlerts(for: .thirtyMinutes)
            XCTAssertEqual(Set(notifier.cancelled.flatMap { $0 }), allIdentifiers)

            appState.resumeAlerts()
            appState.npcLoot.adoptSnapshotForTesting(snapshot)
            XCTAssertEqual(Set(notifier.scheduled), allIdentifiers)
        }

        // 2. Quiet Hours before first feed fetch cancels persisted alerts.
        do {
            let (appState, notifier) = seedAndRelaunch()
            appState.alertPreferences.quietHoursEnabled = true
            XCTAssertEqual(Set(notifier.cancelled.flatMap { $0 }), allIdentifiers)
        }

        // 3. Disabling one NPC loot toggle before first feed fetch cancels persisted alerts; next fetch reschedules remaining.
        do {
            let (appState, notifier) = seedAndRelaunch()
            appState.alertPreferences.npcLootLevel4Enabled = false
            XCTAssertEqual(Set(notifier.cancelled.flatMap { $0 }), allIdentifiers)

            appState.npcLoot.adoptSnapshotForTesting(snapshot)
            let expectedRemaining = allIdentifiers.subtracting([
                NotificationSettingsStore.npcLootNotificationIdentifier(npcID: 15, level: .level4),
            ])
            XCTAssertEqual(Set(notifier.scheduled), expectedRemaining)
        }

        // 4. Silencing notification sound before first feed fetch cancels persisted alerts; next fetch reschedules with .none.
        do {
            let (appState, notifier) = seedAndRelaunch()
            appState.alertPreferences.sound = .none
            XCTAssertEqual(Set(notifier.cancelled.flatMap { $0 }), allIdentifiers)

            appState.npcLoot.adoptSnapshotForTesting(snapshot)
            XCTAssertEqual(Set(notifier.scheduled), allIdentifiers)
            XCTAssertTrue(notifier.scheduledEntries.allSatisfy { $0.sound == .none })
        }
    }

    func testAsyncStartupHydrationPreservesPersistedNPCLootAlertsBeforeFirstFetch() async {
        let defaults = UserDefaults.createMockDefaults()
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(Self.baseNow)))
        let snapshot = NPCLootSnapshot(
            provider: .lootRangers,
            fetchedAt: clock.now,
            feedTimestamp: Self.baseNow,
            npcs: [
                NPCLootEntry(id: 15, name: "Leslie", hospOut: Self.baseNow - 11_760, inNextAttack: true),
            ],
            lootRangers: LootRangersSchedule(attackAt: Self.baseNow + 1_080, order: [15], reason: nil)
        )

        let seedNotifier = RecordingNotifier()
        let first = AppState(
            session: NPCLootMockSession(),
            connectivity: ControllableConnectivity(connected: false),
            defaults: defaults,
            time: clock,
            notifier: seedNotifier,
            hydratePersistedStateSynchronously: true
        )
        first.npcLoot.setEnabled(true)
        first.alertPreferences.masterEnabled = true
        first.alertPreferences.npcLootLevel4Enabled = true
        first.alertPreferences.lootRangersEnabled = true
        first.alertPreferences.npcLootLeadMinutes = 10
        first.alertPreferences.sound = .ping
        first.npcLoot.adoptSnapshotForTesting(snapshot)
        let expectedIDs: Set<String> = [
            NotificationSettingsStore.npcLootNotificationIdentifier(npcID: 15, level: .level4),
            NotificationSettingsStore.lootRangersNotificationIdentifier,
        ]
        XCTAssertEqual(Set(seedNotifier.scheduled), expectedIDs)

        let relaunchedNotifier = RecordingNotifier()
        let relaunched = AppState(
            session: NPCLootMockSession(),
            connectivity: ControllableConnectivity(connected: false),
            defaults: defaults,
            time: clock,
            notifier: relaunchedNotifier,
            hydratePersistedStateSynchronously: false
        )
        await relaunched.waitForHydration()

        XCTAssertTrue(relaunched.alertPreferences.npcLootLevel4Enabled)
        XCTAssertTrue(relaunched.alertPreferences.lootRangersEnabled)
        XCTAssertEqual(relaunched.alertPreferences.npcLootLeadMinutes, 10)
        XCTAssertTrue(
            relaunchedNotifier.cancelled.isEmpty,
            "async startup hydration must not cancel persisted NPC loot alerts before a feed fetch completes"
        )

        // When the same snapshot is fetched later, persisted dedup epochs prevent duplicate scheduling.
        relaunched.npcLoot.adoptSnapshotForTesting(snapshot)
        XCTAssertTrue(relaunchedNotifier.scheduledEntries.isEmpty)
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

    // MARK: - Board Transition Schedule & Refresh Gate

    func testTransitionTimestampsEmitSortedDeduplicatedFutureBoundariesAndOmitInvalidOrPast() {
        let now = Self.baseNow
        // Jimmy: in hospital, releases at now + 600 -> all 5 boundaries (hospOut + L2..L5) are in the future.
        let jimmy = NPCLootEntry(id: 19, name: "Jimmy", hospOut: now + 600, inNextAttack: true)
        // Leslie: at Level III (hospOut = now - 6_000) -> only L4 (+6_600) and L5 (+21_000) are in the future.
        let leslie = NPCLootEntry(id: 15, name: "Leslie", hospOut: now - 6_000, inNextAttack: true)
        // Duplicate of Jimmy's hospOut to verify deduplication.
        let tiny = NPCLootEntry(id: 21, name: "Tiny", hospOut: now + 600, inNextAttack: false)
        // Scrooge: already at Level V -> zero future boundaries.
        let scrooge = NPCLootEntry(id: 10, name: "Scrooge", hospOut: now - 30_000, inNextAttack: false)
        // Invalid timestamps: zero, negative, and exceeding maxTimestamp -> omitted.
        let zeroHosp = NPCLootEntry(id: 100, name: "Zero", hospOut: 0, inNextAttack: false)
        let negativeHosp = NPCLootEntry(id: 101, name: "Negative", hospOut: -50, inNextAttack: false)
        let overflowHosp = NPCLootEntry(
            id: 102,
            name: "Overflow",
            hospOut: NPCLootLimits.maxTimestamp + 1,
            inNextAttack: false
        )

        let rangersAttackAt = now + 2_000
        let snapshot = NPCLootSnapshot(
            provider: .lootRangers,
            fetchedAt: Date(timeIntervalSince1970: TimeInterval(now)),
            feedTimestamp: now,
            npcs: [jimmy, leslie, tiny, scrooge, zeroHosp, negativeHosp, overflowHosp],
            lootRangers: LootRangersSchedule(attackAt: rangersAttackAt, order: [15, 19], reason: nil)
        )

        let expected: [Int] = [
            jimmy.hospOut,                  // now + 600
            rangersAttackAt,                // now + 2_000
            jimmy.levelTimestamp(.level2),  // now + 2_400
            jimmy.levelTimestamp(.level3),  // now + 6_000
            leslie.levelTimestamp(.level4), // now + 6_600
            jimmy.levelTimestamp(.level4),  // now + 13_200
            leslie.levelTimestamp(.level5), // now + 21_000
            jimmy.levelTimestamp(.level5),  // now + 27_600
        ]
        XCTAssertEqual(snapshot.transitionTimestamps(after: now), expected)

        // Past or empty-order Loot Rangers schedules must be omitted.
        let pastRangers = NPCLootSnapshot(
            provider: .lootRangers,
            fetchedAt: Date(timeIntervalSince1970: TimeInterval(now)),
            feedTimestamp: now,
            npcs: [scrooge],
            lootRangers: LootRangersSchedule(attackAt: now, order: [10], reason: nil)
        )
        XCTAssertTrue(pastRangers.transitionTimestamps(after: now).isEmpty)

        let emptyOrderRangers = NPCLootSnapshot(
            provider: .lootRangers,
            fetchedAt: Date(timeIntervalSince1970: TimeInterval(now)),
            feedTimestamp: now,
            npcs: [scrooge],
            lootRangers: LootRangersSchedule(attackAt: now + 900, order: [], reason: "No attack")
        )
        XCTAssertTrue(emptyOrderRangers.transitionTimestamps(after: now).isEmpty)
    }

    func testBoardScheduleDatesAnchorsAtNowAndAppliesServerClockSkew() {
        let localNow = Date(timeIntervalSince1970: TimeInterval(Self.baseNow))
        let clock = ServerClock(offset: 45)
        let serverNow = clock.serverUnix(localNow)
        let npc = NPCLootEntry(id: 4, name: "Duke", hospOut: serverNow + 120, inNextAttack: true)
        let snapshot = NPCLootSnapshot(
            provider: .lootRangers,
            fetchedAt: localNow,
            feedTimestamp: serverNow,
            npcs: [npc],
            lootRangers: LootRangersSchedule(attackAt: serverNow + 300, order: [4], reason: nil)
        )

        let dates = snapshot.boardScheduleDates(serverClock: clock, now: localNow)
        XCTAssertEqual(dates.first, localNow)
        XCTAssertEqual(dates.count, 7) // anchor + hospOut + attackAt + L2..L5
        XCTAssertEqual(dates[1], clock.localDate(forServerTimestamp: serverNow + 120))
        XCTAssertEqual(dates[2], clock.localDate(forServerTimestamp: serverNow + 300))
        XCTAssertEqual(dates.last, clock.localDate(forServerTimestamp: npc.levelTimestamp(.level5)))
    }

    func testCountdownTargetAndBoardOrderingAdvanceAcrossBoundariesWithoutNetworkRefresh() {
        let hospOut = Self.baseNow + 600
        let jimmy = NPCLootEntry(id: 19, name: "Jimmy", hospOut: hospOut, inNextAttack: true)
        let leslie = NPCLootEntry(id: 15, name: "Leslie", hospOut: hospOut - 5_000, inNextAttack: true)
        let attackAt = hospOut + 100
        let snapshot = NPCLootSnapshot(
            provider: .lootRangers,
            fetchedAt: Date(timeIntervalSince1970: TimeInterval(Self.baseNow)),
            feedTimestamp: Self.baseNow,
            npcs: [jimmy, leslie],
            lootRangers: LootRangersSchedule(attackAt: attackAt, order: [15, 19], reason: nil)
        )

        // Before hospital release: hospital target is hospOut, Attack button hidden.
        XCTAssertEqual(jimmy.currentLevel(at: hospOut - 1), .hospital)
        XCTAssertEqual(jimmy.countdownTarget(at: hospOut - 1), hospOut)

        // At hospital release: enters Level I, Attack button visible, target advances to Level IV.
        XCTAssertEqual(jimmy.currentLevel(at: hospOut), .level1)
        XCTAssertEqual(jimmy.countdownTarget(at: hospOut), jimmy.levelTimestamp(.level4))

        // At Loot Rangers start time: upcoming schedule expires.
        XCTAssertTrue(snapshot.lootRangers?.isUpcoming(at: attackAt - 1) == true)
        XCTAssertFalse(snapshot.lootRangers?.isUpcoming(at: attackAt) == true)

        // Just before Level IV: Level III still targets Level IV.
        let level4TS = jimmy.levelTimestamp(.level4)
        XCTAssertEqual(jimmy.currentLevel(at: level4TS - 1), .level3)
        XCTAssertEqual(jimmy.countdownTarget(at: level4TS - 1), level4TS)

        // At Level IV: ready, target advances to Level V, and NPC is in top ready bucket.
        XCTAssertEqual(jimmy.currentLevel(at: level4TS), .level4)
        XCTAssertGreaterThanOrEqual(jimmy.currentLevel(at: level4TS), .level4)
        XCTAssertEqual(jimmy.countdownTarget(at: level4TS), jimmy.levelTimestamp(.level5))

        // Promoting a newly ready NPC above a non-ready NPC on the exact Level IV boundary.
        let level4Leslie = leslie.levelTimestamp(.level4)
        let beforeReadySnapshot = NPCLootSnapshot(
            provider: .lootRangers,
            fetchedAt: Date(timeIntervalSince1970: TimeInterval(Self.baseNow)),
            feedTimestamp: Self.baseNow,
            npcs: [
                NPCLootEntry(id: 4, name: "Duke", hospOut: leslie.hospOut + 100, inNextAttack: false),
                leslie,
            ],
            lootRangers: nil
        )
        XCTAssertEqual(beforeReadySnapshot.sortedNPCs(at: level4Leslie).first?.id, leslie.id)
        XCTAssertGreaterThanOrEqual(leslie.currentLevel(at: level4Leslie), .level4)
        XCTAssertLessThan(beforeReadySnapshot.npcs.first { $0.id == 4 }!.currentLevel(at: level4Leslie), .level4)

        // At Level V: no further countdown target.
        let level5TS = jimmy.levelTimestamp(.level5)
        XCTAssertEqual(jimmy.currentLevel(at: level5TS), .level5)
        XCTAssertNil(jimmy.countdownTarget(at: level5TS))
    }

    func testStoreRefreshGateDateTracksCooldownBackoffAndReEnablesAtGate() async {
        let start = Date(timeIntervalSince1970: TimeInterval(Self.baseNow))
        let clock = MutableTimeSource(start)
        let session = NPCLootMockSession()
        session.setError(for: "api.lzpt.io", error: MockNetworkError.connectionFailed)
        session.setError(for: "yata.yt", error: MockNetworkError.connectionFailed)

        let store = NPCLootStore(session: session, defaults: .createMockDefaults(), time: clock)
        store.setEnabled(true)
        XCTAssertNil(store.refreshGateDate)
        XCTAssertTrue(store.canRefresh(at: start))

        // First failure sets 120s backoff gate.
        await store.refreshIfDue(isConnected: true)
        let backoffGate = start.addingTimeInterval(120)
        XCTAssertEqual(store.refreshGateDate, backoffGate)
        XCTAssertFalse(store.canRefresh(at: backoffGate.addingTimeInterval(-1)))
        XCTAssertEqual(store.secondsUntilNextRefresh(at: backoffGate.addingTimeInterval(-1)), 1)
        XCTAssertTrue(store.canRefresh(at: backoffGate))
        XCTAssertEqual(store.secondsUntilNextRefresh(at: backoffGate), 0)

        // Recovery resets gate to standard 60s cooldown.
        clock.advance(120)
        session.setResponse(for: "api.lzpt.io", statusCode: 200, body: Self.sampleLootRangersPayload)
        await store.refreshIfDue(isConnected: true)
        let cooldownGate = clock.now.addingTimeInterval(NPCLootStore.minimumRefreshCooldown)
        XCTAssertEqual(store.refreshGateDate, cooldownGate)
        XCTAssertFalse(store.canRefresh(at: cooldownGate.addingTimeInterval(-1)))
        XCTAssertTrue(store.canRefresh(at: cooldownGate))
    }

    func testRefreshPresentationScheduleDatesTooltipsAndEmptyStateCopy() {
        let now = Date(timeIntervalSince1970: TimeInterval(Self.baseNow))

        // Idle or expired gates emit only [now] (zero idle polling).
        XCTAssertEqual(NPCLootRefreshPresentation.scheduleDates(gateDate: nil, now: now), [now])
        XCTAssertEqual(NPCLootRefreshPresentation.scheduleDates(gateDate: now, now: now), [now])
        XCTAssertEqual(
            NPCLootRefreshPresentation.scheduleDates(gateDate: now.addingTimeInterval(-10), now: now),
            [now]
        )

        // 120s backoff emits anchor, 1m boundary (now + 60s), final 59s, and exact gateDate.
        let gate120 = now.addingTimeInterval(120)
        let dates120 = NPCLootRefreshPresentation.scheduleDates(gateDate: gate120, now: now)
        XCTAssertEqual(dates120.first, now)
        XCTAssertEqual(dates120[1], now.addingTimeInterval(60))
        XCTAssertEqual(dates120[2], now.addingTimeInterval(61))
        XCTAssertEqual(dates120.last, gate120)
        XCTAssertEqual(dates120.count, 62)

        // Duration formatting.
        XCTAssertEqual(NPCLootRefreshPresentation.formatWaitDuration(45), "45s")
        XCTAssertEqual(NPCLootRefreshPresentation.formatWaitDuration(60), "1m")
        XCTAssertEqual(NPCLootRefreshPresentation.formatWaitDuration(61), "2m")
        XCTAssertEqual(NPCLootRefreshPresentation.formatWaitDuration(1_800), "30m")

        // Tooltips across offline, cooldown, backoff, and ready states.
        XCTAssertEqual(
            NPCLootRefreshPresentation.helpText(isConnected: false, remainingSeconds: 0, consecutiveFailures: 0),
            "No internet connection"
        )
        XCTAssertEqual(
            NPCLootRefreshPresentation.helpText(isConnected: true, remainingSeconds: 45, consecutiveFailures: 0),
            "Refresh available in 45s"
        )
        XCTAssertEqual(
            NPCLootRefreshPresentation.helpText(isConnected: true, remainingSeconds: 120, consecutiveFailures: 1),
            "Retry available in 2m"
        )
        XCTAssertEqual(
            NPCLootRefreshPresentation.helpText(isConnected: true, remainingSeconds: 0, consecutiveFailures: 0),
            "Refresh NPC loot timers"
        )

        // Empty state detail copy explains offline/wait when gated and prompts refresh only when ready.
        XCTAssertTrue(
            NPCLootRefreshPresentation.emptyStateDetail(
                isConnected: false,
                remainingSeconds: 0,
                consecutiveFailures: 0
            ).contains("No internet connection")
        )
        XCTAssertTrue(
            NPCLootRefreshPresentation.emptyStateDetail(
                isConnected: true,
                remainingSeconds: 120,
                consecutiveFailures: 1
            ).contains("2m")
        )
        XCTAssertEqual(
            NPCLootRefreshPresentation.emptyStateDetail(
                isConnected: true,
                remainingSeconds: 45,
                consecutiveFailures: 0
            ),
            "Refresh available in 45s."
        )
        XCTAssertEqual(
            NPCLootRefreshPresentation.emptyStateDetail(
                isConnected: true,
                remainingSeconds: 0,
                consecutiveFailures: 0
            ),
            "Refresh to check Loot Rangers and YATA loot timers."
        )
    }
}
