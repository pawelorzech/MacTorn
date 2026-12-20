import Foundation
import Observation

/// Composition root and account-reset coordinator for MacTorn's focused domain stores.
@MainActor
@Observable
final class AppState {
    // MARK: - Focused Domain Stores
    let accountSession: AccountSessionStore
    let companion: CompanionStore
    let foreignStocks: ForeignStockStore
    let referenceCatalog: ReferenceCatalogStore
    let notifications: NotificationSettingsStore
    let liveNextAction: LiveNextActionStore
    let polling: PollingSessionCoordinator
    let diagnostics: DiagnosticsStore
    let quickLinks: QuickLinksStore
    let feedback: AppFeedbackStore
    let faction: FactionStore
    let watchlist: MarketWatchService
    let forumWatch: ForumWatchService
    let stakeouts: StakeoutService

    /// Torn data for the signed-in account. Replaced wholesale on an account change.
    var player: PlayerState

    // MARK: - Coordinators & Infrastructure
    @ObservationIgnored let widgets: WidgetPublicationCoordinator
    @ObservationIgnored let userSnapshots: UserSnapshotCoordinator
    @ObservationIgnored let updateManager: UpdateManager
    @ObservationIgnored let requester: TornRequester
    @ObservationIgnored let notifier: Notifying
    @ObservationIgnored let connectivity: NetworkConnectivity
    @ObservationIgnored let userSnapshotService: UserSnapshotServicing
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored let time: TimeSource
    @ObservationIgnored private let accountResettableStores: [any AccountResettable]

    init(
        session: NetworkSession = URLSession.shared,
        connectivity: NetworkConnectivity? = nil,
        defaults: UserDefaults = .standard,
        time: TimeSource = SystemTimeSource(),
        pollingCoordinator: PollingCoordinator? = nil,
        accountSession: AccountSessionStore? = nil,
        userSnapshotService: UserSnapshotServicing? = nil,
        notifier: Notifying = SilentNotifier()
    ) {
        let resolvedConnectivity = connectivity ?? NetworkMonitor.shared
        let resolvedAccount = accountSession
            ?? AccountSessionStore(defaults: defaults, credentialStore: InMemoryAPIKeyStore())
        let factionStore = FactionStore()
        let watchlistService = MarketWatchService(defaults: defaults)
        let forumWatchService = ForumWatchService(defaults: defaults)
        let stakeoutService = StakeoutService(defaults: defaults)
        let foreignStockStore = ForeignStockStore(session: session, defaults: defaults, time: time)
        let tornRequester = TornRequester(session: session, time: time, account: resolvedAccount, budget: pollingCoordinator)
        let catalogStore = ReferenceCatalogStore(defaults: defaults, time: time, requester: tornRequester, accountSession: resolvedAccount)
        let notificationStore = NotificationSettingsStore(defaults: defaults, notifier: notifier, time: time)
        let pollingStore = PollingSessionCoordinator(
            defaults: defaults, time: time, connectivity: resolvedConnectivity,
            accountSession: resolvedAccount, requester: tornRequester,
            watchlist: watchlistService, forumWatch: forumWatchService,
            foreignStocks: foreignStockStore, notifications: notificationStore, stakeouts: stakeoutService
        )
        notificationStore.updateRefreshInterval(pollingStore.refreshInterval)

        let liveNextActionStore = LiveNextActionStore(
            defaults: defaults, time: time, faction: factionStore,
            notifications: notificationStore, playerProvider: { PlayerState(time: time) }
        )
        let diagnosticsStore = DiagnosticsStore(
            requester: tornRequester, connectivity: resolvedConnectivity, notifier: notifier,
            accountSession: resolvedAccount, watchlist: watchlistService,
            forumWatch: forumWatchService, polling: pollingStore, time: time
        )
        let companionEnv = DefaultCompanionEnvironment(
            requester: tornRequester, connectivity: resolvedConnectivity, time: time,
            accountSession: resolvedAccount, catalogStore: catalogStore, alertDispatcher: notificationStore
        )
        let companionStore = CompanionStore(defaults: defaults, environment: companionEnv)
        let updateManager = UpdateManager(session: session)
        let feedbackStore = AppFeedbackStore(defaults: defaults, time: time, updateManager: updateManager)
        let snapshotService = userSnapshotService ?? UserSnapshotService(session: session)
        let widgetCoordinator = WidgetPublicationCoordinator(
            time: time, liveNextAction: liveNextActionStore, playerProvider: { PlayerState(time: time) }
        )
        let snapshotCoordinator = UserSnapshotCoordinator(
            connectivity: resolvedConnectivity, accountSession: resolvedAccount, requester: tornRequester,
            userSnapshotService: snapshotService, polling: pollingStore, companion: companionStore,
            faction: factionStore, notifications: notificationStore, liveNextAction: liveNextActionStore,
            referenceCatalog: catalogStore, widgets: widgetCoordinator, feedback: feedbackStore,
            time: time, playerProvider: { PlayerState(time: time) }
        )

        self.accountSession = resolvedAccount
        self.companion = companionStore
        self.foreignStocks = foreignStockStore
        self.referenceCatalog = catalogStore
        self.notifications = notificationStore
        self.liveNextAction = liveNextActionStore
        self.polling = pollingStore
        self.diagnostics = diagnosticsStore
        self.quickLinks = QuickLinksStore(defaults: defaults)
        self.feedback = feedbackStore
        self.faction = factionStore
        self.watchlist = watchlistService
        self.forumWatch = forumWatchService
        self.stakeouts = stakeoutService
        self.player = PlayerState(time: time)
        self.widgets = widgetCoordinator
        self.userSnapshots = snapshotCoordinator
        self.updateManager = updateManager
        self.requester = tornRequester
        self.notifier = notifier
        self.connectivity = resolvedConnectivity
        self.userSnapshotService = snapshotService
        self.defaults = defaults
        self.time = time
        self.accountResettableStores = [
            factionStore, companionStore, notificationStore, tornRequester,
            pollingStore, resolvedAccount, liveNextActionStore,
        ]

        wireStoreCollaborations(companionEnvironment: companionEnv)
        loadPersistedState()
    }

