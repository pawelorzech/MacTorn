import XCTest
@testable import MacTorn

/// Etap F — the health tracker and the PII-safety of the sanitized report.
@MainActor
final class DiagnosticsTests: XCTestCase {
    func testWatchedListsDoNotClaimFreshDataBeforeLoadingOrAfterRowFailure() {
        let clock = MutableTimeSource()
        let app = AppState(session: MockNetworkSession(), connectivity: ControllableConnectivity(),
                           defaults: .createMockDefaults(), time: clock)
        app.watchlist.items = [makeWatchlistItem(lastUpdated: nil)]
        app.forumWatch.threads = [WatchedThread(id: 1, title: "Thread #1")]
        XCTAssertNotEqual(app.diagnostics.watchlistPresentationState.kind, .fresh)
        XCTAssertNotEqual(app.diagnostics.forumPresentationState.kind, .fresh)

        app.watchlist.items[0].lastUpdated = clock.now
        app.forumWatch.threads[0].lastChecked = clock.now
        XCTAssertEqual(app.diagnostics.watchlistPresentationState.kind, .fresh)
        XCTAssertEqual(app.diagnostics.forumPresentationState.kind, .fresh)
        app.watchlist.items[0].error = "Could not connect"
        app.forumWatch.threads[0].error = "Could not connect"
        XCTAssertEqual(app.diagnostics.watchlistPresentationState.kind, .stale)
        XCTAssertEqual(app.diagnostics.forumPresentationState.kind, .stale)
        XCTAssertEqual(app.diagnostics.watchlistPresentationState.updatedAt, clock.now)
        XCTAssertEqual(app.diagnostics.forumPresentationState.updatedAt, clock.now)
    }

    func testOfflineStateTakesPrecedenceOverPendingInitialLoad() {
        let state = ModulePresentationState.resolve(health: [], hasContent: false, isLoading: true,
                                                    isOffline: true, fallbackError: nil, staleAfter: 120)
        XCTAssertEqual(state.kind, .offline)
        XCTAssertEqual(state.recovery, .retry)
    }

    func testPresentationUsesInjectedClockAndKnownSelectionPermissions() {
        let clock = MutableTimeSource()
        let app = AppState(session: MockNetworkSession(), defaults: .createMockDefaults(), time: clock)
        app.requester.health.record(endpointID: "user.fast", outcome: .ok, latencyMs: 1, responseBytes: 100)
        XCTAssertEqual(app.diagnostics.presentationState(endpointIDs: ["user.fast"], hasContent: true,
                                             staleAfter: 120).kind, .fresh)
        clock.advance(121)
        XCTAssertEqual(app.diagnostics.presentationState(endpointIDs: ["user.fast"], hasContent: true,
                                             staleAfter: 120).kind, .stale)
        app.requester.testKeyInfo = TornKeyInfo(
            access: .init(level: 1, type: "Custom", faction: false),
            user: .init(id: 42, factionId: nil),
            selections: .init(user: ["bars"], faction: [], market: [], property: [], torn: [],
                              racing: [], forum: [], key: ["info"], company: [])
        )
        let money = app.diagnostics.presentationState(endpointIDs: ["user.fast"], hasContent: false,
                                          staleAfter: 120, requiredUserSelections: ["money"])
        XCTAssertEqual(money.kind, .permission)
        XCTAssertEqual(money.recovery, .settings)
    }

    func testFailureDoesNotAdvanceDisplayedDataTimestamp() throws {
        let clock = MutableTimeSource()
        let tracker = EndpointHealthTracker(time: clock)
        let successfulAt = clock.now
        tracker.record(endpointID: "user.fast", outcome: .ok, latencyMs: 1, responseBytes: 100)
        clock.advance(180)
        tracker.record(endpointID: "user.fast", outcome: .error, latencyMs: 1, responseBytes: 0)
        let state = ModulePresentationState.resolve(
            health: [try XCTUnwrap(tracker.latest(for: "user.fast"))],
            hasContent: true, isLoading: false, fallbackError: nil, now: clock.now, staleAfter: 120
        )
        XCTAssertEqual(state.updatedAt, successfulAt)
        XCTAssertEqual(state.kind, .stale)
    }

