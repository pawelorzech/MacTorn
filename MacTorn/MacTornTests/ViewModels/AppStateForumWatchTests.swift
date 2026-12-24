import XCTest
@testable import MacTorn

@MainActor
final class AppStateForumWatchTests: XCTestCase {
    func testForumPollHTTPFailurePreservesLastGoodDataAndShowsError() async throws {
        appState.apiKey = "valid_key"
        appState.forumWatch.threads = [WatchedThread(id: 111, title: "Known thread", lastKnownPostCount: 42)]
        mockSession.setHTTPError(statusCode: 503)
        appState.refreshForumWatch()
        let deadline = Date().addingTimeInterval(2)
        while appState.forumWatch.threads.first?.error == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(appState.forumWatch.threads.first?.error)
        XCTAssertEqual(appState.forumWatch.threads.first?.title, "Known thread")
        XCTAssertEqual(appState.forumWatch.threads.first?.lastKnownPostCount, 42)
    }

    func testMalformedNewThreadLeavesLoadingStateAndCanRecover() async throws {
        appState.apiKey = "valid_key"
        try mockSession.setSuccessResponse(json: [:])
        XCTAssertTrue(appState.addWatchedThread(input: "111"))
        let deadline = Date().addingTimeInterval(2)
        while appState.forumWatch.threads.first?.error == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(appState.forumWatch.threads.first?.error)
        XCTAssertEqual(appState.forumWatch.threads.first?.title, "Thread #111")
        try mockSession.setSuccessResponse(json: ["thread": ["title": "Recovered thread", "posts": 42]])
        appState.refreshForumWatch()
        let retryDeadline = Date().addingTimeInterval(2)
        while appState.forumWatch.threads.first?.error != nil, Date() < retryDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(appState.forumWatch.threads.first?.error)
        XCTAssertEqual(appState.forumWatch.threads.first?.title, "Recovered thread")
        XCTAssertEqual(appState.forumWatch.threads.first?.lastKnownPostCount, 42)
    }

