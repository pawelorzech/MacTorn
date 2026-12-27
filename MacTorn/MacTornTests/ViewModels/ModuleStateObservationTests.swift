import AppKit
import Observation
import SwiftUI
import XCTest
@testable import MacTorn

@MainActor
final class ModuleStateObservationTests: XCTestCase {
    private static let primaryTabEndpoints = [
        "user.fast",
        "user.v2",
        "user.activity",
        "faction.basic",
        "faction.rankedwars",
        "faction.news",
    ]

    // MARK: - Observation tracking isolation

    func testSteadyStatePollRecordsDoNotInvalidateParentHasContentWhileLeafTracksTransitions() throws {
        let clock = MutableTimeSource()
        let app = try makeSteadyStateApp(clock: clock)
        defer { app.stopPolling() }

        // Parent tab roots only evaluate `hasContent` (not `presentationState` or `errorMsg`).
        let parentChanges = ObservationCounter()
        withObservationTracking {
            _ = app.player.data != nil
            _ = app.player.data?.travel != nil
            _ = app.player.moneyData != nil
            _ = app.player.propertiesData != nil
            _ = !app.player.stocksData.isEmpty
            _ = app.player.battleStats != nil
                || app.player.recentAttacks != nil
                || !app.stakeouts.targets.isEmpty
                || (app.npcLoot.isEnabled && app.npcLoot.snapshot != nil)
            _ = app.factionData != nil
                || app.player.organizedCrime != nil
                || app.player.organizedCrimeUnavailableReason != nil
                || !app.faction.wars.isEmpty
                || !app.faction.news.isEmpty
        } onChange: {
            parentChanges.increment()
        }

        // Leaf banner observes `presentationState(for:hasContent:)`.
        let leafChanges = ObservationCounter()
        withObservationTracking {
            _ = app.presentationState(for: .status, hasContent: app.player.data != nil)
        } onChange: {
            leafChanges.increment()
        }

        try simulateSteadyStatePollCycle(app: app, clock: clock)

        XCTAssertEqual(
            parentChanges.count,
            0,
            "Steady-state poll records and unchanged snapshot publishes must not invalidate parent tab content predicates"
        )
        XCTAssertEqual(
            leafChanges.count,
            1,
            "Leaf banner observation must still track EndpointHealthCell updates for its watched endpoints"
        )

        // Verify error, offline, rate-limit, and permission transitions notify the leaf without invalidating the parent.
        let transitions: [(String, EndpointOutcome, TornErrorClass?, ModulePresentationState.Kind, ModulePresentationState.Recovery)] = [
            ("user.fast", .error, .temporaryBackend, .stale, .retry),
            ("user.fast", .offline, .offline, .offline, .retry),
            ("user.fast", .error, .rateLimit, .rateLimited, .retry),
            ("user.fast", .error, .insufficientPermissions, .permission, .settings),
        ]

        for (endpointID, outcome, errorClass, expectedKind, expectedRecovery) in transitions {
            let transitionLeafChanges = ObservationCounter()
            withObservationTracking {
                _ = app.presentationState(for: .status, hasContent: true)
            } onChange: {
                transitionLeafChanges.increment()
            }

            clock.advance(5)
            app.requester.health.record(
                endpointID: endpointID,
                outcome: outcome,
                latencyMs: 25,
                responseBytes: 0,
                errorClass: errorClass
            )

            XCTAssertEqual(transitionLeafChanges.count, 1)
            let state = app.presentationState(for: .status, hasContent: true)
            XCTAssertEqual(state.kind, expectedKind)
            XCTAssertEqual(state.recovery, expectedRecovery)
        }

        XCTAssertEqual(
            parentChanges.count,
            0,
            "Endpoint health error transitions must not invalidate parent tab content predicates"
        )
    }

    #if DEBUG

    // MARK: - Hosted SwiftUI BoardPage content isolation across all seven primary tabs

