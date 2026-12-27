import Foundation
import Observation

/// Which endpoints feed each tab, how old their data may get before the tab reads as
/// stale, and which key selections the tab needs.
private struct DiagnosticsModuleFacts {
    let endpointIDs: [String]
    let staleAfter: TimeInterval
    var requiredUserSelections: [String] = []

    static let status = DiagnosticsModuleFacts(endpointIDs: ["user.fast", "user.v2", "user.activity"], staleAfter: 120)
    static let travel = DiagnosticsModuleFacts(endpointIDs: ["user.fast"], staleAfter: 120)
    static let money = DiagnosticsModuleFacts(endpointIDs: ["user.fast"], staleAfter: 120, requiredUserSelections: ["money"])
    static let properties = DiagnosticsModuleFacts(endpointIDs: ["user.fast"], staleAfter: 120, requiredUserSelections: ["properties"])
    static let stocks = DiagnosticsModuleFacts(endpointIDs: ["user.fast"], staleAfter: 120, requiredUserSelections: ["stocks"])
    static let company = DiagnosticsModuleFacts(endpointIDs: ["user.fast"], staleAfter: 120, requiredUserSelections: ["profile"])
    static let attacks = DiagnosticsModuleFacts(endpointIDs: ["user.fast", "user.activity"], staleAfter: 360)
    static let faction = DiagnosticsModuleFacts(
        endpointIDs: ["faction.basic", "faction.rankedwars", "faction.news", "user.v2"], staleAfter: 360)
}

/// Builds PII-safe diagnostics reports and derives module/tab presentation states from
/// endpoint health, gate suppressions, and polling status.
@MainActor
@Observable
final class DiagnosticsStore {
    @ObservationIgnored private let requester: TornRequester
    @ObservationIgnored private let connectivity: NetworkConnectivity
    @ObservationIgnored private let notifier: Notifying
    @ObservationIgnored private let accountSession: AccountSessionStore
    @ObservationIgnored private let watchlist: MarketWatchService
    @ObservationIgnored private let forumWatch: ForumWatchService
    @ObservationIgnored private let polling: PollingSessionCoordinator
    @ObservationIgnored private let time: TimeSource
    @ObservationIgnored var lastSuccessfulRefreshProvider: @MainActor () -> Date?

    init(
        requester: TornRequester,
        connectivity: NetworkConnectivity,
        notifier: Notifying,
        accountSession: AccountSessionStore,
        watchlist: MarketWatchService,
        forumWatch: ForumWatchService,
        polling: PollingSessionCoordinator,
        time: TimeSource,
        lastSuccessfulRefreshProvider: @escaping @MainActor () -> Date? = { nil }
    ) {
        self.requester = requester
        self.connectivity = connectivity
        self.notifier = notifier
        self.accountSession = accountSession
        self.watchlist = watchlist
        self.forumWatch = forumWatch
        self.polling = polling
        self.time = time
        self.lastSuccessfulRefreshProvider = lastSuccessfulRefreshProvider
    }

    func makeDiagnosticsReport() async -> DiagnosticsReport {
        requester.health.retain(endpointID: "market.item", items: Set(watchlist.items.map(\.id)))
        requester.health.retain(endpointID: "forum.thread", items: Set(forumWatch.threads.map(\.id)))
        let activeCategories: Set<Int> = forumWatch.activeCategoryID.map { [$0] } ?? []
        requester.health.retain(endpointID: "forum.threads", items: activeCategories)
        let notif = await notifier.authorizationStatusDescription()
        var recordsByCategory: [String: Int] = [:]
        for (category, count) in requester.budget.recordsPerDayByCategory() {
            recordsByCategory[category.rawValue] = count
        }
        let suppressions = currentEndpointSuppressions()
        return DiagnosticsReport(
            appVersion: BuildInfo.appVersion,
            build: BuildInfo.build,
            osVersion: BuildInfo.osVersion,
            architecture: BuildInfo.architecture,
            isOnline: connectivity.isConnected,
            notificationPermission: notif,
            lastSuccessfulRefresh: lastSuccessfulRefreshProvider(),
            lastErrorSummary: lastErrorClassificationSummary(),
            keyPresent: !accountSession.apiKey.isEmpty,
            requiredAccessLevel: TornEndpointRegistry.requiredAccessLevel.label,
            requestsLastMinute: requester.budget.requestsInLastMinute,
            requestsLastDay: requester.budget.requestsInLastDay,
            recordsPerDayByCategory: recordsByCategory,
            endpoints: requester.health.all,
            suppressedEndpoints: suppressions.labels,
            suppressionExplanations: suppressions.explanations
        )
    }

