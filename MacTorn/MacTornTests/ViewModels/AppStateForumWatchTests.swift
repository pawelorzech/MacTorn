import XCTest
@testable import MacTorn

@MainActor
final class AppStateForumWatchTests: XCTestCase {
    func testForumPollHTTPFailurePreservesLastGoodDataAndShowsError() async throws {
        appState.accountSession.updateAPIKey("valid_key")
        appState.forumWatch.threads = [WatchedThread(id: 111, title: "Known thread", lastKnownPostCount: 42)]
        mockSession.setHTTPError(statusCode: 503)
        appState.forumWatch.refreshForumWatch()
        let deadline = Date().addingTimeInterval(2)
        while appState.forumWatch.threads.first?.error == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(appState.forumWatch.threads.first?.error)
        XCTAssertEqual(appState.forumWatch.threads.first?.title, "Known thread")
        XCTAssertEqual(appState.forumWatch.threads.first?.lastKnownPostCount, 42)
    }

    func testMalformedNewThreadLeavesLoadingStateAndCanRecover() async throws {
        appState.accountSession.updateAPIKey("valid_key")
        try mockSession.setSuccessResponse(json: [:])
        XCTAssertTrue(appState.forumWatch.addWatchedThread(input: "111"))
        let deadline = Date().addingTimeInterval(2)
        while appState.forumWatch.threads.first?.error == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(appState.forumWatch.threads.first?.error)
        XCTAssertEqual(appState.forumWatch.threads.first?.title, "Thread #111")
        try mockSession.setSuccessResponse(json: ["thread": ["title": "Recovered thread", "posts": 42]])
        appState.forumWatch.refreshForumWatch()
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
        appState.polling.stopPolling()
        appState.polling.stopForumPolling()
        appState = nil
        mockSession = nil
        testDefaults.removeObject(forKey: "forumWatchedThreads")
        testDefaults.removeObject(forKey: "forumWatchConfig")
        try await super.tearDown()
    }

    // MARK: - Add Thread Tests

    func testAddWatchedThread_addsThread() {
        appState.accountSession.updateAPIKey("valid_key")
        XCTAssertTrue(appState.forumWatch.addWatchedThread(input: "12345"))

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
        appState.accountSession.updateAPIKey("valid_key")
        try mockSession.setTornAPIErrorV2(code: 5, message: "Too many requests")

        appState.forumWatch.addWatchedThread(input: "12345")
        try await Task.sleep(for: .milliseconds(800))

        let thread = appState.forumWatch.threads.first
        XCTAssertEqual(thread?.error, "Too many requests — backing off.",
                       "v2 forum error envelope must be surfaced, not parsed as an 'Unknown' thread")
        XCTAssertNotEqual(thread?.title, "Unknown",
                          "on a v2 error the thread title must not be corrupted to 'Unknown'")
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
        app.accountSession.updateAPIKey("forum-halt-\(UUID().uuidString)")
        app.forumWatch.threads = [WatchedThread(id: 111, title: "Thread A")]
        try mockSession.setSuccessResponse(json: TornAPIFixtures.forumThreadSuccess)
    }

    override func tearDown() async throws {
        app.polling.stopForumPolling()
        app = nil
        mockSession = nil
        try await super.tearDown()
    }

    /// Rejects the key the way a code-2 response does.
    private func haltOnRejectedKey() {
        app.polling.handlePermanentKeyError(.permanentKey(code: 2, message: "Incorrect key"))
        XCTAssertTrue(app.accountSession.isHalted)
    }

    private var forumRequests: [URL] {
        mockSession.requestedURLs.filter { $0.absoluteString.contains("/forum/") }
    }

    func testPermanentKeyErrorStopsTheForumTimer() {
        app.polling.startForumPolling()
        XCTAssertTrue(app.polling.forumTimerState.isRunning)

        app.polling.handlePermanentKeyError(.permanentKey(code: 2, message: "Incorrect key"))

        XCTAssertFalse(app.polling.forumTimerState.isRunning,
                     "a rejected key must not keep polling threads every few minutes")
    }

    func testHaltedKeyIssuesNoForumThreadRequests() async throws {
        haltOnRejectedKey()

        app.forumWatch.refreshForumWatch()
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertTrue(forumRequests.isEmpty)
    }

    /// The menu's onAppear calls `startForumPolling()` every time it opens; after a halt
    /// that used to reinstall the timer.
    func testStartForumPollingIsRefusedWhileHalted() async throws {
        haltOnRejectedKey()

        app.polling.startForumPolling()
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertFalse(app.polling.forumTimerState.isRunning)
        XCTAssertTrue(forumRequests.isEmpty)
    }
}
