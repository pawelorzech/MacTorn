import AppKit
import Observation
import SwiftUI
import XCTest
import Sentry
@testable import MacTorn

/// Unit coverage for the deterministic UI-test harness (Etap G / ISC-20). The XCUITest
/// suite proves the harness end-to-end; these pin its pure routing/decoding contract so a
/// regression is caught in milliseconds without launching the app.
#if DEBUG
final class UITestHarnessTests: XCTestCase {
    @MainActor
    func testUnitTestHostStartsOfflineWithoutProductionCredentialsOrDefaults() {
        let host = UITestConfiguration.makeUnitTestHostState()
        XCTAssertTrue(host.apiKey.isEmpty)
        XCTAssertFalse(host.connectivity.isConnected)
        XCTAssertTrue(host.companion.enabled.isEmpty)
        XCTAssertNil(host.player.data)
        XCTAssertTrue(UITestConfiguration.isUnitTesting)
        XCTAssertTrue(UITestConfiguration.isIsolated)
    }

    private let fakeKey = "sample-harness-value"

    // MARK: - Fixture routing

    /// Only the fast user call (which carries the `bars` selection) gets the rich fixture;
    /// the faction call must not be mistaken for it.
    func testFactionEndpointServesEmptyObjectEvenInFullScenario() throws {
        let url = tornURL("faction.basic", key: fakeKey)
        let data = FixtureNetworkSession.body(for: url, scenario: .full)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(json?.isEmpty, true, "Faction endpoint should not receive the user fixture")
    }

    /// The row-based activity call also hits the `/user/` path but without `bars`; it must
    /// not be served the fast-user fixture (which would double-count / mis-decode).
    func testUserActivityCallIsNotServedFastFixture() throws {
        let url = tornURL("user.activity", key: fakeKey)
        let data = FixtureNetworkSession.body(for: url, scenario: .full)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(json?.isEmpty, true, "Activity call must not get the fast-user fixture")
    }

    // MARK: - Issue #84 probes: the `.accessibility` activity seed must survive a poll
    //
    // `UITestConfiguration.makeAppState()` seeds exactly one activity event for the
    // `.accessibility` scenario and claims it is "never overwritten by fetchActivityData's
    // `if let events = ...` guard" because the activity endpoint serves `[:]`. These pin
    // every link in that chain so the XCUITest failure (`uitest.event.9002` never found)
    // can be localised without launching the app.

    /// Link 1: the fixture really does serve `{}` on the activity call for `.accessibility`.
    func testAccessibilityScenarioServesEmptyObjectOnActivityCall() throws {
        let url = tornURL("user.activity", key: fakeKey)
        let data = FixtureNetworkSession.body(for: url, scenario: .accessibility)

        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertTrue(json.isEmpty,
                      "The accessibility scenario must not route the activity call to a rich fixture")
    }

    /// Link 2: an empty activity body must decode to *absent* events, not to an empty
    /// array. `UserActivityPayload.events` is optional precisely so `AppState` can tell
    /// "the endpoint said nothing" from "the endpoint said zero events" — and only the
    /// former leaves a seeded list alone.
    func testEmptyActivityBodyReportsAbsentEventsRatherThanZeroEvents() async throws {
        let session = FixtureNetworkSession(scenario: .accessibility)
        let url = try XCTUnwrap(tornURL("user.activity", key: fakeKey))

        let result = try await TornAPIClient.loadDecodable(UserActivityPayload.self, from: url, session: session)
        guard case .success(let payload, _) = result else {
            return XCTFail("Activity call should succeed on an empty body, got \(result)")
        }

        XCTAssertNil(payload.events,
                     "An activity response with no \"events\" key must report nil, not [] — " +
                     "[] passes the `if let events` guard and wipes seeded/known events")
    }

    /// Link 3: `identified(by:)` must win over the timestamp-derived fallback, so the row's
    /// accessibility identifier really is `uitest.event.9002`.
    func testSeededAccessibilityEventKeepsItsAPIIdentity() throws {
        let json = Data("""
        {"timestamp": 1735689600, "event": "You were mugged by <a href=\\"#\\">Fixture Mugger</a> for $500."}
        """.utf8)
        let event = try JSONDecoder().decode(TornEvent.self, from: json).identified(by: "9002")

        XCTAssertEqual(event.id, "9002")
        XCTAssertEqual("uitest.event.\(event.id)", "uitest.event.9002")
        XCTAssertEqual(event.cleanEvent, "You were mugged by Fixture Mugger for $500.")
    }