    var mockSession: MockNetworkSession!
    var appState: AppState!
    var testDefaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        testDefaults = .createMockDefaults()
        mockSession = MockNetworkSession()
        appState = AppState(session: mockSession, defaults: testDefaults)
        testDefaults.removeObject(forKey: "forumWatchedThreads")
        testDefaults.removeObject(forKey: "forumWatchConfig")
        appState.forumWatch.threads = []
        appState.forumWatch.config = ForumWatchConfig()
    }

    override func tearDown() async throws {
        appState.stopPolling()
        appState.stopForumPolling()
        appState = nil
        mockSession = nil
        testDefaults.removeObject(forKey: "forumWatchedThreads")
        testDefaults.removeObject(forKey: "forumWatchConfig")
        try await super.tearDown()
    }

    // MARK: - Add Thread Tests

    func testAddWatchedThread_addsThread() {
        appState.apiKey = "valid_key"
        XCTAssertTrue(appState.addWatchedThread(input: "12345"))

        XCTAssertEqual(appState.forumWatch.threads.count, 1)
        XCTAssertEqual(appState.forumWatch.threads.first?.id, 12345)
        XCTAssertEqual(appState.forumWatch.threads.first?.title, "Loading...")
    }

    // MARK: - v2 Error Envelope Contract (forum endpoint)

    /// The forum endpoint is v2 (`/v2/forum/{threadId}/thread`). Torn's v2 error
    /// envelope is `{"code":Int,"error":String}` with `error` as a TOP-LEVEL string.
    /// A swallowed error makes the thread parse as a bogus "Unknown" thread with
    /// post count 0 — corrupting watch state. The error must be surfaced instead.
    func testFetchForumThreadMetadata_surfacesV2RateLimitError() async throws {
        appState.apiKey = "valid_key"
        try mockSession.setTornAPIErrorV2(code: 5, message: "Too many requests")

        appState.addWatchedThread(input: "12345")
        try await Task.sleep(for: .milliseconds(800))

        let thread = appState.forumWatch.threads.first
        XCTAssertEqual(thread?.error, "Too many requests — backing off.",
                       "v2 forum error envelope must be surfaced, not parsed as an 'Unknown' thread")
        XCTAssertNotEqual(thread?.title, "Unknown",
                          "on a v2 error the thread title must not be corrupted to 'Unknown'")
    }

    // MARK: - Dirty-Tracked Persistence Regressions

    func testTwentyIdleForumPollTicksPerformZeroWritesAfterSeedingWhileUpdatingLastChecked() async throws {
        let recording = UserDefaults.createRecordingDefaults()
        let routing = try ForumRoutingSession(
            threadJSON: ["thread": ["title": "Faction War", "posts": 42]],
            categoryJSON: ["threads": [["id": 101, "title": "Thread 101"], ["id": 102, "title": "Thread 102"]]]
        )
        let app = AppState(session: routing, connectivity: ControllableConnectivity(), defaults: recording)
        defer {
            app.stopPolling()
            app.stopForumPolling()
        }
        app.apiKey = "forum-idle-20-\(UUID().uuidString)"
        app.forumWatch.threads = [WatchedThread(id: 555, title: "Loading...", lastKnownPostCount: 0)]
        app.forumWatch.config = ForumWatchConfig(factionForumAutoMonitor: true, factionForumCategoryId: 4)

        // Initial poll: first check persists forumWatchedThreads once, seeding persists forumWatchConfig once.
        recording.resetWriteCounts()
        await app.fetchForumUpdates()
        XCTAssertEqual(recording.writeCount(forKey: "forumWatchedThreads"), 1)
        XCTAssertEqual(recording.writeCount(forKey: "forumWatchConfig"), 1)
        let firstChecked = try XCTUnwrap(app.forumWatch.threads.first?.lastChecked)

        // 20 idle polls with unchanged thread and category listing: 0 writes for both keys.
        recording.resetWriteCounts()
        for _ in 0..<20 {
            await app.fetchForumUpdates()
        }
        XCTAssertEqual(recording.writeCount(forKey: "forumWatchedThreads"), 0,
                       "20 unchanged forum polls must perform zero forumWatchedThreads writes")
        XCTAssertEqual(recording.writeCount(forKey: "forumWatchConfig"), 0,
                       "20 unchanged forum polls must perform zero forumWatchConfig writes")
        let latestChecked = try XCTUnwrap(app.forumWatch.threads.first?.lastChecked)
        XCTAssertGreaterThanOrEqual(latestChecked, firstChecked,
                                    "lastChecked must keep updating in memory during idle polls")

        // New post persists only forumWatchedThreads.
        try routing.update(threadJSON: ["thread": ["title": "Faction War", "posts": 45]])
        await app.fetchForumUpdates()
        XCTAssertEqual(recording.writeCount(forKey: "forumWatchedThreads"), 1)
        XCTAssertEqual(recording.writeCount(forKey: "forumWatchConfig"), 0)

        // New category thread persists only forumWatchConfig.
        recording.resetWriteCounts()
        try routing.update(categoryJSON: ["threads": [
            ["id": 103, "title": "Thread 103"],
            ["id": 101, "title": "Thread 101"],
            ["id": 102, "title": "Thread 102"]
        ]])
        await app.fetchForumUpdates()
        XCTAssertEqual(recording.writeCount(forKey: "forumWatchConfig"), 1)
        XCTAssertEqual(recording.writeCount(forKey: "forumWatchedThreads"), 0)
    }
}

private final class ForumRoutingSession: NetworkSession, @unchecked Sendable {
    private let lock = NSLock()
    private var threadData: Data
    private var categoryData: Data

    init(threadJSON: [String: Any], categoryJSON: [String: Any]) throws {
        self.threadData = try JSONSerialization.data(withJSONObject: threadJSON)
        self.categoryData = try JSONSerialization.data(withJSONObject: categoryJSON)
    }