    func testSteadyStatePollTriggersZeroContentInvalidationsAcrossAllPrimaryTabs() throws {
        let tabs: [(name: String, makeView: (@escaping @MainActor () -> Void) -> AnyView, triggerObservedMutation: @MainActor (AppState) -> Void)] = [
            (
                "StatusView",
                { onEval in AnyView(StatusView(onBodyEvaluation: onEval)) },
                { app in app.player.unreadMessages += 1 }
            ),
            (
                "TravelView",
                { onEval in AnyView(TravelView(onBodyEvaluation: onEval)) },
                { app in
                    if let next = TornDestination.FlightMethod.allCases.first(where: { $0 != app.preferences.travelFlightMethod }) {
                        app.preferences.travelFlightMethod = next
                    }
                }
            ),
            (
                "MoneyView",
                { onEval in AnyView(MoneyView(onBodyEvaluation: onEval)) },
                { app in app.player.moneyData = MoneyData(cash: 999_999, vault: 1_000_000) }
            ),
            (
                "MoneyView with Properties expanded",
                { onEval in AnyView(MoneyView(initialPropertiesExpanded: true, onBodyEvaluation: onEval)) },
                { app in app.player.propertiesData = [] }
            ),
            (
                "StocksView",
                { onEval in AnyView(StocksView(onBodyEvaluation: onEval)) },
                { app in app.player.stocksData = [] }
            ),
            (
                "AttacksView",
                { onEval in AnyView(AttacksView(onBodyEvaluation: onEval)) },
                { app in app.player.battleStats = BattleStats(strength: 250_000, defense: 100_000, speed: 100_000, dexterity: 100_000) }
            ),
            (
                "FactionView",
                { onEval in AnyView(FactionView(onBodyEvaluation: onEval)) },
                { app in app.faction.basic = FactionData(name: "Updated Faction", factionId: 42, respect: 25_000) }
            ),
        ]

        for entry in tabs {
            let clock = MutableTimeSource()
            let app = try makeSteadyStateApp(clock: clock)
            defer { app.stopPolling() }

            let navigation = AppNavigationState()
            var contentEvaluations = 0
            var bannerEvaluations = 0
            let view = entry.makeView {
                contentEvaluations += 1
            }
            .environment(\.tabModuleStateEvaluationHandler, { _, _ in
                bannerEvaluations += 1
            })
            .macTornRoot(app, navigation: navigation)

            let (window, host) = hostInOffscreenWindow(view)
            defer { window.close() }

            flushLayout(host)
            app.stopPolling()

            let contentBaseline = contentEvaluations
            let bannerBaseline = bannerEvaluations
            XCTAssertGreaterThanOrEqual(
                contentBaseline,
                1,
                "\(entry.name) BoardPage content must evaluate during initial layout"
            )
            XCTAssertGreaterThanOrEqual(
                bannerBaseline,
                1,
                "\(entry.name) TabModuleStateView leaf must evaluate during initial layout"
            )

            // Simulate a full steady-state background poll cycle with unchanged player data.
            try simulateSteadyStatePollCycle(app: app, clock: clock)
            if entry.name == "StatusView" {
                app.errorMsg = "Temporary backend error"
                flushLayout(host)
                app.errorMsg = nil
            }
            flushLayout(host)

            XCTAssertEqual(
                contentEvaluations,
                contentBaseline,
                "\(entry.name) BoardPage content must record zero invalidations during a steady-state poll cycle"
            )
            XCTAssertGreaterThan(
                bannerEvaluations,
                bannerBaseline,
                "\(entry.name) TabModuleStateView leaf must still re-evaluate on steady-state endpoint health updates"
            )

            // Sanity check: mutating a property read in BoardPage's content closure still re-evaluates it.
            entry.triggerObservedMutation(app)
            flushLayout(host)

            XCTAssertGreaterThan(
                contentEvaluations,
                contentBaseline,
                "\(entry.name) BoardPage content must still re-evaluate when its own observed content changes"
            )
        }
    }

    func testInlineBannerInsideBoardPageInvalidatesContentOnSteadyStatePoll() throws {
        let clock = MutableTimeSource()
        let app = try makeSteadyStateApp(clock: clock)
        defer { app.stopPolling() }

        var contentEvaluations = 0
        let control = InlineBannerBoardPageControl {
            contentEvaluations += 1
        }
        .macTornRoot(app, navigation: AppNavigationState())

        let (window, host) = hostInOffscreenWindow(control)
        defer { window.close() }

        flushLayout(host)
        app.stopPolling()

        let baseline = contentEvaluations
        XCTAssertGreaterThanOrEqual(baseline, 1)

        try simulateSteadyStatePollCycle(app: app, clock: clock)
        flushLayout(host)

        XCTAssertGreaterThan(
            contentEvaluations,
            baseline,
            "Pre-refactor inline presentationState reads inside BoardPage content must invalidate the content scope on steady-state polls"
        )
    }