    /// Link 4, end to end: seed the event exactly as the harness does, run one real poll
    /// through the fixture session, and require the row to still be there afterwards.
    /// If this goes red, no amount of scrolling in XCUITest can find `uitest.event.9002`.
    @MainActor
    func testAccessibilityPollDoesNotClearSeededActivityEvents() async throws {
        let appState = AppState(session: FixtureNetworkSession(scenario: .accessibility),
                                connectivity: ControllableConnectivity(),
                                defaults: .createMockDefaults())
        appState.apiKey = "sample-ax-financial-user"   // resets account-scoped state

        let seeded = try JSONDecoder().decode(
            TornEvent.self,
            from: Data("""
            {"timestamp": \(Int(Date().timeIntervalSince1970) - 90), "event": "You were mugged for $500."}
            """.utf8)
        ).identified(by: "9002")
        appState.player.activityEvents = [seeded]

        XCTAssertTrue(appState.fetchData(), "The fixture poll should start")

        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline,
              appState.requester.health.latest(for: "user.activity") == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(appState.requester.health.latest(for: "user.activity"),
                        "The activity call must have run for this probe to mean anything")

        XCTAssertEqual(appState.player.activityEvents.map(\.id), ["9002"],
                       "The accessibility fixture's seeded event must survive the activity poll — " +
                       "StatusView hides EventsView entirely when activityEvents is empty")
    }

    func testNilURLDoesNotCrashAndServesEmpty() {
        let data = FixtureNetworkSession.body(for: nil, scenario: .full)
        XCTAssertFalse(data.isEmpty, "A nil URL should still yield a valid (empty-object) body")
    }

    // MARK: - Scenario parsing

    func testAccountSwitchFixtureRoutesSyntheticIdentityByKey() throws {
        let accountAURL = try XCTUnwrap(tornURL("user.fast", key: FixtureNetworkSession.accountAKey))
        let accountBURL = try XCTUnwrap(tornURL("user.fast", key: FixtureNetworkSession.accountBKey))

        let accountAData = FixtureNetworkSession.body(for: accountAURL, scenario: .accountSwitch)
        let accountBData = FixtureNetworkSession.body(for: accountBURL, scenario: .accountSwitch)
        let accountA = try JSONDecoder().decode(TornResponse.self, from: accountAData)
        let accountB = try JSONDecoder().decode(TornResponse.self, from: accountBData)

        XCTAssertEqual(accountA.name, "Fixture Account A")
        XCTAssertEqual(accountA.playerId, 100_001)
        XCTAssertEqual(accountB.name, "Fixture Account B")
        XCTAssertEqual(accountB.playerId, 200_002)
    }

    func testAccountSwitchFixtureRejectsUnknownSyntheticKey() throws {
        let url = try XCTUnwrap(tornURL("user.fast", key: "fixture-unknown"))
        let data = FixtureNetworkSession.body(for: url, scenario: .accountSwitch)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let error = try XCTUnwrap(json["error"] as? [String: Any])

        XCTAssertEqual(error["code"] as? Int, 2)
    }

    // MARK: - Sentry maintenance contract

    func testSentryStartupRemainsOptInAndDisabledForUITests() {
        XCTAssertFalse(SentryManager.shouldStart(isEnabled: false, isUITesting: false))
        XCTAssertFalse(SentryManager.shouldStart(isEnabled: true, isUITesting: true))
        XCTAssertTrue(SentryManager.shouldStart(isEnabled: true, isUITesting: false))
    }

    func testSentryPromptDefersDuringOnboardingAndBeforeLiveData() {
        // Never prompt during UI/unit tests.
        XCTAssertFalse(SentryManager.shouldShowPrompt(
            isEnabled: false,
            hasRecordedDecision: false,
            isIsolated: true,
            hasLoadedLiveData: true,
            isDeferringForOnboarding: false
        ))
        // Never prompt before live Torn data has loaded.
        XCTAssertFalse(SentryManager.shouldShowPrompt(
            isEnabled: false,
            hasRecordedDecision: false,
            isIsolated: false,
            hasLoadedLiveData: false,
            isDeferringForOnboarding: false
        ))
        // Never prompt during the initial onboarding session.
        XCTAssertFalse(SentryManager.shouldShowPrompt(
            isEnabled: false,
            hasRecordedDecision: false,
            isIsolated: false,
            hasLoadedLiveData: true,
            isDeferringForOnboarding: true
        ))
        // Never prompt once crash reporting is already opted in.
        XCTAssertFalse(SentryManager.shouldShowPrompt(
            isEnabled: true,
            hasRecordedDecision: false,
            isIsolated: false,
            hasLoadedLiveData: true,
            isDeferringForOnboarding: false
        ))
        // Never re-prompt once a lasting decision (e.g. Keep off, Escape, or Settings) is recorded.
        XCTAssertFalse(SentryManager.shouldShowPrompt(
            isEnabled: false,
            hasRecordedDecision: true,
            isIsolated: false,
            hasLoadedLiveData: true,
            isDeferringForOnboarding: false
        ))
        // Legacy per-version key from an older release counts as a completed decision across updates.
        XCTAssertFalse(SentryManager.shouldShowPrompt(
            isEnabled: false,
            hasRecordedDecision: false,
            legacyPromptShownVersion: "1.0.0",
            isIsolated: false,
            hasLoadedLiveData: true,
            isDeferringForOnboarding: false
        ))
        // Blank legacy value does not suppress the prompt.
        XCTAssertTrue(SentryManager.shouldShowPrompt(
            isEnabled: false,
            hasRecordedDecision: false,
            legacyPromptShownVersion: "   ",
            isIsolated: false,
            hasLoadedLiveData: true,
            isDeferringForOnboarding: false
        ))
        // Present on a subsequent open once live data has loaded and onboarding deferral cleared.
        XCTAssertTrue(SentryManager.shouldShowPrompt(
            isEnabled: false,
            hasRecordedDecision: false,
            isIsolated: false,
            hasLoadedLiveData: true,
            isDeferringForOnboarding: false
        ))
    }

