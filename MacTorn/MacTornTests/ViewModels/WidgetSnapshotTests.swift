import XCTest
@testable import MacTorn

@MainActor
final class WidgetSnapshotTests: XCTestCase {
    func testPublicationCoalescesBurstAndKeepsFreshness() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writes = LockedBox(0)
        let app = AppState(defaults: .createMockDefaults())
        app.widgetStore = WidgetSnapshotStore(directory: directory, onWrite: {
            writes.withLock { $0 += 1 }
        })
        app.player.data = try JSONDecoder().decode(TornResponse.self, from: Data("{}".utf8))
        var reloads = 0
        app.reloadWidgetTimelines = { reloads += 1 }
        app.publishWidgets()
        app.publishWidgets()
        app.player.lastFetchTime = Date(timeIntervalSince1970: 1000)
        app.publishWidgets()
        await app.widgetPublicationTask?.value
        XCTAssertEqual(writes.current, 1)
        XCTAssertEqual(reloads, 1)
        XCTAssertEqual(app.widgetStore?.read()?.updatedAt, app.player.lastFetchTime)

        // Unchanged displayed content under the 240-second heartbeat skips disk writes and reloads.
        app.player.lastFetchTime = Date(timeIntervalSince1970: 1100)
        app.publishWidgets()
        await app.widgetPublicationTask?.value
        XCTAssertEqual(writes.current, 1, "Unchanged snapshot under 240s must not write to disk")
        XCTAssertEqual(reloads, 1, "Unchanged snapshot under 240s must not reload widgets")
        XCTAssertEqual(app.widgetStore?.read()?.updatedAt, Date(timeIntervalSince1970: 1000))

        app.player.lastFetchTime = Date(timeIntervalSince1970: 1239)
        app.publishWidgets()
        await app.widgetPublicationTask?.value
        XCTAssertEqual(writes.current, 1)
        XCTAssertEqual(reloads, 1)