    // MARK: - Hosted leaf banner transitions

    func testTabModuleStateViewUpdatesOnEndpointErrorsAndGlobalErrorDetailWithoutInvalidatingParent() throws {
        let clock = MutableTimeSource()
        let app = try makeSteadyStateApp(clock: clock)
        defer { app.stopPolling() }

        var parentEvaluations = 0
        var leafStates: [(state: ModulePresentationState, detail: String?)] = []

        let container = IsolatedParentContainer(
            onParentEvaluation: { parentEvaluations += 1 },
            onLeafEvaluation: { state, detail in
                leafStates.append((state: state, detail: detail))
            }
        )
        .macTornRoot(app, navigation: AppNavigationState())

        let (window, host) = hostInOffscreenWindow(container)
        defer { window.close() }

        flushLayout(host)
        app.stopPolling()

        let parentBaseline = parentEvaluations
        XCTAssertGreaterThanOrEqual(parentBaseline, 1)
        XCTAssertEqual(leafStates.last?.state.kind, .fresh)
        XCTAssertNil(leafStates.last?.detail)

        // 1. Endpoint error (with cached content -> .stale + .retry)
        clock.advance(5)
        app.requester.health.record(
            endpointID: "user.fast",
            outcome: .error,
            latencyMs: 30,
            responseBytes: 0,
            errorClass: .temporaryBackend
        )
        flushLayout(host)
        XCTAssertEqual(parentEvaluations, parentBaseline)
        XCTAssertEqual(leafStates.last?.state.kind, .stale)
        XCTAssertEqual(leafStates.last?.state.recovery, .retry)

        // 2. Offline transition (.offline + .retry)
        clock.advance(5)
        app.requester.health.record(
            endpointID: "user.fast",
            outcome: .offline,
            latencyMs: 0,
            responseBytes: 0,
            errorClass: .offline
        )
        flushLayout(host)
        XCTAssertEqual(parentEvaluations, parentBaseline)
        XCTAssertEqual(leafStates.last?.state.kind, .offline)
        XCTAssertEqual(leafStates.last?.state.recovery, .retry)

        // 3. Rate limit transition (.rateLimited + .retry)
        clock.advance(5)
        app.requester.health.record(
            endpointID: "user.fast",
            outcome: .error,
            latencyMs: 12,
            responseBytes: 0,
            errorClass: .rateLimit
        )
        flushLayout(host)
        XCTAssertEqual(parentEvaluations, parentBaseline)
        XCTAssertEqual(leafStates.last?.state.kind, .rateLimited)
        XCTAssertEqual(leafStates.last?.state.recovery, .retry)

        // 4. Permission transition (.permission + .settings)
        clock.advance(5)
        app.requester.health.record(
            endpointID: "user.fast",
            outcome: .error,
            latencyMs: 12,
            responseBytes: 0,
            errorClass: .insufficientPermissions
        )
        flushLayout(host)
        XCTAssertEqual(parentEvaluations, parentBaseline)
        XCTAssertEqual(leafStates.last?.state.kind, .permission)
        XCTAssertEqual(leafStates.last?.state.recovery, .settings)

        // 5. Recovery back to .ok + global error detail update
        clock.advance(5)
        app.requester.health.record(
            endpointID: "user.fast",
            outcome: .ok,
            latencyMs: 18,
            responseBytes: 1024
        )
        app.errorMsg = "API key temporarily paused"
        flushLayout(host)
        XCTAssertEqual(parentEvaluations, parentBaseline)
        XCTAssertEqual(leafStates.last?.state.kind, .fresh)
        XCTAssertEqual(leafStates.last?.detail, "API key temporarily paused")
    }

    #endif

    // MARK: - Helpers