    func currentEndpointSuppressions() -> (labels: [String: String], explanations: [String: String]) {
        var result: [String: String] = [:]
        var explanations: [String: String] = [:]
        for endpoint in TornEndpointRegistry.all {
            guard let denial = requester.denial(endpoint.id),
                  denial != .perMinuteCapReached else { continue }
            result[endpoint.id] = denial.label
            explanations[endpoint.id] = denial.userExplanation
        }
        return (result, explanations)
    }

    private func lastErrorClassificationSummary() -> String? {
        guard polling.errorMsg != nil else { return nil }
        guard connectivity.isConnected else { return TornErrorClass.offline.rawValue }

        return requester.health.all
            .filter { $0.outcome == .error }
            .max { $0.at < $1.at }?
            .errorClass?.rawValue
    }

    func presentationState(
        endpointIDs: [String],
        hasContent: Bool,
        staleAfter: TimeInterval,
        requiredUserSelections: [String] = [],
        rowHealth: [EndpointHealth]? = nil,
        isLoading: Bool = false
    ) -> ModulePresentationState {
        let health = rowHealth ?? endpointIDs.compactMap { requester.health.latest(for: $0) }

        if accountSession.isHalted {
            return ModulePresentationState(
                kind: .permission,
                hasContent: hasContent,
                updatedAt: health.compactMap(\.dataUpdatedAt).max(),
                recovery: .settings
            )
        }

        if let keyInfo = requester.keyInfo,
           !Set(requiredUserSelections).isSubset(of: Set(keyInfo.selections.user)) {
            return ModulePresentationState(
                kind: .permission,
                hasContent: hasContent,
                updatedAt: health.compactMap(\.dataUpdatedAt).max(),
                recovery: .settings
            )
        }

        if !hasContent {
            for id in endpointIDs {
                switch requester.denial(id) {
                case .keyLacksSelections, .keyAccessLevelTooLow, .factionAPIAccessDisabled, .companyAPIAccessDisabled:
                    return ModulePresentationState(
                        kind: .permission,
                        hasContent: false,
                        updatedAt: nil,
                        recovery: .settings
                    )
                default: break
                }
            }
        }

        return ModulePresentationState.resolve(
            health: health,
            hasContent: hasContent,
            isLoading: !hasContent && (isLoading || polling.isLoading || polling.awaitingFirstKeyInfo),
            isOffline: !connectivity.isConnected,
            fallbackError: polling.errorMsg,
            now: time.now,
            staleAfter: staleAfter
        )
    }

    var watchlistPresentationState: ModulePresentationState {
        presentationState(
            endpointIDs: ["market.item"],
            hasContent: watchlist.items.contains { $0.lastUpdated != nil },
            staleAfter: watchlistStaleAfter,
            rowHealth: watchlist.items.map {
                let checkedAt = $0.lastFetchedAt ?? $0.lastUpdated
                return EndpointHealth(
                    endpointID: "market.item",
                    outcome: $0.error != nil ? .error : $0.lastUpdated == nil ? .pending : .ok,
                    latencyMs: 0,
                    responseBytes: 0,
                    at: checkedAt ?? time.now,
                    errorClass: nil,
                    lastSuccessfulAt: checkedAt
                )
            }
        )
    }