    func testSentryPrivacyDisclosureSummaryCoversServerLocationIPAndRetention() {
        let summary = SentryManager.privacyDisclosureSummary
        XCTAssertTrue(summary.contains("self-hosted GlitchTip"))
        XCTAssertTrue(summary.contains("Germany (EU)"))
        XCTAssertTrue(summary.contains("No IP address"))
        XCTAssertTrue(summary.contains("30 days"))
    }

    func testSentryConfigurationRemainsCrashOnlyAndPIIFree() throws {
        let options = Options()

        SentryManager.configure(options, release: "1.2.3", environment: "test")

        XCTAssertEqual(options.releaseName, "mactorn@1.2.3")
        XCTAssertEqual(options.environment, "test")
        XCTAssertEqual(options.tracesSampleRate?.doubleValue, 0)
        XCTAssertFalse(options.sendDefaultPii)
        XCTAssertFalse(options.enableNetworkTracking)
        XCTAssertFalse(options.enableNetworkBreadcrumbs)
        XCTAssertFalse(options.enableCaptureFailedRequests)
        XCTAssertFalse(options.enableAppHangTracking)

        let request = SentryRequest()
        request.url = "https://api.torn.com/user/?selections=basic&key=TOP_SECRET"
        request.queryString = "selections=basic&key=TOP_SECRET"
        let event = Event(level: .error)
        event.request = request

        let scrubbedEvent = try XCTUnwrap(options.beforeSend?(event))
        XCTAssertEqual(scrubbedEvent.request?.url, "https://api.torn.com/user?[key,selections]")
        XCTAssertNil(scrubbedEvent.request?.queryString)

        let breadcrumb = Breadcrumb(level: .info, category: "http")
        breadcrumb.data = [
            "url": "https://api.torn.com/user/?selections=basic&key=TOP_SECRET",
        ]
        let scrubbedBreadcrumb = try XCTUnwrap(options.beforeBreadcrumb?(breadcrumb))
        XCTAssertEqual(
            scrubbedBreadcrumb.data?["url"] as? String,
            "https://api.torn.com/user?[key,selections]"
        )
    }

    // MARK: - Grouped navigation

    func testNavigationGroupsCoverEveryTabExactlyOnce() {
        let groupedTabs = AppGroup.allCases.flatMap(\.tabs)

        XCTAssertEqual(AppTab.allCases.count, 9)
        XCTAssertEqual(AppGroup.allCases.map(\.tabs.count), [3, 4, 2])
        XCTAssertEqual(groupedTabs.count, AppTab.allCases.count)
        XCTAssertEqual(Set(groupedTabs), Set(AppTab.allCases))
    }

    func testEveryGroupOwnsItsTabs() {
        for group in AppGroup.allCases {
            XCTAssertFalse(group.tabs.isEmpty)
            XCTAssertTrue(group.tabs.allSatisfy { $0.group == group })
        }
    }

    // MARK: - Keyboard-first command contract

    func testNavigationCommandsCoverEveryTabWithUniqueShortcuts() {
        let commands = MacTornCommand.navigation

        XCTAssertEqual(Set(commands.compactMap(\.tab)), Set(AppTab.allCases))
        XCTAssertEqual(Set(commands.compactMap(\.keyEquivalent)).count, AppTab.allCases.count)
        XCTAssertEqual(commands.compactMap(\.keyEquivalent), Array("123456789"))
    }