    func update(threadJSON: [String: Any]? = nil, categoryJSON: [String: Any]? = nil) throws {
        try lock.withLock {
            if let threadJSON {
                threadData = try JSONSerialization.data(withJSONObject: threadJSON)
            }
            if let categoryJSON {
                categoryData = try JSONSerialization.data(withJSONObject: categoryJSON)
            }
        }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url ?? URL(string: "https://api.torn.com")!
        let payload = lock.withLock {
            url.path.hasSuffix("/threads") ? categoryData : threadData
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (payload, response)
    }
}

// MARK: - A halted key stops Forum Watch too (audit F-06)

@MainActor
final class ForumWatchKeyHaltTests: XCTestCase {
    private var mockSession: MockNetworkSession!
    private var app: AppState!

    override func setUp() async throws {
        try await super.setUp()
        mockSession = MockNetworkSession()
        app = AppState(session: mockSession,
                       connectivity: ControllableConnectivity(),
                       defaults: .createMockDefaults())
        app.apiKey = "forum-halt-\(UUID().uuidString)"
        app.forumWatch.threads = [WatchedThread(id: 111, title: "Thread A")]
        try mockSession.setSuccessResponse(json: TornAPIFixtures.forumThreadSuccess)
    }

    override func tearDown() async throws {
        app.polling.keyResumeTask?.cancel()
        app.stopPolling()
        app = nil
        mockSession = nil
        try await super.tearDown()
    }

    /// Rejects the key the way a code-2 response does.
    private func haltOnRejectedKey() {
        app.handlePermanentKeyError(.permanentKey(code: 2, message: "Incorrect key"))
        XCTAssertTrue(app.keyHalted)
    }

    private var forumRequests: [URL] {
        mockSession.requestedURLs.filter { $0.absoluteString.contains("/forum/") }
    }

    func testPermanentKeyErrorStopsTheForumTimer() {
        app.startForumPolling()
        XCTAssertTrue(app.forumTimer.isRunning)

        app.handlePermanentKeyError(.permanentKey(code: 2, message: "Incorrect key"))

        XCTAssertFalse(app.forumTimer.isRunning,
                     "a rejected key must not keep polling threads every few minutes")
    }

    func testHaltedKeyIssuesNoForumThreadRequests() async throws {
        haltOnRejectedKey()

        app.refreshForumWatch()
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertTrue(forumRequests.isEmpty)
    }

    /// The menu's onAppear calls `startForumPolling()` every time it opens; after a halt
    /// that used to reinstall the timer.
    func testStartForumPollingIsRefusedWhileHalted() async throws {
        haltOnRejectedKey()

        app.startForumPolling()
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertFalse(app.forumTimer.isRunning)
        XCTAssertTrue(forumRequests.isEmpty)
    }

    func testStopPollingStopsForumTimer() {
        app.startForumPolling()
        XCTAssertTrue(app.forumTimer.isRunning)

        app.stopPolling()

        XCTAssertFalse(app.forumTimer.isRunning,
                       "stopPolling() must stop forumTimer alongside all other polling timers")
    }

    func testRecoverableKeyErrorStopsAndResumesForumTimerWhenActive() async {
        app.polling.keyResumeSleep = { _ in }
        app.startForumPolling()
        XCTAssertTrue(app.forumTimer.isRunning)

        app.polling.handleRecoverableKeyError(.rateLimit(code: 5, message: "Too many requests"))

        XCTAssertFalse(app.forumTimer.isRunning,
                       "recoverable API cool-off must stop forumTimer immediately")
        await app.polling.keyResumeTask?.value

        XCTAssertTrue(app.pollTimer.isRunning)
        XCTAssertTrue(app.forumTimer.isRunning,
                      "forumTimer must resume after recoverable cool-off when it was running before the pause")
    }