    func testAccountSwitchClearsPreviousEndpointHealth() {
        let app = AppState(session: MockNetworkSession(), defaults: .createMockDefaults())
        app.accountSession.updateAPIKey("account-a")
        app.requester.health.record(endpointID: "faction.basic", outcome: .error,
                                  latencyMs: 1, responseBytes: 0, errorClass: .insufficientPermissions)
        app.accountSession.updateAPIKey("account-b")
        XCTAssertTrue(app.requester.health.all.isEmpty)
        XCTAssertEqual(app.diagnostics.presentationState(endpointIDs: ["faction.basic"], hasContent: false,
                                             staleAfter: 360).kind, .empty)
    }

    func testSuccessfullyLoadedEmptyModuleDoesNotSuggestRetry() {
        let now = Date()
        let state = ModulePresentationState.resolve(
            health: [EndpointHealth(endpointID: "user.fast", outcome: .ok, latencyMs: 1,
                                    responseBytes: 100, at: now, errorClass: nil)],
            hasContent: false, isLoading: false, fallbackError: nil, now: now, staleAfter: 120
        )
        XCTAssertEqual(state.kind, .empty)
        XCTAssertEqual(state.recovery, .none)
    }

    // MARK: EndpointHealthTracker

    func testTrackerRecordsAndReturnsLatest() {
        let clock = MutableTimeSource()
        let tracker = EndpointHealthTracker(time: clock)
        tracker.record(endpointID: "user.fast", outcome: .ok, latencyMs: 120, responseBytes: 8000)
        let h = tracker.latest(for: "user.fast")
        XCTAssertEqual(h?.outcome, .ok)
        XCTAssertEqual(h?.latencyMs, 120)
        XCTAssertEqual(h?.responseBytes, 8000)
    }

    func testTrackerOverwritesWithMostRecent() {
        let tracker = EndpointHealthTracker(time: MutableTimeSource())
        tracker.record(endpointID: "user.fast", outcome: .ok, latencyMs: 100, responseBytes: 1000)
        tracker.record(endpointID: "user.fast", outcome: .error, latencyMs: 50, responseBytes: 0, errorClass: .rateLimit)
        XCTAssertEqual(tracker.latest(for: "user.fast")?.outcome, .error)
        XCTAssertEqual(tracker.latest(for: "user.fast")?.errorClass, .rateLimit)
    }

    func testPerItemEndpointShowsTheFailingItemNotJustTheLastOne() {
        let clock = MutableTimeSource()
        let tracker = EndpointHealthTracker(time: clock)
        tracker.record(endpointID: "market.item", item: 1, outcome: .error, latencyMs: 10, responseBytes: 0, errorClass: .transport)
        clock.advance(1)
        tracker.record(endpointID: "market.item", item: 2, outcome: .ok, latencyMs: 10, responseBytes: 100)

        XCTAssertEqual(tracker.latest(for: "market.item")?.outcome, .error,
                       "item 2 succeeding must not hide item 1 failing")
        XCTAssertNotNil(tracker.latest(for: "market.item")?.lastSuccessfulAt)

        clock.advance(1)
        tracker.record(endpointID: "market.item", item: 1, outcome: .ok, latencyMs: 10, responseBytes: 100)
        XCTAssertEqual(tracker.latest(for: "market.item")?.outcome, .ok)
    }

