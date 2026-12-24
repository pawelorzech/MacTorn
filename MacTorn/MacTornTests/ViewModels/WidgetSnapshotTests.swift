import XCTest
@testable import MacTorn

@MainActor
final class WidgetSnapshotTests: XCTestCase {
    private final class WriteRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var writes = 0
        private var mainThreadWrites = 0
        private var offMainThreadWrites = 0

        @discardableResult
        func record(isMainThread: Bool) -> Int {
            lock.lock()
            defer { lock.unlock() }
            writes += 1
            if isMainThread {
                mainThreadWrites += 1
            } else {
                offMainThreadWrites += 1
            }
            return writes
        }

        var writeCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return writes
        }

        var mainThreadWriteCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return mainThreadWrites
        }

        var offMainThreadWriteCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return offMainThreadWrites
        }
    }

    func testPublicationCoalescesBurstAndKeepsFreshness() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = AppState(defaults: .createMockDefaults())
        app.widgetStore = WidgetSnapshotStore(directory: directory)
        app.player.data = try JSONDecoder().decode(TornResponse.self, from: Data("{}".utf8))
        let recorder = WriteRecorder()
        app.writeWidgetSnapshotToStore = { _, _, commit in
            recorder.record(isMainThread: Thread.isMainThread)
            return try commit()
        }
        var reloads = 0
        app.reloadWidgetTimelines = { reloads += 1 }
        app.publishWidgets()
        app.publishWidgets()
        app.player.lastFetchTime = Date(timeIntervalSince1970: 1000)
        app.publishWidgets()
        await app.widgetPublicationTask?.value
        XCTAssertEqual(reloads, 1)
        XCTAssertEqual(recorder.writeCount, 1)
        XCTAssertEqual(app.widgetStore?.read()?.updatedAt, Date(timeIntervalSince1970: 1000))

        // Unchanged snapshots inside the 90s freshness heartbeat skip disk writes and reloads.
        app.player.lastFetchTime = Date(timeIntervalSince1970: 1050)
        app.publishWidgets()
        await app.widgetPublicationTask?.value
        XCTAssertEqual(reloads, 1, "Unchanged snapshot within freshnessHeartbeat must skip reload")
        XCTAssertEqual(recorder.writeCount, 1, "Unchanged snapshot within freshnessHeartbeat must skip disk write")
        XCTAssertEqual(app.widgetStore?.read()?.updatedAt, Date(timeIntervalSince1970: 1000))

        app.player.lastFetchTime = Date(timeIntervalSince1970: 1089)
        app.publishWidgets()
        await app.widgetPublicationTask?.value
        XCTAssertEqual(reloads, 1)
        XCTAssertEqual(recorder.writeCount, 1)

        // Once the 90s freshness heartbeat elapses, unchanged snapshots publish a fresh updatedAt.
        app.player.lastFetchTime = Date(timeIntervalSince1970: 1000 + WidgetSnapshot.freshnessHeartbeat)
        app.publishWidgets()
        await app.widgetPublicationTask?.value
        XCTAssertEqual(reloads, 2, "Unchanged snapshot at freshnessHeartbeat must publish fresh updatedAt")
        XCTAssertEqual(recorder.writeCount, 2)
        XCTAssertEqual(app.widgetStore?.read()?.updatedAt, app.player.lastFetchTime)
    }

    func testHasSameContentIgnoresUpdatedAtAndDetectsContentChanges() {
        let base = WidgetSnapshot(
            updatedAt: Date(timeIntervalSince1970: 1000),
            meters: [.init(.energy, current: 100, maximum: 150)],
            status: "Traveling",
            destination: "Japan",
            departure: Date(timeIntervalSince1970: 500),
            arrival: Date(timeIntervalSince1970: 2000),
            events: [.init(id: "travel", title: "Landing", symbol: "airplane.arrival", date: Date(timeIntervalSince1970: 2000))]
        )
        let newerTimestamp = WidgetSnapshot(
            updatedAt: Date(timeIntervalSince1970: 1120),
            meters: base.meters,
            status: base.status,
            destination: base.destination,
            departure: base.departure,
            arrival: base.arrival,
            events: base.events
        )
        XCTAssertTrue(base.hasSameContent(as: newerTimestamp))
        XCTAssertNotEqual(base, newerTimestamp)

        XCTAssertFalse(base.hasSameContent(as: WidgetSnapshot(
            updatedAt: base.updatedAt,
            meters: [.init(.energy, current: 105, maximum: 150)],
            status: base.status,
            destination: base.destination,
            departure: base.departure,
            arrival: base.arrival,
            events: base.events
        )))
        XCTAssertFalse(base.hasSameContent(as: WidgetSnapshot(
            updatedAt: base.updatedAt,
            meters: base.meters,
            status: "Torn",
            destination: base.destination,
            departure: base.departure,
            arrival: base.arrival,
            events: base.events
        )))
        XCTAssertFalse(base.hasSameContent(as: WidgetSnapshot(
            updatedAt: base.updatedAt,
            meters: base.meters,
            status: base.status,
            destination: "Mexico",
            departure: base.departure,
            arrival: base.arrival,
            events: base.events
        )))
        XCTAssertFalse(base.hasSameContent(as: WidgetSnapshot(
            updatedAt: base.updatedAt,
            meters: base.meters,
            status: base.status,
            destination: base.destination,
            departure: Date(timeIntervalSince1970: 600),
            arrival: base.arrival,
            events: base.events
        )))
        XCTAssertFalse(base.hasSameContent(as: WidgetSnapshot(
            updatedAt: base.updatedAt,
            meters: base.meters,
            status: base.status,
            destination: base.destination,
            departure: base.departure,
            arrival: Date(timeIntervalSince1970: 2100),
            events: base.events
        )))
        XCTAssertFalse(base.hasSameContent(as: WidgetSnapshot(
            updatedAt: base.updatedAt,
            meters: base.meters,
            status: base.status,
            destination: base.destination,
            departure: base.departure,
            arrival: base.arrival,
            events: []
        )))
    }

    func testReadyEventDoesNotDefeatUnchangedContentGate() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let app = AppState(defaults: .createMockDefaults(), time: clock)
        app.widgetStore = WidgetSnapshotStore(directory: directory)
        app.player.data = try JSONDecoder().decode(TornResponse.self, from: Data("{}".utf8))
        app.player.refills = Refills(energy: false, nerve: true, token: true)
        app.player.lastFetchTime = clock.now
        var reloads = 0
        app.reloadWidgetTimelines = { reloads += 1 }
        app.publishWidgets()
        await app.widgetPublicationTask?.value

        clock.set(Date(timeIntervalSince1970: 1_700_000_015))
        app.player.lastFetchTime = clock.now
        app.publishWidgets()
        await app.widgetPublicationTask?.value

        XCTAssertEqual(reloads, 1, "A ready refill must not look like new content on every poll")
        let stored = try XCTUnwrap(app.widgetStore?.read())
        XCTAssertEqual(stored.events.map(\.date), [.distantPast], "The fixed date must survive the file")
        XCTAssertEqual(stored.upcoming(at: clock.now).map(\.id), [NextActionCategory.refills.rawValue])
    }

    func testUnchangedSnapshotIsRewrittenOnEveryTwoMinutePoll() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = AppState(defaults: .createMockDefaults())
        app.widgetStore = WidgetSnapshotStore(directory: directory)
        app.player.data = try JSONDecoder().decode(TornResponse.self, from: Data("{}".utf8))
        app.reloadWidgetTimelines = {}

        // The slowest timer may also fire up to 12s early.
        for timestamp: TimeInterval in [1000, 1108, 1228] {
            app.player.lastFetchTime = Date(timeIntervalSince1970: timestamp)
            app.publishWidgets()
            await app.widgetPublicationTask?.value
            XCTAssertEqual(app.widgetStore?.read()?.updatedAt, app.player.lastFetchTime)
        }
    }

    func testContentChangePublishesImmediatelyWithinHeartbeat() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = AppState(defaults: .createMockDefaults())
        app.widgetStore = WidgetSnapshotStore(directory: directory)
        let recorder = WriteRecorder()
        app.writeWidgetSnapshotToStore = { _, _, commit in
            recorder.record(isMainThread: Thread.isMainThread)
            return try commit()
        }
        var reloads = 0
        app.reloadWidgetTimelines = { reloads += 1 }

        app.player.lastFetchTime = Date(timeIntervalSince1970: 1000)
        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"energy":{"current":100,"maximum":150},"nerve":{"current":30,"maximum":60},"happy":{"current":1000,"maximum":5000},"life":{"current":500,"maximum":1000}}"#.utf8)
        )
        app.publishWidgets()
        await app.widgetPublicationTask?.value
        XCTAssertEqual(reloads, 1)
        XCTAssertEqual(recorder.writeCount, 1)

        // 15 seconds later, energy changes -> must publish immediately without waiting for the 90s heartbeat.
        app.player.lastFetchTime = Date(timeIntervalSince1970: 1015)
        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"energy":{"current":105,"maximum":150},"nerve":{"current":30,"maximum":60},"happy":{"current":1000,"maximum":5000},"life":{"current":500,"maximum":1000}}"#.utf8)
        )
        app.publishWidgets()
        await app.widgetPublicationTask?.value
        XCTAssertEqual(reloads, 2)
        XCTAssertEqual(recorder.writeCount, 2)
        let stored = try XCTUnwrap(app.widgetStore?.read())
        XCTAssertEqual(stored.updatedAt, Date(timeIntervalSince1970: 1015))
        XCTAssertEqual(stored.meters.first { $0.kind == .energy }?.current, 105)
    }

    func testSecondaryFetchBatchCoalescesToSingleReload() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let app = AppState(defaults: .createMockDefaults(), time: clock)
        app.widgetStore = WidgetSnapshotStore(directory: directory)
        let recorder = WriteRecorder()
        app.writeWidgetSnapshotToStore = { _, _, commit in
            recorder.record(isMainThread: Thread.isMainThread)
            return try commit()
        }
        var reloads = 0
        app.reloadWidgetTimelines = { reloads += 1 }

        app.player.lastFetchTime = clock.now
        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"energy":{"current":150,"maximum":150},"nerve":{"current":60,"maximum":60},"happy":{"current":5000,"maximum":5000},"life":{"current":1000,"maximum":1000}}"#.utf8)
        )
        app.publishWidgets()
        await app.widgetPublicationTask?.value
        XCTAssertEqual(reloads, 1)
        XCTAssertEqual(recorder.writeCount, 1)

        app.beginWidgetPublicationBatch()
        app.applyUserV2Payload(UserV2Payload(
            organizedCrime: .unchanged,
            refills: .unchanged,
            education: .replace(EducationStatus(complete: [], current: CurrentEducation(id: 1, until: 1_700_000_600))),
            bounties: .unchanged,
            bountiesTimestamp: nil,
            bountiesDelay: nil,
            notifications: .unchanged,
            malformedSelections: []
        ))
        app.applyRacingStatus(RacingStatus(activeRace: ActiveRace(id: 88, title: "Mudpit", finishesAt: 1_700_000_300)))
        app.publishWidgets()
        XCTAssertNil(app.widgetPublicationTask, "Batch must defer scheduling until all secondary fetches land")
        XCTAssertEqual(reloads, 1)
        XCTAssertEqual(recorder.writeCount, 1)

        app.endWidgetPublicationBatch(flush: true)
        await app.widgetPublicationTask?.value
        XCTAssertEqual(reloads, 2, "Secondary fetch batch must coalesce into a single reload")
        XCTAssertEqual(recorder.writeCount, 2)
        let stored = try XCTUnwrap(app.widgetStore?.read())
        let eventIDs = Set(stored.events.map(\.id))
        XCTAssertTrue(eventIDs.contains(NextActionCategory.education.rawValue))
        XCTAssertTrue(eventIDs.contains(NextActionCategory.racing.rawValue))

        // Ending a batch with flush: false must drop queued notifications.
        app.beginWidgetPublicationBatch()
        app.publishWidgets()
        app.endWidgetPublicationBatch(flush: false)
        XCTAssertNil(app.widgetPublicationTask)
        XCTAssertEqual(reloads, 2)
    }

    func testWidgetWriteExecutesOffMainActor() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = AppState(defaults: .createMockDefaults())
        app.widgetStore = WidgetSnapshotStore(directory: directory)
        app.player.data = try JSONDecoder().decode(TornResponse.self, from: Data("{}".utf8))
        app.player.lastFetchTime = Date(timeIntervalSince1970: 1000)
        let recorder = WriteRecorder()
        app.writeWidgetSnapshotToStore = { _, _, commit in
            recorder.record(isMainThread: Thread.isMainThread)
            return try commit()
        }
        var reloads = 0
        app.reloadWidgetTimelines = { reloads += 1 }

        app.publishWidgets()
        await app.widgetPublicationTask?.value

        XCTAssertEqual(recorder.offMainThreadWriteCount, 1, "Widget disk write must execute off @MainActor")
        XCTAssertEqual(recorder.mainThreadWriteCount, 0)
        XCTAssertEqual(reloads, 1)
        XCTAssertEqual(app.widgetStore?.read()?.updatedAt, Date(timeIntervalSince1970: 1000))
    }

    func testAccountResetDuringInFlightWriteSkipsStateUpdateAndReload() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = AppState(defaults: .createMockDefaults())
        app.widgetStore = WidgetSnapshotStore(directory: directory)
        app.player.data = try JSONDecoder().decode(TornResponse.self, from: Data("{}".utf8))
        app.player.lastFetchTime = Date(timeIntervalSince1970: 1000)

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        app.writeWidgetSnapshotToStore = { _, _, commit in
            entered.signal()
            _ = release.wait(timeout: .now() + 2.0)
            return try commit()
        }
        var reloads = 0
        app.reloadWidgetTimelines = { reloads += 1 }

        app.publishWidgets()
        let inFlight = app.widgetPublicationTask
        let reachedWrite = await Task.detached {
            entered.wait(timeout: .now() + 2.0) == .success
        }.value
        XCTAssertTrue(reachedWrite, "Detached write should start before account reset")

        app.resetAccountScopedState()
        XCTAssertEqual(reloads, 1, "Account reset should trigger one immediate clear reload")

        release.signal()
        await inFlight?.value

        XCTAssertNil(app.lastPublishedWidgetSnapshot, "Stale in-flight write must not repopulate lastPublishedWidgetSnapshot")
        XCTAssertNil(app.widgetStore?.read(), "Stale in-flight write must not leave snapshot data on disk after reset")
        XCTAssertNil(app.widgetPublicationTask)
        XCTAssertEqual(reloads, 1, "Blocked stale writer must not commit or trigger another reload after reset")
    }

    func testBlockedOldWriterReleasedAfterNewAccountPublishesCannotOverwriteSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = AppState(defaults: .createMockDefaults())
        app.widgetStore = WidgetSnapshotStore(directory: directory)

        let accountATime = Date(timeIntervalSince1970: 1000)
        let accountBTime = Date(timeIntervalSince1970: 2000)
        app.player.lastFetchTime = accountATime
        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"energy":{"current":100,"maximum":150},"nerve":{"current":30,"maximum":60},"happy":{"current":1000,"maximum":5000},"life":{"current":500,"maximum":1000}}"#.utf8)
        )

        let enteredA = DispatchSemaphore(value: 0)
        let releaseA = DispatchSemaphore(value: 0)
        app.writeWidgetSnapshotToStore = { _, snapshot, commit in
            if snapshot.updatedAt == accountATime {
                enteredA.signal()
                _ = releaseA.wait(timeout: .now() + 5.0)
            }
            return try commit()
        }
        var reloads = 0
        app.reloadWidgetTimelines = { reloads += 1 }

        app.publishWidgets()
        let accountATask = app.widgetPublicationTask
        let reachedA = await Task.detached {
            enteredA.wait(timeout: .now() + 2.0) == .success
        }.value
        XCTAssertTrue(reachedA, "Account A writer should be blocked before account switch")

        // Switch accounts and publish Account B while Account A's writer is still blocked.
        app.resetAccountScopedState()
        XCTAssertEqual(reloads, 1)

        app.player.lastFetchTime = accountBTime
        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"energy":{"current":50,"maximum":150},"nerve":{"current":15,"maximum":60},"happy":{"current":2500,"maximum":5000},"life":{"current":800,"maximum":1000}}"#.utf8)
        )
        app.publishWidgets()
        await app.widgetPublicationTask?.value

        XCTAssertEqual(reloads, 2)
        let storedBeforeRelease = try XCTUnwrap(app.widgetStore?.read())
        XCTAssertEqual(storedBeforeRelease.updatedAt, accountBTime)
        XCTAssertEqual(storedBeforeRelease.meters.first { $0.kind == .energy }?.current, 50)
        XCTAssertEqual(app.lastPublishedWidgetSnapshot?.updatedAt, accountBTime)

        // Release Account A's blocked writer after Account B has already published.
        releaseA.signal()
        await accountATask?.value

        let storedAfterRelease = try XCTUnwrap(app.widgetStore?.read())
        XCTAssertEqual(storedAfterRelease.updatedAt, accountBTime, "Blocked old writer must not overwrite new account snapshot")
        XCTAssertEqual(storedAfterRelease.meters.first { $0.kind == .energy }?.current, 50)
        XCTAssertEqual(app.lastPublishedWidgetSnapshot?.updatedAt, accountBTime)
        XCTAssertEqual(reloads, 2, "Blocked old writer must not trigger another reload")
    }

    func testPublishDuringInFlightWriteSchedulesFollowUpFlush() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = AppState(defaults: .createMockDefaults())
        app.widgetStore = WidgetSnapshotStore(directory: directory)
        app.player.lastFetchTime = Date(timeIntervalSince1970: 1000)
        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"energy":{"current":100,"maximum":150},"nerve":{"current":30,"maximum":60},"happy":{"current":1000,"maximum":5000},"life":{"current":500,"maximum":1000}}"#.utf8)
        )

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let recorder = WriteRecorder()
        app.writeWidgetSnapshotToStore = { _, _, commit in
            let attempt = recorder.record(isMainThread: Thread.isMainThread)
            if attempt == 1 {
                entered.signal()
                _ = release.wait(timeout: .now() + 2.0)
            }
            return try commit()
        }
        var reloads = 0
        app.reloadWidgetTimelines = { reloads += 1 }

        app.publishWidgets()
        let reachedFirstWrite = await Task.detached {
            entered.wait(timeout: .now() + 2.0) == .success
        }.value
        XCTAssertTrue(reachedFirstWrite)

        // A new update arrives while the first detached write is still running.
        app.player.lastFetchTime = Date(timeIntervalSince1970: 1015)
        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"energy":{"current":110,"maximum":150},"nerve":{"current":30,"maximum":60},"happy":{"current":1000,"maximum":5000},"life":{"current":500,"maximum":1000}}"#.utf8)
        )
        app.publishWidgets()

        release.signal()
        let completedFollowUp = await eventually {
            recorder.writeCount == 2 && reloads == 2 && app.widgetPublicationTask == nil
        }
        XCTAssertTrue(completedFollowUp, "A publish arriving mid-write must schedule one follow-up flush")
        let stored = try XCTUnwrap(app.widgetStore?.read())
        XCTAssertEqual(stored.meters.first { $0.kind == .energy }?.current, 110)
        XCTAssertEqual(stored.updatedAt, Date(timeIntervalSince1970: 1015))
    }

    func testSimulatedFiveMinuteIdlePollingDropsFlushesToFourWithZeroMainActorWrites() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let baseTimestamp: TimeInterval = 1_700_000_000
        let clock = MutableTimeSource(Date(timeIntervalSince1970: baseTimestamp))
        let app = AppState(defaults: .createMockDefaults(), time: clock)
        app.widgetStore = WidgetSnapshotStore(directory: directory)
        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"energy":{"current":150,"maximum":150},"nerve":{"current":60,"maximum":60},"happy":{"current":5000,"maximum":5000},"life":{"current":1000,"maximum":1000}}"#.utf8)
        )
        let recorder = WriteRecorder()
        app.writeWidgetSnapshotToStore = { _, _, commit in
            recorder.record(isMainThread: Thread.isMainThread)
            return try commit()
        }
        var reloads = 0
        app.reloadWidgetTimelines = { reloads += 1 }

        // 20 idle polls at 15-second intervals cover a full 5-minute window [0s, 300s).
        for step in 0..<20 {
            let pollDate = Date(timeIntervalSince1970: baseTimestamp + TimeInterval(step * 15))
            clock.set(pollDate)
            app.player.lastFetchTime = pollDate
            app.publishWidgets()

            app.beginWidgetPublicationBatch()
            app.applyUserV2Payload(UserV2Payload(
                organizedCrime: .unchanged,
                refills: .unchanged,
                education: .unchanged,
                bounties: .unchanged,
                bountiesTimestamp: nil,
                bountiesDelay: nil,
                notifications: .unchanged,
                malformedSelections: []
            ))
            app.applyRacingStatus(RacingStatus(activeRace: nil))
            app.publishWidgets()
            app.endWidgetPublicationBatch(flush: true)

            while let task = app.widgetPublicationTask {
                await task.value
            }
        }

        XCTAssertEqual(recorder.writeCount, 4, "5 minutes of idle 15s polling should write at 0s, 90s, 180s and 270s")
        XCTAssertEqual(reloads, 4)
        XCTAssertEqual(recorder.mainThreadWriteCount, 0, "Zero widget disk writes should occur on @MainActor")
        XCTAssertEqual(recorder.offMainThreadWriteCount, 4)
        XCTAssertEqual(app.widgetStore?.read()?.updatedAt, Date(timeIntervalSince1970: baseTimestamp + 3 * WidgetSnapshot.freshnessHeartbeat))
    }

    func testAccountResetCancelsQueuedWidgetWrite() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = AppState(defaults: .createMockDefaults())
        app.widgetStore = WidgetSnapshotStore(directory: directory)
        app.player.data = try JSONDecoder().decode(TornResponse.self, from: Data("{}".utf8))
        var reloads = 0
        app.reloadWidgetTimelines = { reloads += 1 }
        app.publishWidgets()
        let pending = app.widgetPublicationTask
        app.resetAccountScopedState()
        await pending?.value
        XCTAssertNil(app.widgetStore?.read())
        XCTAssertNil(app.widgetPublicationTask)
        XCTAssertEqual(reloads, 1, "Only the immediate reset should reload widgets")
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

    func testStoreRoundTripCorruptionAndAccountReset() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = WidgetSnapshotStore(directory: directory)
        XCTAssertNil(store.read())
        let sample = WidgetSnapshot.preview
        try store.write(sample)
        XCTAssertEqual(store.read(), sample)
        let app = AppState(defaults: .createMockDefaults())
        app.widgetStore = store
        app.resetAccountScopedState()
        XCTAssertNil(store.read())
        XCTAssertNil(app.makeWidgetSnapshot())
        try Data("broken".utf8).write(to: directory.appendingPathComponent("widget-snapshot.json"))
        XCTAssertNil(store.read())
        try store.write(sample)
        XCTAssertEqual(store.read(), sample)
        app.apiKey = "different-test-key"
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

    func testMissingContainerFailsExplicitly() {
        let store = WidgetSnapshotStore(directory: nil)
        XCTAssertThrowsError(try store.write(.preview))
        XCTAssertNil(store.read())
    }

    func testReadyActionableEventsPersistPastPublishDebounce() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let app = AppState(defaults: .createMockDefaults(), time: clock)
        app.player.lastFetchTime = clock.now
        app.player.data = try JSONDecoder().decode(TornResponse.self, from: Data("{}".utf8))
        app.player.refills = Refills(energy: false, nerve: true, token: true)
        app.companion.enabled.insert(.stocks)
        app.companion.fetchedAt["user.stocksv2"] = clock.now
        app.companion.stocks = [
            StockV2(
                id: 1,
                shares: 1_000,
                bonus: .init(available: true, increment: 1, progress: 7, frequency: 7),
                transactions: []
            )
        ]
        app.player.moneyData = MoneyData(cityBankAmount: 2_000_000_000, cityBankTimeLeft: 0)
        app.player.racing = RacingStatus(activeRace: ActiveRace(id: 88, title: "Mudpit", finishesAt: 1_700_000_000))

        let snapshot = try XCTUnwrap(app.makeWidgetSnapshot())
        let expectedIDs = [
            NextActionCategory.refills.rawValue,
            NextActionCategory.stockBonus.rawValue,
            NextActionCategory.cityBank.rawValue,
            NextActionCategory.racing.rawValue
        ]
        XCTAssertEqual(snapshot.events.map(\.id), expectedIDs)
        XCTAssertTrue(snapshot.events.allSatisfy(\.persistsPastDate))

        // publishWidgets() debounces 100ms before reloading WidgetKit timelines,
        // so ready events with date == now must remain in upcoming(at:) past the debounce.
        let upcomingAfterDebounce = snapshot.upcoming(at: clock.now.addingTimeInterval(0.15))
        XCTAssertEqual(upcomingAfterDebounce.map(\.id), expectedIDs)
    }

    func testFutureCityBankAndRacingPersistAtMaturityWhileTimedCategoriesExpire() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let app = AppState(defaults: .createMockDefaults(), time: clock)
        app.player.lastFetchTime = clock.now
        app.player.data = try JSONDecoder().decode(TornResponse.self, from: Data("""
        {
            "energy":{"current":100,"maximum":150,"fulltime":300},
            "nerve":{"current":60,"maximum":60,"fulltime":0},
            "happy":{"current":5000,"maximum":5000,"fulltime":0},
            "life":{"current":4000,"maximum":4000,"fulltime":0},
            "travel":{"destination":"Japan","timestamp":1700000500,"departed":1699999500,"time_left":500}
        }
        """.utf8))
        app.player.cooldownEnds = CooldownEnds(drugEndsAt: 1_700_000_400, boosterEndsAt: 0, medicalEndsAt: 0)
        app.player.moneyData = MoneyData(cityBankAmount: 2_000_000_000, cityBankTimeLeft: 600)
        app.player.racing = RacingStatus(activeRace: ActiveRace(id: 88, title: "Mudpit", finishesAt: 1_700_000_700))

        let snapshot = try XCTUnwrap(app.makeWidgetSnapshot())
        let byID = Dictionary(uniqueKeysWithValues: snapshot.events.map { ($0.id, $0) })

        XCTAssertEqual(byID[NextActionCategory.energy.rawValue]?.persistsPastDate, false)
        XCTAssertEqual(byID[NextActionCategory.drug.rawValue]?.persistsPastDate, false)
        XCTAssertEqual(byID[NextActionCategory.travel.rawValue]?.persistsPastDate, false)
        XCTAssertEqual(byID[NextActionCategory.cityBank.rawValue]?.persistsPastDate, true)
        XCTAssertEqual(byID[NextActionCategory.racing.rawValue]?.persistsPastDate, true)

        // At City Bank maturity (t + 600s), timed-only events have expired while City Bank
        // transitions to Ready and Racing continues counting down.
        let atBankMaturity = snapshot.upcoming(at: clock.now.addingTimeInterval(600))
        XCTAssertEqual(atBankMaturity.map(\.id), [
            NextActionCategory.cityBank.rawValue,
            NextActionCategory.racing.rawValue
        ])

        // At and past race finish (t + 700s, t + 760s), both City Bank and Racing remain visible.
        XCTAssertEqual(snapshot.upcoming(at: clock.now.addingTimeInterval(700)).map(\.id), [
            NextActionCategory.cityBank.rawValue,
            NextActionCategory.racing.rawValue
        ])
        XCTAssertEqual(snapshot.upcoming(at: clock.now.addingTimeInterval(760)).map(\.id), [
            NextActionCategory.cityBank.rawValue,
            NextActionCategory.racing.rawValue
        ])
    }
}