    func testOverlappingRecoverableKeyErrorsStillResumeForumTimer() async {
        app.polling.keyResumeSleep = { _ in
            try await Task.sleep(for: .milliseconds(30))
        }
        app.startForumPolling()
        XCTAssertTrue(app.forumTimer.isRunning)

        app.polling.handleRecoverableKeyError(.rateLimit(code: 5, message: "Too many requests"))
        XCTAssertFalse(app.forumTimer.isRunning)

        // A second recoverable error arrives while forumTimer is already stopped by the first.
        app.polling.handleRecoverableKeyError(.temporaryKey(code: 13, message: "Temporarily disabled"))
        XCTAssertFalse(app.forumTimer.isRunning)

        await app.polling.keyResumeTask?.value

        XCTAssertTrue(app.forumTimer.isRunning,
                      "overlapping recoverable errors must preserve the intent to resume forumTimer")
    }

    func testRecoverableKeyErrorDoesNotStartForumTimerWhenInactiveBeforePause() async {
        app.polling.keyResumeSleep = { _ in }
        XCTAssertFalse(app.forumTimer.isRunning)

        app.polling.handleRecoverableKeyError(.rateLimit(code: 5, message: "Too many requests"))
        await app.polling.keyResumeTask?.value

        XCTAssertTrue(app.pollTimer.isRunning)
        XCTAssertFalse(app.forumTimer.isRunning,
                       "cool-off resume must not activate forumTimer if it was inactive before the error")
    }

    func testRecoverableKeyErrorDoesNotResumeForumTimerWhenHaltedOrKeyCleared() async {
        app.polling.keyResumeSleep = { _ in
            try await Task.sleep(for: .milliseconds(30))
        }
        app.startForumPolling()
        XCTAssertTrue(app.forumTimer.isRunning)

        app.polling.handleRecoverableKeyError(.rateLimit(code: 5, message: "Too many requests"))
        let resumeTask = app.polling.keyResumeTask
        app.keyHalted = true
        await resumeTask?.value

        XCTAssertFalse(app.forumTimer.isRunning,
                       "cool-off resume must not restart forumTimer if the account became halted")

        app.keyHalted = false
        app.startForumPolling()
        XCTAssertTrue(app.forumTimer.isRunning)

        app.polling.handleRecoverableKeyError(.rateLimit(code: 5, message: "Too many requests"))
        let secondResumeTask = app.polling.keyResumeTask
        app.apiKey = ""
        await secondResumeTask?.value

        XCTAssertFalse(app.forumTimer.isRunning,
                       "cool-off resume must not restart forumTimer after the API key is cleared")
    }

    func testNonEmptyAPIKeySwitchStopsForumTimerAndClearsFetchTimestamps() {
        let clock = MutableTimeSource()
        let switchedApp = AppState(
            session: mockSession,
            connectivity: ControllableConnectivity(),
            defaults: .createMockDefaults(),
            time: clock
        )
        defer {
            switchedApp.stopPolling()
        }

        switchedApp.apiKey = "account-a-key"
        switchedApp.forumWatch.config.pollingIntervalSeconds = 120
        var forumRefreshCount = 0
        switchedApp.polling.onRefreshForumWatch = { forumRefreshCount += 1 }

        switchedApp.startForumPolling()
        XCTAssertTrue(switchedApp.forumTimer.isRunning)
        XCTAssertEqual(forumRefreshCount, 1)

        switchedApp.lastForumFetchAt = clock.now
        switchedApp.lastStakeoutFetchAt = clock.now

        // Switching to another non-empty key must stop forumTimer and clear per-account fetch timestamps.
        switchedApp.apiKey = "account-b-key"

        XCTAssertFalse(switchedApp.forumTimer.isRunning,
                       "non-empty API key switch must stop forumTimer")
        XCTAssertNil(switchedApp.lastForumFetchAt,
                     "non-empty API key switch must clear lastForumFetchAt")
        XCTAssertNil(switchedApp.lastStakeoutFetchAt,
                     "non-empty API key switch must clear lastStakeoutFetchAt")

        // Starting forum polling for Account B immediately after the switch must not be skipped
        // by Account A's stale lastForumFetchAt timestamp.
        switchedApp.startForumPolling()
        XCTAssertTrue(switchedApp.forumTimer.isRunning)
        XCTAssertEqual(forumRefreshCount, 2,
                       "Account B initial forum refresh must not be skipped by stale Account A timestamp")
    }
}