    func testRemovedItemsFailureDoesNotLinger() {
        let tracker = EndpointHealthTracker(time: MutableTimeSource())
        tracker.record(endpointID: "forum.thread", item: 7, outcome: .error, latencyMs: 1, responseBytes: 0, errorClass: .transport)
        tracker.record(endpointID: "forum.thread", item: 8, outcome: .ok, latencyMs: 1, responseBytes: 5)
        tracker.retain(endpointID: "forum.thread", items: [8])
        XCTAssertEqual(tracker.latest(for: "forum.thread")?.outcome, .ok)
        tracker.retain(endpointID: "forum.thread", items: [])
        XCTAssertNil(tracker.latest(for: "forum.thread"))
    }

    func testPerItemFetchesAreRecordedThroughTheRequester() async throws {
        let mock = MockNetworkSession()
        let app = AppState(session: mock, connectivity: ControllableConnectivity(), defaults: .createMockDefaults())
        app.accountSession.updateAPIKey("valid_key")
        try mock.setSuccessResponse(json: TornAPIFixtures.marketItemNoListings)
        app.watchlist.addToWatchlist(itemId: 123, name: "Rare Item")
        let recorded = await eventually { app.requester.health.latest(for: "market.item") != nil }
        XCTAssertTrue(recorded, "market.item must have a health slot once an item has been read")
        XCTAssertEqual(app.requester.health.latest(for: "market.item")?.outcome, .ok)
    }

    func testTrackerAllIsRegistryOrdered() {
        let tracker = EndpointHealthTracker(time: MutableTimeSource())
        // Record out of registry order.
        tracker.record(endpointID: "faction.basic", outcome: .ok, latencyMs: 1, responseBytes: 1)
        tracker.record(endpointID: "user.fast", outcome: .ok, latencyMs: 1, responseBytes: 1)
        XCTAssertEqual(tracker.all.map(\.endpointID), ["user.fast", "faction.basic"])
    }

    // MARK: Report sanitization (the security-critical part)

    private func sampleReport() -> DiagnosticsReport {
        DiagnosticsReport(
            appVersion: "1.9.2", build: "1", osVersion: "Version 14.5", architecture: "arm64",
            isOnline: true, notificationPermission: "authorized",
            lastSuccessfulRefresh: Date(timeIntervalSince1970: 1_700_000_000),
            lastErrorSummary: "rateLimit",
            keyPresent: true, requiredAccessLevel: "Limited Access",
            requestsLastMinute: 3, requestsLastDay: 200,
            recordsPerDayByCategory: ["activity": 300, "faction": 150],
            endpoints: [
                EndpointHealth(endpointID: "user.fast", outcome: .ok, latencyMs: 120, responseBytes: 8000, at: Date(), errorClass: nil)
            ],
            suppressedEndpoints: ["faction.basic": "notInFaction"],
            suppressionExplanations: ["faction.basic": "You are not in a faction"]
        )
    }

    /// The copied report carries the machine labels only. The plain-words version is for
    /// the screen; duplicating it would make an issue paste longer without adding anything.
    func testSanitizedTextCarriesTheMachineLabelNotThePlainWordsVersion() {
        let text = sampleReport().sanitizedText()
        XCTAssertTrue(text.contains("notInFaction"))
        XCTAssertFalse(text.contains("You are not in a faction"))
    }

    func testSanitizedTextSaysSoWhenNothingIsSuppressed() {
        let report = DiagnosticsReport(
            appVersion: "1.9.2", build: "1", osVersion: "Version 14.5", architecture: "arm64",
            isOnline: true, notificationPermission: "authorized",
            lastSuccessfulRefresh: nil, lastErrorSummary: nil,
            keyPresent: true, requiredAccessLevel: "Limited Access",
            requestsLastMinute: 0, requestsLastDay: 0,
            recordsPerDayByCategory: [:], endpoints: [], suppressedEndpoints: [:],
            suppressionExplanations: [:]
        )
        XCTAssertTrue(report.sanitizedText().contains("Suppressed endpoints: none"))
    }