    var watchlistStaleAfter: TimeInterval {
        let window = watchlist.items.compactMap(\.cacheDelay).max() ?? 0
        return max(360, window + 2 * PollingSessionCoordinator.priceAlertPollInterval)
    }

    var forumPresentationState: ModulePresentationState {
        let hasActiveCategory = forumWatch.activeCategoryID != nil
        var endpointIDs: [String] = []
        if !forumWatch.threads.isEmpty || !hasActiveCategory {
            endpointIDs.append("forum.thread")
        }
        if hasActiveCategory {
            endpointIDs.append("forum.threads")
        }

        var rowHealth = forumWatch.threads.map {
            EndpointHealth(
                endpointID: "forum.thread",
                outcome: $0.error != nil ? .error : $0.lastChecked == nil ? .pending : .ok,
                latencyMs: 0,
                responseBytes: 0,
                at: $0.lastChecked ?? time.now,
                errorClass: nil,
                lastSuccessfulAt: $0.lastChecked
            )
        }

        if hasActiveCategory {
            let tracked = requester.health.latest(for: "forum.threads")
            let denial = requester.denial("forum.threads")
            let outcome: EndpointOutcome
            let errorClass: TornErrorClass?
            if forumWatch.categoryError != nil {
                outcome = tracked?.outcome == .offline ? .offline : .error
                switch denial {
                case .keyLacksSelections, .keyAccessLevelTooLow, .factionAPIAccessDisabled:
                    errorClass = .insufficientPermissions
                case .paused(_, let reason):
                    errorClass = reason
                case .rowBudgetExhausted:
                    errorClass = .dailyRowLimit
                default:
                    errorClass = tracked?.errorClass
                }
            } else if forumWatch.categoryLastChecked != nil {
                outcome = .ok
                errorClass = nil
            } else {
                outcome = .pending
                errorClass = nil
            }
            rowHealth.append(
                EndpointHealth(
                    endpointID: "forum.threads",
                    outcome: outcome,
                    latencyMs: 0,
                    responseBytes: 0,
                    at: forumWatch.categoryLastChecked ?? time.now,
                    errorClass: errorClass,
                    lastSuccessfulAt: forumWatch.categoryLastChecked
                )
            )
        }

        let hasThreadContent = forumWatch.threads.contains { $0.lastChecked != nil }
        let hasCategoryContent = hasActiveCategory && forumWatch.categoryLastChecked != nil

        return presentationState(
            endpointIDs: endpointIDs,
            hasContent: hasThreadContent || hasCategoryContent,
            staleAfter: TimeInterval(max(forumWatch.config.pollingIntervalSeconds, ForumWatchConfig.defaultPollingInterval)) + 30,
            rowHealth: rowHealth,
            isLoading: forumWatch.isCheckingCategory
        )
    }

    func presentationState(for tab: AppTab, hasContent: Bool) -> ModulePresentationState {
        let facts: DiagnosticsModuleFacts
        switch tab {
        case .status: facts = .status
        case .travel: facts = .travel
        case .money: facts = .money
        case .stocks: facts = .stocks
        case .company: facts = .company
        case .attacks: facts = .attacks
        case .faction: facts = .faction
        case .watchlist: return watchlistPresentationState
        case .forums: return forumPresentationState
        }
        return presentationState(
            endpointIDs: facts.endpointIDs,
            hasContent: hasContent,
            staleAfter: max(facts.staleAfter, 2 * Double(polling.refreshInterval)),
            requiredUserSelections: facts.requiredUserSelections
        )
    }

    func propertiesPresentationState(hasContent: Bool) -> ModulePresentationState {
        let facts = DiagnosticsModuleFacts.properties
        return presentationState(
            endpointIDs: facts.endpointIDs,
            hasContent: hasContent,
            staleAfter: max(facts.staleAfter, 2 * Double(polling.refreshInterval)),
            requiredUserSelections: facts.requiredUserSelections
        )
    }
}