    func testPropertiesDeepLinkAndLegacyTabMigrationOpenMoneyWithPropertiesExpanded() {
        XCTAssertEqual(AppTab(route: "properties"), .money)
        XCTAssertEqual(AppTab(route: "Properties"), .money)
        XCTAssertEqual(AppTab.migrated(from: "Properties"), .money)
        XCTAssertEqual(AppTab.migrated(from: "properties"), .money)

        let navigation = AppNavigationState()
        navigation.showSettings(.notifications)
        navigation.showCommandPalette()

        navigation.open(url: URL(string: "mactorn://properties")!)
        XCTAssertEqual(navigation.selectedTab, .money)
        XCTAssertFalse(navigation.isShowingSettings)
        XCTAssertFalse(navigation.isShowingCommandPalette)
        XCTAssertEqual(navigation.pendingMoneySection, .properties)
        XCTAssertEqual(navigation.consumePendingMoneySection(), .properties)
        XCTAssertNil(navigation.pendingMoneySection)

        navigation.selectMoneyProperties()
        XCTAssertEqual(navigation.selectedTab, .money)
        XCTAssertEqual(navigation.pendingMoneySection, .properties)

        // Plain tab selection clears any pending section expansion.
        navigation.select(.money)
        XCTAssertNil(navigation.pendingMoneySection)

        // Unknown routes still fall back to Status without expanding Properties.
        navigation.open(url: URL(string: "mactorn://unknown")!)
        XCTAssertEqual(navigation.selectedTab, .status)
        XCTAssertNil(navigation.pendingMoneySection)
    }

    func testMoneyViewPropertiesSummaryFormatsCountAndTotalMarketValue() {
        XCTAssertEqual(MoneyView.propertiesSummary(for: nil), "Unavailable")
        XCTAssertEqual(MoneyView.propertiesSummary(for: []), "0 properties")
        XCTAssertEqual(
            MoneyView.propertiesSummary(for: [PropertyInfo(id: 1, marketprice: 750_000)]),
            "1 property · $750,000"
        )
        XCTAssertEqual(
            MoneyView.propertiesSummary(for: [
                PropertyInfo(id: 1, marketprice: 750_000),
                PropertyInfo(id: 2, marketprice: 250_000),
            ]),
            "2 properties · $1,000,000"
        )
    }

    @MainActor
    func testMoneyViewPropertiesScrollRequestTargetsPropertiesTopWithFreshTokens() {
        let first = MoneyView.propertiesScrollRequest()
        let second = MoneyView.propertiesScrollRequest()

        XCTAssertEqual(first.id, AnyHashable(MoneyView.propertiesAnchorID))
        XCTAssertEqual(first.anchor, .top)
        XCTAssertEqual(second.id, AnyHashable(MoneyView.propertiesAnchorID))
        XCTAssertEqual(second.anchor, .top)
        XCTAssertNotEqual(first, second, "Repeated Properties deep links must produce distinct scroll tokens")
    }