    /// The copied report ends up in public GitHub issues. Built from an app that really holds
    /// an API key, a player name and money, it must carry none of them, nor a raw URL.
    func testReportBuiltFromALoadedAppCarriesNoSecretsOrPII() async throws {
        let secretKey = "exampleKey123456"
        let appState = AppState(session: MockNetworkSession(), defaults: .createMockDefaults())
        defer { appState.polling.stopPolling() }
        appState.accountSession.updateAPIKey(secretKey)
        appState.player.data = try JSONDecoder().decode(
            TornResponse.self, from: TornAPIFixtures.toData(TornAPIFixtures.validFullResponse()))
        appState.player.moneyData = MoneyData(cash: 987_654_321)
        let playerName = try XCTUnwrap(appState.player.data?.name)

        let text = await appState.diagnostics.makeDiagnosticsReport().sanitizedText()

        XCTAssertTrue(text.contains("API key configured: yes"), "the report must say a key exists")
        XCTAssertFalse(text.contains(secretKey), "must not leak the API key")
        XCTAssertFalse(text.contains(playerName), "must not leak the player name")
        XCTAssertFalse(text.contains("987654321"), "must not leak money")
        XCTAssertFalse(text.contains("api.torn.com"), "must not include full URLs")
        XCTAssertFalse(text.lowercased().contains("key="), "must not include a key query param")
    }

    /// A rejected key halts polling; Diagnostics and the module state must point the user at
    /// Settings rather than at a retry that cannot help. Reached through the real code-2 path.
    func testARejectedKeyRoutesModulesToSettings() async throws {
        let mock = MockNetworkSession()
        let appState = AppState(session: mock, connectivity: ControllableConnectivity(), defaults: .createMockDefaults())
        defer { appState.polling.stopPolling() }
        appState.accountSession.updateAPIKey("bad_key")
        appState.requester.testKeyInfo = TornKeyInfo.testFixture()
        try mock.setSuccessResponse(json: ["code": 2, "error": "Incorrect key"])
        appState.userSnapshots.fetchData()
        let halted = await eventually { appState.accountSession.isHalted }
        XCTAssertTrue(halted)

        let state = appState.diagnostics.presentationState(endpointIDs: ["user.fast"], hasContent: false, staleAfter: 120)

        XCTAssertEqual(state.kind, .permission)
        XCTAssertEqual(state.recovery, .settings)
    }

    func testSanitizedTextIncludesTheExpectedSafeFields() {
        let text = sampleReport().sanitizedText()
        XCTAssertTrue(text.contains("App: 1.9.2 (1)"))
        XCTAssertTrue(text.contains("Arch: arm64"))
        XCTAssertTrue(text.contains("Notifications: authorized"))
        XCTAssertTrue(text.contains("API key configured: yes"))
        XCTAssertTrue(text.contains("3/min"))
        XCTAssertTrue(text.contains("activity: 300"))
        XCTAssertTrue(text.contains("user.fast: ok 120ms 8000B"))
    }

    // MARK: Module presentation state

    func testModuleStateKeepsCachedContentVisibleOnError() {
        let now = Date(timeIntervalSince1970: 2_000)
        let state = ModulePresentationState.resolve(
            health: [
                EndpointHealth(endpointID: "user.fast", outcome: .error, latencyMs: 10,
                               responseBytes: 0, at: now, errorClass: .temporaryBackend)
            ],
            hasContent: true, isLoading: false, fallbackError: nil,
            now: now, staleAfter: 120
        )

        XCTAssertEqual(state.kind, .stale)
        XCTAssertTrue(state.hasContent)
        XCTAssertEqual(state.recovery, .retry)
    }

    func testModuleStateRoutesPermissionFailureToSettings() {
        let now = Date(timeIntervalSince1970: 2_000)
        let state = ModulePresentationState.resolve(
            health: [
                EndpointHealth(endpointID: "faction.basic", outcome: .error, latencyMs: 10,
                               responseBytes: 0, at: now, errorClass: .insufficientPermissions)
            ],
            hasContent: false, isLoading: false, fallbackError: nil,
            now: now, staleAfter: 120
        )

        XCTAssertEqual(state.kind, .permission)
        XCTAssertEqual(state.recovery, .settings)
    }