    /// Removes data that belongs to the previously authenticated Torn account. Local
    /// preferences (watchlist, watched threads, appearance) intentionally remain.
    func resetAccountScopedState() {
        widgets.clearWidgets()
        player = PlayerState(time: time)
        for store in accountResettableStores {
            store.resetForAccountChange()
        }
    }

    private func wireStoreCollaborations(companionEnvironment: DefaultCompanionEnvironment) {
        let playerProvider: @MainActor () -> PlayerState = { [weak self] in self?.player ?? PlayerState() }
        let clockProvider: @MainActor () -> ServerClock = { [weak self] in self?.player.serverClock ?? .synchronized }

        accountSession.onAPIKeyChanged = { [weak self] newValue in
            guard let self else { return }
            self.resetAccountScopedState()
            self.notifications.resetDeduplicationForAPIKeyChange()
            if newValue.isEmpty { self.polling.stopAllPolling() }
            self.polling.keyValidation = .idle
        }
        companionEnvironment.hasActiveOrganizedCrimeProvider = { [weak self] in self?.player.organizedCrime != nil }
        liveNextAction.playerProvider = playerProvider
        widgets.playerProvider = playerProvider
        userSnapshots.playerProvider = playerProvider
        liveNextAction.stockBonusReadyProvider = { [weak self] now in
            guard let self,
                  self.companion.enabled.contains(.stocks),
                  self.companion.errors["user.stocksv2"] == nil,
                  let checked = self.companion.fetchedAt["user.stocksv2"],
                  now.timeIntervalSince(checked) < 600 else { return false }
            return self.companion.stocks.contains { $0.bonus.available }
        }
        liveNextAction.onHiddenCategoriesChanged = { [weak self] in self?.widgets.publishWidgets() }
        diagnostics.lastSuccessfulRefreshProvider = { [weak self] in self?.player.lastUpdated }
        referenceCatalog.onItemCatalogLoaded = { [weak self] in
            guard let self else { return }
            self.watchlist.backfillNames(from: self.referenceCatalog.itemCatalog)
        }
        notifications.onTravelNotificationSettingsChanged = { [weak self] in
            guard let self else { return }
            self.notifications.syncScheduledTravelNotifications(
                travel: self.player.data?.travel, serverClock: self.player.serverClock
            )
        }
        notifications.onChainAlertPreferencesChanged = { [weak self] in
            guard let self else { return }
            if self.faction.liveChain?.isActive == true || self.liveNextAction.liveTimer.isRunning {
                self.liveNextAction.manageLiveTimer()
            }
        }
        notifications.onForeignStockAlertPreferencesChanged = { [weak self] in self?.polling.syncForeignStockPolling() }
        polling.lastFetchTimeProvider = { [weak self] in self?.player.lastFetchTime ?? .distantPast }
        polling.onRefreshIntervalChanged = { [weak self] in self?.notifications.updateRefreshInterval($0) }
        polling.onFetchData = { [weak self] in self?.userSnapshots.fetchData(reusingPollSequence: $0) ?? false }
        polling.onTriggerReferenceData = { [weak self] in self?.referenceCatalog.triggerReferenceDataFetchIfNeeded() }
        polling.onResetAccountScopedState = { [weak self] in self?.resetAccountScopedState() }
        polling.onCancelUpdateCheck = { [weak self] in self?.feedback.cancelUpdateCheck() }

        faction.configure(requester: requester, time: time, serverClockProvider: clockProvider) { [weak self] in
            guard let self else { return }
            self.notifications.checkChainNotification(fromPoll: true, chain: self.faction.liveChain, serverNow: self.player.serverNow)
            self.liveNextAction.manageLiveTimer()
        }
        watchlist.configure(
            accountSession: accountSession, requester: requester, connectivity: connectivity,
            notifications: notifications, referenceCatalog: referenceCatalog, time: time, serverClockProvider: clockProvider
        )
        forumWatch.configure(
            accountSession: accountSession, requester: requester, connectivity: connectivity,
            notifications: notifications, time: time
        ) { [weak self] in self?.polling.lastForumFetchAt = $0 }
        stakeouts.configure(
            accountSession: accountSession, requester: requester, connectivity: connectivity,
            notifications: notifications, time: time,
            onSyncPolling: { [weak self] in self?.polling.syncStakeoutPolling() },
            onStopPolling: { [weak self] in self?.polling.stopStakeoutPolling() },
            onFetchCompleted: { [weak self] in self?.polling.lastStakeoutFetchAt = $0 }
        )

        connectivity.onConnectivityRestored = { [weak self] in self?.polling.refreshNow() }
        requester.onAccountError = { [weak self] in self?.polling.handleAccountError($0, for: $1) }
        watchlist.onItemsChanged = { [weak self] in self?.polling.syncPriceAlertPolling() }
        foreignStocks.onWatchStateChanged = { [weak self] in self?.polling.syncForeignStockPolling() }
        foreignStocks.onWatchRuleUpserted = { [weak self] rule in
            guard let self else { return }
            self.notifications.seedForeignStockRestockLatch(for: rule, snapshot: self.foreignStocks.snapshot)
        }
        foreignStocks.onSnapshotUpdated = { [weak self] snapshot in
            guard let self else { return }
            self.notifications.evaluateForeignStockRestockAlerts(for: snapshot, watchRules: self.foreignStocks.watchRules)
        }
        forumWatch.onConfigChanged = { [weak self] in self?.polling.syncForumPollingInterval() }
        stakeouts.onConfigChanged = { [weak self] in self?.polling.syncStakeoutPolling() }
        stakeouts.onTargetsChanged = { [weak self] in self?.polling.syncStakeoutPolling() }
    }

    private func loadPersistedState() {
        watchlist.load()
        forumWatch.load()
        stakeouts.load()
        referenceCatalog.loadStocksMetadataFromCache()
        referenceCatalog.loadItemCatalogFromCache()
    }
}