        // At 240 seconds (>= freshnessHeartbeat, < 300s staleAfter), a freshness heartbeat publishes.
        app.player.lastFetchTime = Date(timeIntervalSince1970: 1240)
        app.publishWidgets()
        await app.widgetPublicationTask?.value
        XCTAssertEqual(writes.current, 2, "Freshness heartbeat at 240s must write before 300s staleness")
        XCTAssertEqual(reloads, 2, "Freshness heartbeat at 240s must reload widgets")
        XCTAssertEqual(app.widgetStore?.read()?.updatedAt, Date(timeIntervalSince1970: 1240))
    }

    func testAccountResetCancelsQueuedWidgetWrite() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writes = LockedBox(0)
        let app = AppState(defaults: .createMockDefaults())
        app.widgetStore = WidgetSnapshotStore(directory: directory, onWrite: {
            writes.withLock { $0 += 1 }
        })
        app.player.data = try JSONDecoder().decode(TornResponse.self, from: Data("{}".utf8))
        var reloads = 0
        app.reloadWidgetTimelines = { reloads += 1 }
        app.publishWidgets()
        let pending = app.widgetPublicationTask
        app.resetAccountScopedState()
        await pending?.value
        await app.widgetClearTask?.value
        XCTAssertEqual(writes.current, 0, "Queued write should be cancelled before touching disk")
        XCTAssertNil(app.widgetStore?.read())
        XCTAssertNil(app.widgetPublicationTask)
        XCTAssertEqual(reloads, 1, "Only the reset should reload widgets")
    }

    func testAccountResetDuringInFlightWriteDeletesFileAndReloadsOnlyOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let writeStarted = DispatchSemaphore(value: 0)
        let allowWriteToFinish = DispatchSemaphore(value: 0)
        defer { allowWriteToFinish.signal() }

        let app = AppState(defaults: .createMockDefaults())
        app.widgetStore = WidgetSnapshotStore(directory: directory, onWrite: {
            writeStarted.signal()
            allowWriteToFinish.wait()
        })
        app.player.data = try JSONDecoder().decode(TornResponse.self, from: Data("{}".utf8))
        var reloads = 0
        app.reloadWidgetTimelines = { reloads += 1 }

        app.publishWidgets()
        let pending = app.widgetPublicationTask
        await Task.detached { writeStarted.wait() }.value

        // Write is now actively in flight on the background actor; reset must win.
        app.resetAccountScopedState()
        allowWriteToFinish.signal()

        await pending?.value
        await app.widgetClearTask?.value
        XCTAssertNil(app.widgetStore?.read(), "Cleared widget file must never be overwritten by an older in-flight write")
        XCTAssertNil(app.widgetPublicationTask)
        XCTAssertEqual(reloads, 1, "Only the reset reload should fire when an in-flight write is superseded")
    }

    func testStoreWriteAndClearExecuteOffMainThread() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let writeMainThreadFlags = LockedBox<[Bool]>([])
        let clearMainThreadFlags = LockedBox<[Bool]>([])
        let store = WidgetSnapshotStore(
            directory: directory,
            onWrite: { writeMainThreadFlags.withLock { $0.append(Thread.isMainThread) } },
            onClear: { clearMainThreadFlags.withLock { $0.append(Thread.isMainThread) } }
        )

        try await store.write(.preview)
        try await store.clear()

        XCTAssertEqual(writeMainThreadFlags.current, [false], "WidgetSnapshotStore.write(_:) must run off the main thread")
        XCTAssertEqual(clearMainThreadFlags.current, [false], "WidgetSnapshotStore.clear() must run off the main thread")
    }

    func testDisplayedFieldChangesPublishImmediately() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let writes = LockedBox(0)
        let app = AppState(defaults: .createMockDefaults(), time: clock)
        app.widgetStore = WidgetSnapshotStore(directory: directory, onWrite: {
            writes.withLock { $0 += 1 }
        })
        var reloads = 0
        app.reloadWidgetTimelines = { reloads += 1 }

        app.player.lastFetchTime = clock.now
        app.player.data = try JSONDecoder().decode(TornResponse.self, from: Data("""
        {
          "energy":{"current":100,"maximum":150,"fulltime":0},
          "nerve":{"current":40,"maximum":60,"fulltime":0},
          "happy":{"current":4000,"maximum":5000,"fulltime":0},
          "life":{"current":3500,"maximum":4000,"fulltime":0},
          "status":{"description":"Okay","state":"Okay","until":0},
          "travel":{"destination":"Torn","timestamp":0,"departed":0,"time_left":0}
        }
        """.utf8))
        app.player.education = EducationStatus(complete: [], current: CurrentEducation(id: 1, until: 1_700_005_000))

        app.publishWidgets()
        await app.widgetPublicationTask?.value
        XCTAssertEqual(writes.current, 1)
        XCTAssertEqual(reloads, 1)

        // Changing hidden next-action categories changes displayed events and publishes immediately.
        clock.advance(10)
        app.player.lastFetchTime = clock.now
        app.hiddenNextActionCategories = [.education]
        await app.widgetPublicationTask?.value
        XCTAssertEqual(writes.current, 2)
        XCTAssertEqual(reloads, 2)
        XCTAssertTrue(app.widgetStore?.read()?.events.isEmpty == true)

        // Changing a displayed meter value publishes immediately even well under 240s.
        clock.advance(15)
        app.player.lastFetchTime = clock.now
        app.player.data = try JSONDecoder().decode(TornResponse.self, from: Data("""
        {
          "energy":{"current":110,"maximum":150,"fulltime":0},
          "nerve":{"current":40,"maximum":60,"fulltime":0},
          "happy":{"current":4000,"maximum":5000,"fulltime":0},
          "life":{"current":3500,"maximum":4000,"fulltime":0},
          "status":{"description":"Okay","state":"Okay","until":0},
          "travel":{"destination":"Torn","timestamp":0,"departed":0,"time_left":0}
        }
        """.utf8))
        app.publishWidgets()
        await app.widgetPublicationTask?.value
        XCTAssertEqual(writes.current, 3)
        XCTAssertEqual(reloads, 3)
        XCTAssertEqual(app.widgetStore?.read()?.meters.first(where: { $0.kind == .energy })?.current, 110)
    }

    func testSinglePollCycleWithFastV2AndVirusPublishesAtMostOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let session = WidgetPollRoutingSession(
            userV2DelayNanoseconds: 130_000_000,
            energyProvider: { _ in 120 },
            clock: clock
        )
        let writes = LockedBox(0)
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(connected: true),
            defaults: .createMockDefaults(),
            time: clock
        )
        app.apiKey = "poll-coalesce-\(UUID().uuidString)"
        app.requester.testKeyInfo = .testFixture(factionID: nil)
        app.widgetStore = WidgetSnapshotStore(directory: directory, onWrite: {
            writes.withLock { $0 += 1 }
        })
        var reloads = 0
        app.reloadWidgetTimelines = { reloads += 1 }

        XCTAssertTrue(app.fetchData())
        let finished = await eventually {
            session.userFastCount == 1 && session.userV2Count == 1 && session.virusCount == 1
        }
        XCTAssertTrue(finished, "Poll cycle must complete user.fast, user.v2, and user.virus")
        await settle(milliseconds: 50)
        await app.widgetPublicationTask?.value

        XCTAssertEqual(writes.current, 1, "Single poll with fast, slow v2 (>100ms), and virus must write at most once")
        XCTAssertEqual(reloads, 1, "Single poll with fast, slow v2 (>100ms), and virus must reload at most once")
        let snapshot = try XCTUnwrap(app.widgetStore?.read())
        XCTAssertEqual(snapshot.meters.first(where: { $0.kind == .energy })?.current, 120)
        XCTAssertTrue(snapshot.events.contains { $0.id == "education" }, "Snapshot must include user.v2 data")
        XCTAssertTrue(snapshot.events.contains { $0.id == "virus" }, "Snapshot must include user.virus data")
    }

    func testBeforeAndAfterTenPollIdleAndMixedRuns() async throws {
        // Baseline before fix: each poll published twice (once after user.fast and once after
        // user.v2 exceeding the 100ms window) with no content diffing -> 2 writes & 2 reloads/poll.
        let pollCount = 10
        let baselineWritesPerRun = pollCount * 2
        let baselineReloadsPerRun = pollCount * 2

        // 1) 10-poll idle run at 30s intervals (elapsed 0s..270s):
        // Poll 1 (t=0) writes initial snapshot; polls 2..8 (30s..210s) skip;
        // Poll 9 (t=240s) writes the freshness heartbeat; poll 10 (t=270s) skips.
        let idle = try await runSimulatedPollSequence(
            pollCount: pollCount,
            intervalSeconds: 30,
            energyForPoll: { _ in 150 }
        )
        XCTAssertEqual(idle.writes, 2, "10-poll idle run should write only initial + 240s heartbeat (baseline: \(baselineWritesPerRun))")
        XCTAssertEqual(idle.reloads, 2, "10-poll idle run should reload only initial + 240s heartbeat (baseline: \(baselineReloadsPerRun))")
        XCTAssertLessThanOrEqual(Double(idle.reloads) / Double(baselineReloadsPerRun), 0.1,
                                 "Idle reloads must drop by at least 90% compared to baseline")

        // 2) 10-poll mixed run at 30s intervals with 3 real state changes (polls 3, 6, 9):
        // Poll 1 (initial) + polls 3, 6, 9 (real energy changes) = 4 writes and 4 reloads.
        let mixed = try await runSimulatedPollSequence(
            pollCount: pollCount,
            intervalSeconds: 30,
            energyForPoll: { poll in
                switch poll {
                case 1...2: return 100
                case 3...5: return 110
                case 6...8: return 120
                default: return 130
                }
            }
        )
        XCTAssertEqual(mixed.writes, 4, "10-poll mixed run with 3 changes should write 4 times (baseline: \(baselineWritesPerRun))")
        XCTAssertEqual(mixed.reloads, 4, "10-poll mixed run with 3 changes should reload 4 times (baseline: \(baselineReloadsPerRun))")
        XCTAssertLessThan(mixed.writes, baselineWritesPerRun)
        XCTAssertLessThan(mixed.reloads, baselineReloadsPerRun)
    }

    private func runSimulatedPollSequence(
        pollCount: Int,
        intervalSeconds: TimeInterval,
        energyForPoll: @escaping @Sendable (Int) -> Int
    ) async throws -> (writes: Int, reloads: Int) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let session = WidgetPollRoutingSession(
            userV2DelayNanoseconds: 0,
            energyProvider: energyForPoll,
            clock: clock
        )
        let writes = LockedBox(0)
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(connected: true),
            defaults: .createMockDefaults(),
            time: clock
        )
        app.apiKey = "ten-poll-\(UUID().uuidString)"
        app.requester.testKeyInfo = .testFixture(factionID: nil)
        app.widgetStore = WidgetSnapshotStore(directory: directory, onWrite: {
            writes.withLock { $0 += 1 }
        })
        var reloads = 0
        app.reloadWidgetTimelines = { reloads += 1 }

        for poll in 1...pollCount {
            if poll > 1 { clock.advance(intervalSeconds) }
            XCTAssertTrue(app.fetchData(), "Poll \(poll) should start")
            let done = await eventually {
                session.userFastCount == poll && session.userV2Count == poll
            }
            XCTAssertTrue(done, "Poll \(poll) should finish user.fast and user.v2")
            await settle(milliseconds: 25)
            await app.widgetPublicationTask?.value
        }
        return (writes.current, reloads)
    }

    func testTimersConvertServerClockToLocalDates() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let app = AppState(defaults: .createMockDefaults(), time: clock)
        app.player.lastFetchTime = clock.now
        app.player.serverClock = ServerClock(offset: 90)
        app.player.data = try JSONDecoder().decode(TornResponse.self, from: Data("""
        {"travel":{"destination":"Japan","timestamp":1690,"departed":790,"time_left":600}}
        """.utf8))
        let snapshot = try XCTUnwrap(app.makeWidgetSnapshot())
        XCTAssertEqual(snapshot.arrival, Date(timeIntervalSince1970: 1600))
        XCTAssertEqual(snapshot.departure, Date(timeIntervalSince1970: 700))
        XCTAssertEqual(snapshot.events.first?.date, snapshot.arrival)
    }

    func testRelativeArrivalUsesFetchAnchorRatherThanPublishTime() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let app = AppState(defaults: .createMockDefaults(), time: clock)
        app.player.lastFetchTime = clock.now
        app.player.serverClock = ServerClock(offset: -90)
        app.player.data = try JSONDecoder().decode(TornResponse.self, from: Data("""
        {"travel":{"destination":"Torn","time_left":600}}
        """.utf8))
        clock.advance(100)
        XCTAssertEqual(app.makeWidgetSnapshot()?.arrival, Date(timeIntervalSince1970: 1600))
        XCTAssertEqual(app.makeWidgetSnapshot()?.updatedAt, Date(timeIntervalSince1970: 1000))
    }

    func testStoreRoundTripCorruptionAndAccountReset() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = WidgetSnapshotStore(directory: directory)
        XCTAssertNil(store.read())
        let sample = WidgetSnapshot.preview
        try await store.write(sample)
        XCTAssertEqual(store.read(), sample)
        let app = AppState(defaults: .createMockDefaults())
        app.widgetStore = store
        app.resetAccountScopedState()
        await app.widgetClearTask?.value
        XCTAssertNil(store.read())
        XCTAssertNil(app.makeWidgetSnapshot())
        try Data("broken".utf8).write(to: directory.appendingPathComponent("widget-snapshot.json"))
        XCTAssertNil(store.read())
        try await store.write(sample)
        XCTAssertEqual(store.read(), sample)
        app.apiKey = "different-test-key"
        await app.widgetClearTask?.value
        XCTAssertNil(store.read())
    }

    func testStalenessExpiredEventsAndClampedProgress() {
        let sample = WidgetSnapshot.preview
        XCTAssertFalse(sample.isStale(at: sample.updatedAt.addingTimeInterval(300)))
        XCTAssertTrue(sample.isStale(at: sample.updatedAt.addingTimeInterval(301)))
        XCTAssertTrue(sample.upcoming(at: sample.updatedAt.addingTimeInterval(10_000)).isEmpty)
        XCTAssertEqual(WidgetSnapshot.Meter(name: "Energy", current: 200, maximum: 150).fraction, 1)
        XCTAssertEqual(WidgetSnapshot.Meter(name: "Energy", current: -1, maximum: 0).fraction, 0)
    }

    func testSnapshotFromOlderBuildStillDecodes() throws {
        let json = """
        {"updatedAt":1000,"meters":[{"name":"Happy","current":1,"maximum":2}],"status":"Torn",
         "events":[{"id":"refills","title":"Refill","symbol":"drop.fill","date":900}]}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let snapshot = try decoder.decode(WidgetSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(snapshot.meters.first?.kind, .happy)
        XCTAssertEqual(snapshot.events.first?.persistsPastDate, false)
    }

    func testMissingContainerFailsExplicitly() async {
        let store = WidgetSnapshotStore(directory: nil)
        do {
            try await store.write(.preview)
            XCTFail("Expected write to throw when directory is nil")
        } catch {
            // Expected CocoaError(.fileNoSuchFile)
        }
        XCTAssertNil(store.read())
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.withLock { body(&value) }
    }

    var current: Value { lock.withLock { value } }
}

private final class WidgetPollRoutingSession: NetworkSession, @unchecked Sendable {
    private let lock = NSLock()
    private let userV2DelayNanoseconds: UInt64
    private let energyProvider: @Sendable (Int) -> Int
    private let clock: MutableTimeSource
    private var _userFastCount = 0
    private var _userV2Count = 0
    private var _virusCount = 0

    init(userV2DelayNanoseconds: UInt64,
         energyProvider: @escaping @Sendable (Int) -> Int,
         clock: MutableTimeSource) {
        self.userV2DelayNanoseconds = userV2DelayNanoseconds
        self.energyProvider = energyProvider
        self.clock = clock
    }

    var userFastCount: Int { lock.withLock { _userFastCount } }
    var userV2Count: Int { lock.withLock { _userV2Count } }
    var virusCount: Int { lock.withLock { _virusCount } }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url ?? URL(string: "https://api.torn.com")!
        let query = url.query ?? ""
        let jsonString: String

        if url.path == "/v2/user/virus" {
            lock.withLock { _virusCount += 1 }
            jsonString = """
            {"virus":{"item":{"id":100,"name":"Stealth Virus"},"until":1700009000}}
            """
        } else if url.path == "/v2/user" {
            if userV2DelayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: userV2DelayNanoseconds)
            }
            lock.withLock { _userV2Count += 1 }
            jsonString = """
            {
              "organizedCrime":null,
              "refills":{"energy":true,"nerve":true,"token":true,"special_count":0},
              "education":{"complete":[],"current":{"id":1,"until":1700005000}},
              "bounties":[],
              "notifications":{"messages":0,"events":0,"awards":0,"competition":0}
            }
            """
        } else if (url.path == "/user/" || url.path == "/user") && !query.contains("events") {
            let pollNumber = lock.withLock { () -> Int in
                _userFastCount += 1
                return _userFastCount
            }
            let energy = energyProvider(pollNumber)
            let serverTime = Int(clock.now.timeIntervalSince1970)
            jsonString = """
            {
              "energy":{"current":\(energy),"maximum":150,"fulltime":0},
              "nerve":{"current":60,"maximum":60,"fulltime":0},
              "happy":{"current":5000,"maximum":5000,"fulltime":0},
              "life":{"current":4000,"maximum":4000,"fulltime":0},
              "status":{"description":"Okay","state":"Okay","until":0},
              "travel":{"destination":"Torn","timestamp":0,"departed":0,"time_left":0},
              "server_time":\(serverTime)
            }
            """
        } else {
            jsonString = "{}"
        }

        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: nil
        )!
        return (Data(jsonString.utf8), response)
    }
}
