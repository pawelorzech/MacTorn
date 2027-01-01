import AppKit
import SwiftUI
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

    // MARK: - Category watch status, immediate checks, and diagnostics

    func testCategoryWatchSurfacesHTTPMalformedNetworkAndGateDenialErrorsAndRecoversOnRetry() async throws {
        let clock = MutableTimeSource()
        let app = AppState(
            session: mockSession,
            connectivity: ControllableConnectivity(),
            defaults: testDefaults,
            time: clock
        )
        defer {
            app.stopPolling()
            app.stopForumPolling()
        }
        app.apiKey = "valid_key"
        app.forumWatch.config = ForumWatchConfig(factionForumAutoMonitor: true, factionForumCategoryId: 4)

        // Initial seed succeeds and records lastChecked.
        try mockSession.setSuccessResponse(json: ["threads": [["id": 10, "title": "Existing"]]])
        await app.checkFactionForumForNewThreads()
        let initialChecked = try XCTUnwrap(app.forumWatch.categoryLastChecked)
        XCTAssertEqual(initialChecked, clock.now)
        XCTAssertNil(app.forumWatch.categoryError)

        // HTTP 503 surfaces error and preserves lastChecked.
        clock.advance(30)
        mockSession.setHTTPError(statusCode: 503)
        await app.checkFactionForumForNewThreads()
        XCTAssertNotNil(app.forumWatch.categoryError)
        XCTAssertEqual(app.forumWatch.categoryLastChecked, initialChecked)

        // Malformed JSON surfaces error and preserves lastChecked.
        try mockSession.setSuccessResponse(json: ["unexpected": true])
        await app.checkFactionForumForNewThreads()
        XCTAssertNotNil(app.forumWatch.categoryError)
        XCTAssertEqual(app.forumWatch.categoryLastChecked, initialChecked)

        // Transport error surfaces error.
        mockSession.mockError = URLError(.timedOut)
        await app.checkFactionForumForNewThreads()
        XCTAssertNotNil(app.forumWatch.categoryError)
        XCTAssertEqual(app.forumWatch.categoryLastChecked, initialChecked)

        // Gate denial (missing forum:threads selection) surfaces denial explanation.
        mockSession.mockError = nil
        app.requester.testKeyInfo = TornKeyInfo(
            access: .init(level: 1, type: "Custom", faction: false),
            user: .init(id: 42, factionId: nil),
            selections: .init(user: ["bars"], faction: [], market: [], property: [], torn: [],
                              racing: [], forum: [], key: ["info"], company: [])
        )
        await app.checkFactionForumForNewThreads()
        XCTAssertEqual(
            app.forumWatch.categoryError,
            app.requester.denial("forum.threads")?.userExplanation
        )
        XCTAssertEqual(app.forumWatch.categoryLastChecked, initialChecked)

        // Retry recovers once permissions and response succeed.
        app.requester.testKeyInfo = nil
        clock.advance(30)
        try mockSession.setSuccessResponse(json: ["threads": [["id": 10, "title": "Existing"]]])
        app.refreshCategoryWatch()
        let recovered = await eventually { app.forumWatch.categoryError == nil && app.forumWatch.categoryLastChecked == clock.now }
        XCTAssertTrue(recovered)
    }

    func testCommitCategoryInputAndEnableMonitoringTriggerImmediateCheckWithoutAnnouncingSeed() async throws {
        let notifier = RecordingNotifier()
        let app = AppState(
            session: mockSession,
            connectivity: ControllableConnectivity(),
            defaults: testDefaults,
            notifier: notifier
        )
        defer {
            app.stopPolling()
            app.stopForumPolling()
        }
        app.apiKey = "valid_key"
        try mockSession.setSuccessResponse(json: ["threads": [
            ["id": 201, "title": "Old thread 1"],
            ["id": 202, "title": "Old thread 2"],
        ]])

        // Saving while monitoring is enabled starts an immediate check without waiting for the 180s timer.
        app.setCategoryMonitoring(true)
        XCTAssertEqual(app.commitCategoryInput("https://www.torn.com/forums.php#/p=forums&f=4"), .saved(4))
        let seededOnSave = await eventually { app.forumWatch.categoryLastChecked != nil }
        XCTAssertTrue(seededOnSave)
        XCTAssertEqual(mockSession.requests(to: "/v2/forum/4/threads"), 1)
        XCTAssertTrue(app.forumWatch.config.hasSeededFactionThreads)
        XCTAssertTrue(notifier.sent.isEmpty, "initial seed check must not announce existing threads")

        // Disabling clears status; re-enabling with a saved category ID triggers an immediate check.
        app.setCategoryMonitoring(false)
        XCTAssertNil(app.forumWatch.categoryLastChecked)
        XCTAssertFalse(app.forumWatch.config.hasSeededFactionThreads)

        app.setCategoryMonitoring(true)
        let seededOnEnable = await eventually { app.forumWatch.categoryLastChecked != nil }
        XCTAssertTrue(seededOnEnable)
        XCTAssertEqual(mockSession.requests(to: "/v2/forum/4/threads"), 2)
        XCTAssertTrue(notifier.sent.isEmpty, "re-enabling must re-seed silently without announcing existing threads")
    }

    func testStaleCategoryResponseIsIgnoredAfterCategoryChangeOrAccountSwitch() async throws {
        let suspending = SuspendingCategorySession()
        let app = AppState(
            session: suspending,
            connectivity: ControllableConnectivity(),
            defaults: testDefaults
        )
        defer {
            app.stopPolling()
            app.stopForumPolling()
        }
        app.apiKey = "account_one"
        app.forumWatch.config = ForumWatchConfig(factionForumAutoMonitor: true, factionForumCategoryId: 4)

        // Start a check for category 4 and wait until it is in flight.
        let categoryChangeTask = Task { await app.checkFactionForumForNewThreads() }
        let enteredFirst = await eventually { suspending.inFlightCount == 1 }
        XCTAssertTrue(enteredFirst)
        XCTAssertTrue(app.forumWatch.isCheckingCategory)

        // Switch category to 7 before category 4 responds.
        app.forumWatch.setCategory(7)
        XCTAssertFalse(app.forumWatch.isCheckingCategory)

        // Complete the stale category 4 response with an error.
        suspending.resumeFirst(statusCode: 503, json: [:])
        await categoryChangeTask.value

        XCTAssertNil(app.forumWatch.categoryError, "stale error from category 4 must not pollute category 7")
        XCTAssertNil(app.forumWatch.categoryLastChecked)
        XCTAssertTrue(app.forumWatch.config.seenFactionThreadIds.isEmpty)

        // Start a check for category 7 under account_one, then switch accounts while in flight.
        let accountSwitchTask = Task { await app.checkFactionForumForNewThreads() }
        let enteredSecond = await eventually { suspending.inFlightCount == 1 }
        XCTAssertTrue(enteredSecond)

        app.apiKey = "account_two"
        suspending.resumeFirst(statusCode: 200, json: ["threads": [["id": 999, "title": "Account One Thread"]]])
        await accountSwitchTask.value

        XCTAssertNil(app.forumWatch.categoryLastChecked, "stale response from previous account must be ignored")
        XCTAssertNil(app.forumWatch.categoryError)
        XCTAssertFalse(app.forumWatch.isCheckingCategory)
        XCTAssertTrue(app.forumWatch.config.seenFactionThreadIds.isEmpty)
    }

    func testDelayedRegularCategoryFetchIsIgnoredAfterDisableAndReenableOfSameCategory() async throws {
        let suspending = SuspendingCategorySession()
        let app = AppState(
            session: suspending,
            connectivity: ControllableConnectivity(),
            defaults: testDefaults
        )
        defer {
            app.stopPolling()
            app.stopForumPolling()
        }
        app.apiKey = "valid_key"
        app.forumWatch.config = ForumWatchConfig(factionForumAutoMonitor: true, factionForumCategoryId: 4)

        // Start a regular .forum poll and wait until its forum.threads request is suspended.
        app.refreshForumWatch()
        let enteredRegular = await eventually { suspending.inFlightCount == 1 }
        XCTAssertTrue(enteredRegular)
        XCTAssertTrue(app.forumWatch.isCheckingCategory)

        // Disable and re-enable the same category ID while the regular .forum request is still in flight.
        // Re-enabling starts an immediate .forumCategory check (second in-flight request).
        app.setCategoryMonitoring(false)
        app.setCategoryMonitoring(true)
        let enteredImmediate = await eventually { suspending.inFlightCount == 2 }
        XCTAssertTrue(enteredImmediate)
        XCTAssertTrue(app.forumWatch.isCheckingCategory)

        // Complete the newer immediate .forumCategory request first with an HTTP 503 error.
        suspending.resumeLast(statusCode: 503, json: [:])
        let recordedNewerError = await eventually {
            app.forumWatch.categoryError != nil && !app.forumWatch.isCheckingCategory
        }
        XCTAssertTrue(recordedNewerError)
        let newerError = app.forumWatch.categoryError
        XCTAssertNil(app.forumWatch.categoryLastChecked)
        XCTAssertTrue(app.forumWatch.config.seenFactionThreadIds.isEmpty)
        XCTAssertFalse(app.forumWatch.config.hasSeededFactionThreads)

        // Now complete the older delayed regular .forum request with a 200 payload.
        // Its check token was invalidated, so it must not clear the newer error or seed stale threads.
        suspending.resumeFirst(
            statusCode: 200,
            json: ["threads": [["id": 777, "title": "Stale thread from older poll"]]]
        )
        let regularFinished = await eventually {
            suspending.inFlightCount == 0 && app.lastForumFetchAt != nil
        }
        XCTAssertTrue(regularFinished)

        XCTAssertEqual(app.forumWatch.categoryError, newerError,
                       "older regular fetch must not clear a newer check's error")
        XCTAssertNil(app.forumWatch.categoryLastChecked,
                     "older regular fetch must not record lastChecked")
        XCTAssertTrue(app.forumWatch.config.seenFactionThreadIds.isEmpty,
                      "older regular fetch must not seed stale threads")
        XCTAssertFalse(app.forumWatch.config.hasSeededFactionThreads)
    }

    func testForumPresentationStateReflectsCategoryOnlyHealthOfflinePermissionAndStaleness() async throws {
        let clock = MutableTimeSource()
        let connectivity = ControllableConnectivity(connected: true)
        let app = AppState(
            session: mockSession,
            connectivity: connectivity,
            defaults: testDefaults,
            time: clock
        )
        defer {
            app.stopPolling()
            app.stopForumPolling()
        }
        app.apiKey = "valid_key"
        app.forumWatch.threads = []
        app.forumWatch.config = ForumWatchConfig(factionForumAutoMonitor: true, factionForumCategoryId: 4)

        // Permission denial when key lacks forum:threads selection.
        app.requester.testKeyInfo = TornKeyInfo(
            access: .init(level: 1, type: "Custom", faction: false),
            user: .init(id: 42, factionId: nil),
            selections: .init(user: ["bars"], faction: [], market: [], property: [], torn: [],
                              racing: [], forum: [], key: ["info"], company: [])
        )
        XCTAssertEqual(app.forumPresentationState.kind, .permission)
        XCTAssertEqual(app.forumPresentationState.recovery, .settings)

        // Key with forum:threads (without forum:thread) is allowed for category-only watch.
        app.requester.testKeyInfo = TornKeyInfo(
            access: .init(level: 1, type: "Custom", faction: false),
            user: .init(id: 42, factionId: nil),
            selections: .init(user: ["bars"], faction: [], market: [], property: [], torn: [],
                              racing: [], forum: ["threads"], key: ["info"], company: [])
        )
        try mockSession.setSuccessResponse(json: ["threads": [["id": 1, "title": "Hello"]]])
        await app.checkFactionForumForNewThreads()
        XCTAssertEqual(app.forumPresentationState.kind, .fresh)
        XCTAssertEqual(app.forumPresentationState.updatedAt, clock.now)

        // Staleness after pollingInterval + 30s.
        clock.advance(TimeInterval(ForumWatchConfig.defaultPollingInterval) + 31)
        XCTAssertEqual(app.forumPresentationState.kind, .stale)
        XCTAssertEqual(app.forumPresentationState.recovery, .retry)

        // Offline state takes precedence.
        connectivity.goOffline()
        XCTAssertEqual(app.forumPresentationState.kind, .offline)
        XCTAssertEqual(app.forumPresentationState.recovery, .retry)
        connectivity.goOnline()

        // Category error with prior successful check shows stale with retry.
        clock.advance(10)
        await app.checkFactionForumForNewThreads()
        XCTAssertEqual(app.forumPresentationState.kind, .fresh)
        mockSession.setHTTPError(statusCode: 503)
        await app.checkFactionForumForNewThreads()
        XCTAssertEqual(app.forumPresentationState.kind, .stale)
        XCTAssertEqual(app.forumPresentationState.recovery, .retry)

        // Combined thread + category health: healthy thread + failing category still surfaces stale.
        app.forumWatch.threads = [
            WatchedThread(id: 55, title: "Healthy thread", lastKnownPostCount: 5, lastChecked: clock.now)
        ]
        XCTAssertEqual(app.forumPresentationState.kind, .stale)
    }

    // MARK: - Muted Alert Notice, Thread Rows, and Category Status

    func testMutedAlertsNoticeVisibility_requiresDisabledMasterAndConfiguredForumAlerts() {
        let disabledThread = WatchedThread(id: 1, title: "Quiet Thread", notificationsEnabled: false)
        let enabledThread = WatchedThread(id: 2, title: "Active Thread", notificationsEnabled: true)

        XCTAssertFalse(
            ForumWatchView.shouldShowMutedAlertsNotice(
                masterEnabled: false,
                threads: [],
                activeCategoryID: nil
            ),
            "no threads and no active category must not show muted notice"
        )
        XCTAssertFalse(
            ForumWatchView.shouldShowMutedAlertsNotice(
                masterEnabled: false,
                threads: [disabledThread],
                activeCategoryID: nil
            ),
            "only disabled thread notifications and no active category must not show muted notice"
        )
        XCTAssertFalse(
            ForumWatchView.shouldShowMutedAlertsNotice(
                masterEnabled: true,
                threads: [enabledThread],
                activeCategoryID: 4
            ),
            "enabled global notifications must not show muted notice"
        )
        XCTAssertTrue(
            ForumWatchView.shouldShowMutedAlertsNotice(
                masterEnabled: false,
                threads: [disabledThread, enabledThread],
                activeCategoryID: nil
            ),
            "disabled global notifications with an enabled thread must show muted notice"
        )
        XCTAssertTrue(
            ForumWatchView.shouldShowMutedAlertsNotice(
                masterEnabled: false,
                threads: [],
                activeCategoryID: 4
            ),
            "disabled global notifications with an active category watch must show muted notice"
        )
    }

    func testForumThreadRow_mutedIconLabelAndToggleStillWorksWhileMuted() {
        XCTAssertEqual(ForumThreadRow.notificationIconName(notificationsEnabled: true, isAlertsMuted: false), "bell.fill")
        XCTAssertEqual(ForumThreadRow.notificationIconName(notificationsEnabled: true, isAlertsMuted: true), "bell.slash")
        XCTAssertEqual(ForumThreadRow.notificationIconName(notificationsEnabled: false, isAlertsMuted: false), "bell.slash")
        XCTAssertEqual(ForumThreadRow.notificationIconName(notificationsEnabled: false, isAlertsMuted: true), "bell.slash")

        XCTAssertEqual(
            ForumThreadRow.notificationButtonLabel(title: "Faction War", notificationsEnabled: true, isAlertsMuted: false),
            "Notifications on for Faction War. Disable notifications"
        )
        XCTAssertEqual(
            ForumThreadRow.notificationButtonLabel(title: "Faction War", notificationsEnabled: true, isAlertsMuted: true),
            "Notifications on for Faction War, alerts muted. Disable notifications"
        )
        XCTAssertEqual(
            ForumThreadRow.notificationButtonLabel(title: "Faction War", notificationsEnabled: false, isAlertsMuted: true),
            "Notifications off for Faction War. Enable notifications"
        )

        // Per-thread toggle must remain functional while global notifications are off.
        appState.alertPreferences.masterEnabled = false
        appState.forumWatch.threads = [WatchedThread(id: 42, title: "Faction War", notificationsEnabled: true)]
        appState.forumWatch.toggleNotifications(threadID: 42)
        XCTAssertEqual(appState.forumWatch.threads.first?.notificationsEnabled, false)
        appState.forumWatch.toggleNotifications(threadID: 42)
        XCTAssertEqual(appState.forumWatch.threads.first?.notificationsEnabled, true)
    }

    func testCategoryStatusPresentation_reflectsMutedStateAcrossCheckedUncheckedAndErrorStates() {
        let checkedAt = Date(timeIntervalSince1970: 1_750_000_000)

        let activeChecked = ForumWatchView.categoryStatusPresentation(
            categoryID: 4,
            lastChecked: checkedAt,
            error: nil,
            isAlertsMuted: false,
            relativeDate: { _ in "2m ago" }
        )
        XCTAssertEqual(activeChecked.iconName, "checkmark.circle.fill")
        XCTAssertEqual(activeChecked.iconTone, .ready)
        XCTAssertEqual(activeChecked.iconAccessibilityLabel, "Last checked successfully")
        XCTAssertEqual(activeChecked.text, "Watching category #4 · Checked 2m ago")

        let mutedChecked = ForumWatchView.categoryStatusPresentation(
            categoryID: 4,
            lastChecked: checkedAt,
            error: nil,
            isAlertsMuted: true,
            relativeDate: { _ in "2m ago" }
        )
        XCTAssertEqual(mutedChecked.iconName, "bell.slash")
        XCTAssertEqual(mutedChecked.iconTone, .idle)
        XCTAssertEqual(mutedChecked.iconAccessibilityLabel, "Alerts muted")
        XCTAssertEqual(mutedChecked.text, "Watching category #4 · Checked 2m ago · Alerts muted")

        let mutedUnchecked = ForumWatchView.categoryStatusPresentation(
            categoryID: 4,
            lastChecked: nil,
            error: nil,
            isAlertsMuted: true,
            relativeDate: { _ in "2m ago" }
        )
        XCTAssertEqual(mutedUnchecked.iconName, "bell.slash")
        XCTAssertEqual(mutedUnchecked.iconTone, .idle)
        XCTAssertEqual(mutedUnchecked.iconAccessibilityLabel, "Alerts muted")
        XCTAssertEqual(mutedUnchecked.text, "Watching category #4 · Not checked yet · Alerts muted")

        let mutedError = ForumWatchView.categoryStatusPresentation(
            categoryID: 4,
            lastChecked: checkedAt,
            error: "Rate limited",
            isAlertsMuted: true,
            relativeDate: { _ in "5m ago" }
        )
        XCTAssertEqual(mutedError.iconName, "exclamationmark.triangle.fill")
        XCTAssertEqual(mutedError.iconTone, .alert)
        XCTAssertEqual(mutedError.iconAccessibilityLabel, "Error: Rate limited")
        XCTAssertEqual(mutedError.text, "Watching category #4 · Last read 5m ago · Alerts muted")
    }

    func testForumWatchMutedNoticeRecoveryActions_turnOnAndOpenNotificationSettings() {
        appState.alertPreferences.masterEnabled = false
        appState.forumWatch.threads = [WatchedThread(id: 77, title: "Chain Watch", notificationsEnabled: true)]
        appState.forumWatch.config = ForumWatchConfig(factionForumAutoMonitor: true, factionForumCategoryId: 4)
        let navigation = AppNavigationState(selectedTab: .forums)

        XCTAssertTrue(
            ForumWatchView.shouldShowMutedAlertsNotice(
                masterEnabled: appState.alertPreferences.masterEnabled,
                threads: appState.forumWatch.threads,
                activeCategoryID: appState.forumWatch.activeCategoryID
            )
        )

        ForumWatchView.openNotificationSettings(using: navigation)
        XCTAssertTrue(navigation.isShowingSettings)
        XCTAssertEqual(navigation.settingsSection, .notifications)

        ForumWatchView.turnOnAllNotifications(in: appState)
        XCTAssertTrue(appState.alertPreferences.masterEnabled)
        XCTAssertFalse(
            ForumWatchView.shouldShowMutedAlertsNotice(
                masterEnabled: appState.alertPreferences.masterEnabled,
                threads: appState.forumWatch.threads,
                activeCategoryID: appState.forumWatch.activeCategoryID
            )
        )
    }

    func testForumWatchViewAndRow_renderCleanlyWhenAlertsMutedAndActive() {
        appState.forumWatch.threads = [
            WatchedThread(id: 77, title: "Chain Watch", notificationsEnabled: true, lastKnownPostCount: 14, lastChecked: Date())
        ]
        appState.forumWatch.config = ForumWatchConfig(factionForumAutoMonitor: true, factionForumCategoryId: 4)
        appState.forumWatch.categoryLastChecked = Date()
        let navigation = AppNavigationState(selectedTab: .forums)

        for masterEnabled in [false, true] {
            appState.alertPreferences.masterEnabled = masterEnabled
            let host = NSHostingView(
                rootView: ForumWatchView()
                    .environment(appState)
                    .environment(navigation)
            )
            host.frame = NSRect(x: 0, y: 0, width: 360, height: 640)
            host.layoutSubtreeIfNeeded()
            XCTAssertTrue(host.fittingSize.width.isFinite)
        }
    }
}

private final class SuspendingCategorySession: NetworkSession, @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [CheckedContinuation<(Data, URLResponse), Error>] = []

    var inFlightCount: Int {
        lock.withLock { continuations.count }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock {
                continuations.append(continuation)
            }
        }
    }

    func resumeFirst(statusCode: Int, json: [String: Any]) {
        let continuation: CheckedContinuation<(Data, URLResponse), Error>? = lock.withLock {
            guard !continuations.isEmpty else { return nil }
            return continuations.removeFirst()
        }
        resume(continuation, statusCode: statusCode, json: json)
    }

    func resumeLast(statusCode: Int, json: [String: Any]) {
        let continuation: CheckedContinuation<(Data, URLResponse), Error>? = lock.withLock {
            guard !continuations.isEmpty else { return nil }
            return continuations.removeLast()
        }
        resume(continuation, statusCode: statusCode, json: json)
    }

    private func resume(
        _ continuation: CheckedContinuation<(Data, URLResponse), Error>?,
        statusCode: Int,
        json: [String: Any]
    ) {
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        let response = HTTPURLResponse(
            url: URL(string: "https://api.torn.com/v2/forum/4/threads")!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: nil
        )!
        continuation?.resume(returning: (data, response))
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