    private func makeSteadyStateApp(clock: MutableTimeSource) throws -> AppState {
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: true),
            defaults: .createMockDefaults(),
            time: clock
        )
        app.apiKey = "valid_key"
        let initialPayload = try makeSteadyStatePayload(serverTime: Int(clock.now.timeIntervalSince1970))
        app.publishSnapshot(initialPayload, receivedAt: clock.now)
        app.faction.basic = FactionData(name: "Test Faction", factionId: 42, respect: 10_000)

        for endpointID in Self.primaryTabEndpoints {
            app.requester.health.record(endpointID: endpointID, outcome: .ok, latencyMs: 15, responseBytes: 1024)
        }
        return app
    }

    private func makeSteadyStatePayload(serverTime: Int) throws -> UserSnapshotPayload {
        var json = TornAPIFixtures.validFullResponse()
        json["server_time"] = serverTime
        json["energy"] = TornAPIFixtures.energyFull
        json["nerve"] = [
            "current": 60,
            "maximum": 60,
            "increment": 1,
            "interval": 300,
            "ticktime": 0,
            "fulltime": 0,
        ]
        json["happy"] = [
            "current": 10000,
            "maximum": 10000,
            "increment": 50,
            "interval": 300,
            "ticktime": 0,
            "fulltime": 0,
        ]
        let snapshot = try JSONDecoder().decode(TornResponse.self, from: TornAPIFixtures.toData(json))
        return UserSnapshotPayload(
            snapshot: snapshot,
            money: MoneyData(cash: 500_000, vault: 1_000_000),
            battleStats: BattleStats(strength: 100_000, defense: 100_000, speed: 100_000, dexterity: 100_000),
            recentAttacks: nil,
            properties: [PropertyInfo(id: 1, propertyType: "Private Island", marketprice: 500_000_000, happy: 5025)],
            stocks: [StockHolding(stockId: 1, totalShares: 1000, transactions: nil)]
        )
    }

    private func simulateSteadyStatePollCycle(app: AppState, clock: MutableTimeSource) throws {
        clock.advance(30)
        let nextPayload = try makeSteadyStatePayload(serverTime: Int(clock.now.timeIntervalSince1970))
        XCTAssertEqual(
            app.player.data?.equalsIgnoringTimestamps(nextPayload.snapshot),
            true,
            "Simulated poll snapshot must pass equalsIgnoringTimestamps"
        )
        app.polling.isLoading = true
        app.publishSnapshot(nextPayload, receivedAt: clock.now)
        for endpointID in Self.primaryTabEndpoints {
            app.requester.health.record(endpointID: endpointID, outcome: .ok, latencyMs: 42, responseBytes: 2048)
        }
        app.polling.isLoading = false
    }

    private func hostInOffscreenWindow<V: View>(_ view: V) -> (NSWindow, NSHostingView<V>) {
        let host = NSHostingView(rootView: view)
        let frame = NSRect(x: 0, y: 0, width: Board.panelWidth, height: Board.panelHeight)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
        window.orderBack(nil)
        return (window, host)
    }

    private func flushLayout(_ host: NSView) {
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
    }
}

#if DEBUG
private struct InlineBannerBoardPageControl: View {
    @Environment(AppState.self) private var appState
    let onContentEvaluation: @MainActor () -> Void

    var body: some View {
        BoardPage {
            let _ = onContentEvaluation()
            ModuleStateView(
                state: appState.presentationState(for: .status, hasContent: appState.player.data != nil),
                onRetry: appState.refreshNow,
                detail: appState.errorMsg
            )
            Text(appState.player.data?.name ?? "")
        }
    }
}

private struct IsolatedParentContainer: View {
    @Environment(AppState.self) private var appState
    let onParentEvaluation: @MainActor () -> Void
    let onLeafEvaluation: @MainActor (ModulePresentationState, String?) -> Void

    var body: some View {
        let _ = onParentEvaluation()
        VStack {
            TabModuleStateView(
                tab: .status,
                hasContent: appState.player.data != nil,
                onRetry: appState.refreshNow,
                showsGlobalErrorDetail: true,
                onBodyEvaluation: onLeafEvaluation
            )
            Text(appState.player.data?.name ?? "")
        }
    }
}
#endif

private final class ObservationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    func increment() {
        lock.withLock { storage += 1 }
    }

    var count: Int {
        lock.withLock { storage }
    }
}