    @MainActor
    func testMoneyViewDeepLinkScrollsOnMountAndRepeatedSameTabRequestsWithoutScrollingPlainTabSwitch() {
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: false),
            defaults: .createMockDefaults()
        )
        defer { app.stopPolling() }
        app.player.moneyData = MoneyData(cash: 1_000_000, vault: 500_000)
        app.player.propertiesData = [PropertyInfo(id: 1, marketprice: 750_000)]

        // 1. Plain switch to Money must not issue a scroll request.
        let plainNavigation = AppNavigationState(selectedTab: .money)
        var plainRequests: [BoardScrollRequest] = []
        let plainHost = NSHostingView(
            rootView: MoneyView(onScrollRequest: { plainRequests.append($0) })
                .macTornRoot(app, navigation: plainNavigation)
        )
        let frame = NSRect(x: 0, y: 0, width: Board.panelWidth, height: Board.panelHeight)
        let plainWindow = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        plainWindow.isReleasedWhenClosed = false
        plainWindow.contentView = plainHost
        plainWindow.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
        plainWindow.orderBack(nil)
        plainHost.layoutSubtreeIfNeeded()
        // Long enough for `onAppear` to have run; nothing observable to wait for here.
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        plainWindow.close()

        XCTAssertTrue(plainRequests.isEmpty, "Plain tab switch to Money must not scroll to Properties")

        // 2. Cross-tab deep link (pendingMoneySection == .properties before mount) scrolls on appear,
        //    and a repeated same-tab deep link scrolls again with a fresh token.
        let deepLinkNavigation = AppNavigationState()
        deepLinkNavigation.selectMoneyProperties()
        var deepLinkRequests: [BoardScrollRequest] = []
        let deepLinkHost = NSHostingView(
            rootView: MoneyView(onScrollRequest: { deepLinkRequests.append($0) })
                .macTornRoot(app, navigation: deepLinkNavigation)
        )
        let deepLinkWindow = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        deepLinkWindow.isReleasedWhenClosed = false
        deepLinkWindow.contentView = deepLinkHost
        deepLinkWindow.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
        deepLinkWindow.orderBack(nil)
        defer { deepLinkWindow.close() }

        deepLinkHost.layoutSubtreeIfNeeded()
        let waitForRequests = { (count: Int) in
            let deadline = Date().addingTimeInterval(5)
            while deepLinkRequests.count < count, Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                deepLinkHost.layoutSubtreeIfNeeded()
            }
        }
        waitForRequests(1)

        XCTAssertNil(deepLinkNavigation.pendingMoneySection, "MoneyView.onAppear must consume .properties")
        XCTAssertEqual(deepLinkRequests.count, 1)
        XCTAssertEqual(deepLinkRequests.first?.id, AnyHashable(MoneyView.propertiesAnchorID))
        XCTAssertEqual(deepLinkRequests.first?.anchor, .top)

        deepLinkNavigation.selectMoneyProperties()
        waitForRequests(2)

        XCTAssertNil(deepLinkNavigation.pendingMoneySection, "MoneyView.onChange must consume repeated .properties")
        XCTAssertEqual(deepLinkRequests.count, 2)
        guard deepLinkRequests.count == 2 else { return }
        XCTAssertEqual(deepLinkRequests[1].id, AnyHashable(MoneyView.propertiesAnchorID))
        XCTAssertEqual(deepLinkRequests[1].anchor, .top)
        XCTAssertNotEqual(deepLinkRequests[0], deepLinkRequests[1])
    }

    /// A module can send the player straight to its own switches, and plain "open
    /// Settings" must not throw away the section they were last on.
    func testSettingsOpenOnTheRequestedSectionAndRememberIt() {
        let navigation = AppNavigationState()
        XCTAssertEqual(navigation.settingsSection, .account)

        navigation.showSettings(.modules)
        XCTAssertTrue(navigation.isShowingSettings)
        XCTAssertEqual(navigation.settingsSection, .modules)

        navigation.select(.travel)
        XCTAssertFalse(navigation.isShowingSettings)

        navigation.showSettings()
        XCTAssertTrue(navigation.isShowingSettings)
        XCTAssertEqual(navigation.settingsSection, .modules)
    }

    /// The rail is icon-only, so two modules sharing a symbol would be indistinguishable.
    func testEveryModuleHasItsOwnRailIcon() {
        XCTAssertEqual(Set(AppTab.allCases.map(\.icon)).count, AppTab.allCases.count)
    }

    func testNavigationStateKeepsClicksAndCommandsInSync() {
        let navigation = AppNavigationState()

        XCTAssertEqual(navigation.selectedTab, .status)
        XCTAssertFalse(navigation.isShowingSettings)

        navigation.showSettings()
        XCTAssertTrue(navigation.isShowingSettings)
        XCTAssertFalse(
            navigation.dismissSettings(hasConfiguredAccount: false),
            "Onboarding Settings must not be dismissible"
        )

        navigation.select(.forums)
        XCTAssertEqual(navigation.selectedTab, .forums)
        XCTAssertFalse(navigation.isShowingSettings)

        navigation.showSettings()
        XCTAssertTrue(navigation.dismissSettings(hasConfiguredAccount: true))
        XCTAssertFalse(navigation.isShowingSettings)
    }

    func testSettingsSectionAnchorsAreUnique() {
        XCTAssertEqual(
            SettingsSection.allCases,
            [.account, .notifications, .display, .modules, .quickLinks]
        )
        XCTAssertEqual(
            SettingsSection.allCases.map(\.title),
            ["Account", "Alerts", "Display", "Polling & Modules", "Links & About"]
        )
        XCTAssertEqual(
            Set(SettingsSection.allCases.map(\.anchorID)).count,
            SettingsSection.allCases.count
        )

        let navigation = AppNavigationState()
        navigation.showSettings(.quickLinks)
        XCTAssertTrue(navigation.isShowingSettings)
        XCTAssertEqual(navigation.settingsSection, .quickLinks)
    }

    func testOpenMacTornSettingsActionForwardsTargetSectionOrPreservesLastVisited() {
        let navigation = AppNavigationState()
        let openSettings = OpenMacTornSettingsAction { section in
            navigation.showSettings(section)
        }

        navigation.showSettings(.display)
        navigation.select(.status)
        XCTAssertFalse(navigation.isShowingSettings)

        // Contextual deep links override the last visited tab.
        openSettings(.modules)
        XCTAssertTrue(navigation.isShowingSettings)
        XCTAssertEqual(navigation.settingsSection, .modules)

        navigation.select(.travel)
        openSettings(.account)
        XCTAssertTrue(navigation.isShowingSettings)
        XCTAssertEqual(navigation.settingsSection, .account)

        // Calling without a section remembers the last visited tab.
        navigation.select(.status)
        openSettings()
        XCTAssertTrue(navigation.isShowingSettings)
        XCTAssertEqual(navigation.settingsSection, .account)
    }
}

// MARK: - Fixture / registry agreement

/// The UI-test fixture's `/key/info` must grant everything the registry asks for.
///
/// This is not a hypothetical. The endpoint gate refuses any endpoint whose selections
/// the key cannot read, so a fixture that has drifted behind the registry silently
/// disables a module for the whole UI-test run — and the failure shows up as an empty
/// panel somewhere else entirely, not as "the fixture is out of date".
@MainActor
final class FixtureKeyInfoTests: XCTestCase {