    func testModuleStateMarksOldSuccessfulDataStale() {
        let now = Date(timeIntervalSince1970: 2_000)
        let state = ModulePresentationState.resolve(
            health: [
                EndpointHealth(endpointID: "user.fast", outcome: .ok, latencyMs: 10,
                               responseBytes: 100, at: now.addingTimeInterval(-121), errorClass: nil)
            ],
            hasContent: true, isLoading: false, fallbackError: nil,
            now: now, staleAfter: 120
        )

        XCTAssertEqual(state.kind, .stale)
        XCTAssertEqual(state.updatedAt, now.addingTimeInterval(-121))
    }

    func testModuleStateDistinguishesLoadingEmptyAndFresh() {
        let now = Date(timeIntervalSince1970: 2_000)
        let loading = ModulePresentationState.resolve(
            health: [], hasContent: false, isLoading: true, fallbackError: nil,
            now: now, staleAfter: 120
        )
        let empty = ModulePresentationState.resolve(
            health: [], hasContent: false, isLoading: false, fallbackError: nil,
            now: now, staleAfter: 120
        )
        let fresh = ModulePresentationState.resolve(
            health: [
                EndpointHealth(endpointID: "user.fast", outcome: .ok, latencyMs: 10,
                               responseBytes: 100, at: now, errorClass: nil)
            ],
            hasContent: true, isLoading: false, fallbackError: nil,
            now: now, staleAfter: 120
        )

        XCTAssertEqual(loading.kind, .loading)
        XCTAssertEqual(empty.kind, .empty)
        XCTAssertEqual(fresh.kind, .fresh)
    }

    // MARK: - lastErrorSummary must never leak the raw Torn server string (issue #58)

    /// `DiagnosticsReport.lastErrorSummary`'s own doc comment promises "a `TornAPIError`
    /// classification or a short fixed message, never a raw server string." Today
    /// `AppState.makeDiagnosticsReport()` fills it straight from `errorMsg`, which for
    /// `.permanentKey` / `.insufficientPermissions` / `.temporaryBackend` is
    /// `TornAPIError.userMessage` — the TORN SERVER's own message, merely
    /// control-character-stripped and length-capped. That report text is copied to the
    /// clipboard and pasted into public GitHub issues, so a server string ends up in the
    /// egress channel the doc comment says it never will.
    func testLastErrorSummaryNeverLeaksRawServerMessage() async {
        let appState = AppState(session: MockNetworkSession(), defaults: .createMockDefaults())
        defer { appState.polling.stopPolling() }

        // A distinctive "server" message that would never appear in one of the app's
        // own fixed classification strings by coincidence.
        let rawServerText = "unique_marker_torn_server_says_key_paused_by_owner_9f3a"
        appState.polling.errorMsg = TornAPIError.permanentKey(code: 18, message: rawServerText).userMessage

        let report = await appState.diagnostics.makeDiagnosticsReport()

        XCTAssertNotEqual(
            report.lastErrorSummary, rawServerText,
            "lastErrorSummary must never carry the raw Torn server string verbatim"
        )

        let allowedSummaries: Set<String> = [
            TornErrorClass.permanentKey.rawValue,
            TornErrorClass.insufficientPermissions.rawValue,
            TornErrorClass.rateLimit.rawValue,
            TornErrorClass.dailyRowLimit.rawValue,
            TornErrorClass.temporaryBackend.rawValue,
            TornErrorClass.offline.rawValue,
            TornErrorClass.transport.rawValue,
            TornErrorClass.malformedResponse.rawValue,
            TornErrorClass.cancelled.rawValue,
        ]
        if let summary = report.lastErrorSummary {
            XCTAssertTrue(
                allowedSummaries.contains(summary),
                "lastErrorSummary must be one of the app's own fixed classifications, got: \(summary)"
            )
        }
    }
}