    private func decodedFixture() throws -> TornKeyInfo {
        let data = try JSONSerialization.data(withJSONObject: FixtureNetworkSession.keyInfoResponse())
        return try JSONDecoder().decode(TornKeyInfo.Response.self, from: data).info
    }

    func testFixtureGrantsEverySelectionTheRegistryRequests() throws {
        let info = try decodedFixture()
        for endpoint in TornEndpointRegistry.all {
            let availability = KeyValidator.availability(of: endpoint, given: info)
            XCTAssertTrue(availability.available,
                          "fixture key cannot read \(endpoint.id): missing \(availability.missingSelections)")
        }
    }

    func testTheGateLetsEveryEndpointThroughUnderTheFixtureKey() throws {
        let info = try decodedFixture()
        let clock = MutableTimeSource()
        let gate = TornEndpointGate(time: clock)
        let coordinator = PollingCoordinator(time: clock)
        for endpoint in TornEndpointRegistry.all {
            XCTAssertNil(gate.denial(for: endpoint.id, keyInfo: info, coordinator: coordinator),
                         "fixture key is refused for \(endpoint.id)")
        }
    }

    /// Faction endpoints are skipped for a factionless player, so the fixture has to be
    /// in a faction or the whole Faction module goes dark in UI tests.
    func testFixtureKeyOwnerIsInAFaction() throws {
        XCTAssertNotNil(try decodedFixture().user.factionId)
    }
}

// MARK: - Root poll isolation and stable settings action

@MainActor
final class ContentViewPollIsolationTests: XCTestCase {
    private final class ObservationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false

        func set() {
            lock.withLock { flag = true }
        }

        var value: Bool {
            lock.withLock { flag }
        }
    }

    func testOpenMacTornSettingsActionEqualityAndNavigationForwarding() {
        let navA = AppNavigationState()
        let navB = AppNavigationState()

        let actionA1 = OpenMacTornSettingsAction(navigation: navA)
        let actionA2 = OpenMacTornSettingsAction(navigation: navA)
        let actionB = OpenMacTornSettingsAction(navigation: navB)
        let noop1 = OpenMacTornSettingsAction()
        let noop2 = OpenMacTornSettingsAction()

        XCTAssertEqual(actionA1, actionA2, "Actions backed by the same AppNavigationState must compare equal")
        XCTAssertNotEqual(actionA1, actionB, "Actions backed by different AppNavigationState instances must differ")
        XCTAssertEqual(noop1, noop2, "Default no-op actions must compare equal")
        XCTAssertNotEqual(actionA1, noop1)

        actionA1(.modules)
        XCTAssertTrue(navA.isShowingSettings)
        XCTAssertEqual(navA.settingsSection, .modules)
        XCTAssertFalse(navB.isShowingSettings)

        navA.select(.status)
        actionA2()
        XCTAssertTrue(navA.isShowingSettings)
        XCTAssertEqual(navA.settingsSection, .modules)
    }

    func testInitialLoadLatchTransitionsAndResetsOnAccountChange() {
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: false),
            defaults: .createMockDefaults()
        )
        defer { app.stopPolling() }
        app.apiKey = "account_a"

        // Before first fetch
        XCTAssertFalse(app.player.hasLoadedSnapshot)
        XCTAssertFalse(ContentView.isBlockingInitialLoad(for: app))

        // During initial fetch before any snapshot arrives
        app.isLoading = true
        XCTAssertTrue(ContentView.isBlockingInitialLoad(for: app))

        // First snapshot arrives: latch flips true and blocking load ends immediately even while isLoading is still true
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        app.player.lastUpdated = t1
        XCTAssertTrue(app.player.hasLoadedSnapshot)
        XCTAssertFalse(ContentView.isBlockingInitialLoad(for: app))

        // Subsequent poll never reverts to blocking initial load
        app.isLoading = false
        app.isLoading = true
        app.player.lastUpdated = t1.addingTimeInterval(30)
        XCTAssertTrue(app.player.hasLoadedSnapshot)
        XCTAssertFalse(ContentView.isBlockingInitialLoad(for: app))

        // Switching accounts replaces PlayerState and resets the latch cleanly
        app.apiKey = "account_b"
        XCTAssertFalse(app.player.hasLoadedSnapshot)
        app.isLoading = true
        XCTAssertTrue(ContentView.isBlockingInitialLoad(for: app))
    }

    func testSteadyStatePollDoesNotTriggerRootObservationTracking() {
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: false),
            defaults: .createMockDefaults()
        )
        defer { app.stopPolling() }
        app.apiKey = "account_a"
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        app.player.lastUpdated = t1

        // 1. Direct observation check on the root initial-load predicate.
        let predicateInvalidated = ObservationFlag()
        withObservationTracking {
            _ = ContentView.isBlockingInitialLoad(for: app)
        } onChange: {
            predicateInvalidated.set()
        }

        app.isLoading = true
        app.player.lastUpdated = t1.addingTimeInterval(30)
        app.isLoading = false

        XCTAssertFalse(
            predicateInvalidated.value,
            "Steady-state isLoading and lastUpdated mutations must not invalidate root initial-load observation"
        )

        // 2. Hosted ContentView.body check: fails if isLoading or player.lastUpdated reads return to ContentView.body.
        let navigation = AppNavigationState()
        var bodyEvaluations = 0
        let root = ContentView(onBodyEvaluation: {
            bodyEvaluations += 1
        })
        .macTornRoot(app, navigation: navigation)

        let host = NSHostingView(rootView: root)
        let frame = NSRect(x: 0, y: 0, width: Board.panelWidth, height: Board.panelHeight)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
        window.orderBack(nil)
        defer { window.close() }

        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        app.stopPolling()

        let baselineEvaluations = bodyEvaluations
        XCTAssertGreaterThanOrEqual(baselineEvaluations, 1, "ContentView.body must evaluate during initial layout")

        // Simulate a complete steady-state background poll cycle.
        app.isLoading = true
        app.player.lastUpdated = t1.addingTimeInterval(60)
        app.isLoading = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()

        XCTAssertEqual(
            bodyEvaluations,
            baselineEvaluations,
            "Steady-state poll toggling isLoading and player.lastUpdated must not re-evaluate ContentView.body"
        )

        // Sanity check: mutating a property that ContentView.body genuinely observes still triggers a rebuild.
        navigation.select(.travel)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()

        XCTAssertGreaterThan(
            bodyEvaluations,
            baselineEvaluations,
            "Observed navigation change must still trigger ContentView.body re-evaluation"
        )
    }

    func testBoardMotionTokensHonorReduceMotion() {
        XCTAssertEqual(Board.Motion.hoverDuration, 0.12)
        XCTAssertEqual(
            Board.Motion.overlay(reduceMotion: false),
            Board.Motion.overlay
        )
        XCTAssertEqual(
            Board.Motion.overlay(reduceMotion: true),
            .easeInOut(duration: Board.Motion.reducedDuration)
        )
        XCTAssertEqual(
            Board.Motion.panel(reduceMotion: false),
            Board.Motion.panel
        )
        XCTAssertEqual(
            Board.Motion.panel(reduceMotion: true),
            .easeInOut(duration: Board.Motion.reducedDuration)
        )
        XCTAssertEqual(
            Board.Motion.hover(reduceMotion: false),
            Board.Motion.hover
        )
        XCTAssertNil(Board.Motion.hover(reduceMotion: true))
        XCTAssertEqual(
            Board.Motion.scroll(reduceMotion: false),
            Board.Motion.disclosure
        )
        XCTAssertNil(Board.Motion.scroll(reduceMotion: true))
    }

    func testActiveModalOverlayPriorityAndCommandPaletteExecutionGate() {
        // Priority order: Sentry opt-in > Feedback prompt > Command Palette.
        XCTAssertNil(ContentView.activeModalOverlay(
            showSentryOptIn: false,
            showFeedbackPrompt: false,
            isShowingCommandPalette: false
        ))
        XCTAssertEqual(
            ContentView.activeModalOverlay(
                showSentryOptIn: false,
                showFeedbackPrompt: false,
                isShowingCommandPalette: true
            ),
            .commandPalette
        )
        XCTAssertEqual(
            ContentView.activeModalOverlay(
                showSentryOptIn: false,
                showFeedbackPrompt: true,
                isShowingCommandPalette: false
            ),
            .feedbackPrompt
        )
        XCTAssertEqual(
            ContentView.activeModalOverlay(
                showSentryOptIn: false,
                showFeedbackPrompt: true,
                isShowingCommandPalette: true
            ),
            .feedbackPrompt
        )
        XCTAssertEqual(
            ContentView.activeModalOverlay(
                showSentryOptIn: true,
                showFeedbackPrompt: false,
                isShowingCommandPalette: false
            ),
            .sentryOptIn
        )
        XCTAssertEqual(
            ContentView.activeModalOverlay(
                showSentryOptIn: true,
                showFeedbackPrompt: false,
                isShowingCommandPalette: true
            ),
            .sentryOptIn
        )
        XCTAssertEqual(
            ContentView.activeModalOverlay(
                showSentryOptIn: true,
                showFeedbackPrompt: true,
                isShowingCommandPalette: false
            ),
            .sentryOptIn
        )
        XCTAssertEqual(
            ContentView.activeModalOverlay(
                showSentryOptIn: true,
                showFeedbackPrompt: true,
                isShowingCommandPalette: true
            ),
            .sentryOptIn
        )

        // Command Palette execution requires active modal identity, presentation flag, and enabled state.
        XCTAssertTrue(CommandPaletteView.canExecuteCommand(
            activeModal: .commandPalette,
            isShowingCommandPalette: true,
            isEnabled: true
        ))
        XCTAssertFalse(CommandPaletteView.canExecuteCommand(
            activeModal: .feedbackPrompt,
            isShowingCommandPalette: true,
            isEnabled: true
        ))
        XCTAssertFalse(CommandPaletteView.canExecuteCommand(
            activeModal: .sentryOptIn,
            isShowingCommandPalette: true,
            isEnabled: true
        ))
        XCTAssertFalse(CommandPaletteView.canExecuteCommand(
            activeModal: nil,
            isShowingCommandPalette: true,
            isEnabled: true
        ))
        XCTAssertFalse(CommandPaletteView.canExecuteCommand(
            activeModal: .commandPalette,
            isShowingCommandPalette: false,
            isEnabled: true
        ))
        XCTAssertFalse(CommandPaletteView.canExecuteCommand(
            activeModal: .commandPalette,
            isShowingCommandPalette: true,
            isEnabled: false
        ))
    }

    @MainActor
    func testNativeModalPriorityHandoffDisablesExitingPaletteAndRestoresActivePalette() {
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: false),
            defaults: .createMockDefaults()
        )
        defer { app.stopPolling() }
        app.apiKey = "account_a"
        app.player.lastUpdated = Date(timeIntervalSince1970: 1_700_000_000)

        let navigation = AppNavigationState()
        let sentryState = SentryPromptTestState()
        var latestActiveModal: ActiveModalOverlay?

        let root = ContentView(
            onActiveModalChange: { modal in
                latestActiveModal = modal
            },
            sentryOptInOverride: Binding(
                get: { sentryState.isPresented },
                set: { sentryState.isPresented = $0 }
            )
        )
        .macTornRoot(app, navigation: navigation)

        let host = NSHostingView(rootView: root)
        let frame = NSRect(x: 0, y: 0, width: Board.panelWidth, height: Board.panelHeight)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
        window.orderBack(nil)
        defer { window.close() }

        func pump(for interval: TimeInterval = 0.05) {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(interval))
            host.layoutSubtreeIfNeeded()
        }

        pump()
        app.stopPolling()
        XCTAssertNil(latestActiveModal)

        // 1. Open Command Palette: active modal becomes .commandPalette and search field is enabled.
        navigation.showCommandPalette()
        pump()
        XCTAssertEqual(latestActiveModal, .commandPalette)
        let paletteFields = editableTextFields(in: host)
        XCTAssertFalse(paletteFields.isEmpty, "Command Palette search field should be mounted when active")
        XCTAssertTrue(paletteFields.allSatisfy(\.isEnabled), "Active Command Palette search field should be enabled")

        // 2. Feedback prompt takes priority while navigation.isShowingCommandPalette stays true.
        app.showFeedbackPrompt = true
        pump(for: 0.02)
        XCTAssertTrue(navigation.isShowingCommandPalette)
        XCTAssertEqual(latestActiveModal, .feedbackPrompt)
        XCTAssertFalse(CommandPaletteView.canExecuteCommand(
            activeModal: latestActiveModal,
            isShowingCommandPalette: navigation.isShowingCommandPalette,
            isEnabled: true
        ))
        // Any exiting Command Palette search field still in the hierarchy during transition must be disabled.
        for field in editableTextFields(in: host) {
            XCTAssertFalse(field.isEnabled, "Exiting Command Palette search field must be disabled during handoff")
        }

        // 3. Sentry opt-in takes priority over both Feedback and Command Palette.
        sentryState.isPresented = true
        pump(for: 0.02)
        XCTAssertEqual(latestActiveModal, .sentryOptIn)

        // 4. Dismissing Sentry hands off to Feedback.
        sentryState.isPresented = false
        pump(for: 0.02)
        XCTAssertEqual(latestActiveModal, .feedbackPrompt)

        // 5. Dismissing Feedback hands back to Command Palette and restores enabled search field.
        app.feedbackDismissed()
        pump(for: 0.25)
        XCTAssertTrue(navigation.isShowingCommandPalette)
        XCTAssertEqual(latestActiveModal, .commandPalette)
        let restoredFields = editableTextFields(in: host)
        XCTAssertFalse(restoredFields.isEmpty, "Command Palette search field should be restored after Feedback closes")
        XCTAssertTrue(restoredFields.allSatisfy(\.isEnabled), "Restored Command Palette search field should be enabled")

        // 6. Dismissing Command Palette clears active modal cleanly.
        XCTAssertTrue(navigation.dismissCommandPalette())
        pump()
        XCTAssertNil(latestActiveModal)
    }

    @MainActor
    private func editableTextFields(in view: NSView) -> [NSTextField] {
        var result: [NSTextField] = []
        if let textField = view as? NSTextField, textField.isEditable {
            result.append(textField)
        }
        for subview in view.subviews {
            result.append(contentsOf: editableTextFields(in: subview))
        }
        return result
    }
}

@Observable
private final class SentryPromptTestState {
    var isPresented = false
}
#endif
