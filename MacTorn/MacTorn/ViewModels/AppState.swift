import Foundation
import Observation
import WidgetKit
import os.log

@MainActor
@Observable
class AppState {
    private static let appLogger = Logger(subsystem: TornConstants.logSubsystem, category: "AppState")
    var logger: Logger { Self.appLogger }
    // MARK: - Focused Domain Stores
    let preferences: PreferencesStore
    let companion: CompanionStore
    let foreignStocks: ForeignStockStore
    let referenceCatalog: ReferenceCatalogStore
    let notifications: NotificationSettingsStore
    let liveNextAction: LiveNextActionStore
    let polling: PollingSessionCoordinator
    let diagnostics: DiagnosticsStore
    /// Torn data for the signed-in account. Replaced wholesale on an account change.
    var player = PlayerState()

    // MARK: - Persisted Account & Polling Facade
    var apiKey: String {
        get { accountSession.apiKey }
        set {
            guard accountSession.updateAPIKey(newValue) else { return }
            resetAccountScopedState()
            // Dedup latches are per-account facts (this chain already alerted, this OC was announced, this
            // bounty was reported), so switching accounts must forget them. Done here rather than in
            // `resetAccountScopedState()` on purpose: that method also runs on a transient permanent-key
            // error, where clearing the latches would re-fire alerts the user has already seen.
            notifications.resetDeduplicationForAPIKeyChange()
            if newValue.isEmpty {
                stopPolling()
                stopForumPolling()
                stopStakeoutPolling()
            }
            keyValidation = .idle
        }
    }

    /// True after a permanent key error (Torn codes 1/2/18) halted polling.
    /// Blocks auto-restart (e.g. on MenuBarExtra open) until the user changes the key.
    /// `internal` for `@testable`.
    var keyHalted: Bool {
        get { accountSession.isHalted }
        set { accountSession.isHalted = newValue }
    }

    /// A key to spend, not halted, and online: the precondition for any Torn call.
    var canTalkToTorn: Bool { !apiKey.isEmpty && !keyHalted && connectivity.isConnected }

    // MARK: - Polling & Key Validation Facade
    var keyValidation: KeyValidationState {
        get { polling.keyValidation }
        set { polling.keyValidation = newValue }
    }
    var keyValidationGeneration: UInt {
        get { polling.keyValidationGeneration }
        set { polling.keyValidationGeneration = newValue }
    }
    var refreshInterval: Int {
        get { polling.refreshInterval }
        set { polling.refreshInterval = newValue }
    }
    var errorMsg: String? {
        get { polling.errorMsg }
        set { polling.errorMsg = newValue }
    }
    var isLoading: Bool {
        get { polling.isLoading }
        set { polling.isLoading = newValue }
    }
    var pollTimer: RepeatingTimer { polling.pollTimer }
    var forumTimer: RepeatingTimer { polling.forumTimer }
    var priceAlertTimer: RepeatingTimer { polling.priceAlertTimer }
    var foreignStockTimer: RepeatingTimer { polling.foreignStockTimer }
    var stakeoutTimer: RepeatingTimer { polling.stakeoutTimer }
    var lastForumFetchAt: Date? {
        get { polling.lastForumFetchAt }
        set { polling.lastForumFetchAt = newValue }
    }
    var lastStakeoutFetchAt: Date? {
        get { polling.lastStakeoutFetchAt }
        set { polling.lastStakeoutFetchAt = newValue }
    }
    var pollSequence: UInt {
        get { polling.pollSequence }
        set { polling.pollSequence = newValue }
    }
    var lastManualRefreshAt: Date? {
        get { polling.lastManualRefreshAt }
        set { polling.lastManualRefreshAt = newValue }
    }
    var lastManualRefreshGeneration: UInt? {
        get { polling.lastManualRefreshGeneration }
        set { polling.lastManualRefreshGeneration = newValue }
    }
    var keyInfoTask: Task<Void, Never>? {
        get { polling.keyInfoTask }
        set { polling.keyInfoTask = newValue }
    }
    var firstFetchTask: Task<Void, Never>? {
        get { polling.firstFetchTask }
        set { polling.firstFetchTask = newValue }
    }
    var firstFetchGeneration: UInt {
        get { polling.firstFetchGeneration }
        set { polling.firstFetchGeneration = newValue }
    }
    var awaitingFirstKeyInfo: Bool {
        get { polling.awaitingFirstKeyInfo }
        set { polling.awaitingFirstKeyInfo = newValue }
    }
    var keyResumeTask: Task<Void, Never>? {
        get { polling.keyResumeTask }
        set { polling.keyResumeTask = newValue }
    }
    var updateCheckTask: Task<Void, Never>? {
        get { polling.updateCheckTask }
        set { polling.updateCheckTask = newValue }
    }

    static let refreshIntervals = PollingSessionCoordinator.refreshIntervals
    static let manualRefreshMinInterval = PollingSessionCoordinator.manualRefreshMinInterval
    static let keyInfoMaxAge = PollingSessionCoordinator.keyInfoMaxAge

    // MARK: - Notification Settings Facade
    var notificationRules: [NotificationRule] {
        get { notifications.notificationRules }
        set { notifications.notificationRules = newValue }
    }
    var travelNotificationSettings: [TravelNotificationSetting] {
        get { notifications.travelNotificationSettings }
        set { notifications.travelNotificationSettings = newValue }
    }
    var alertPreferences: AlertPreferences {
        get { notifications.alertPreferences }
        set { notifications.alertPreferences = newValue }
    }
    var cachedEnabledChainThresholds: [ChainAlertSetting] {
        get { notifications.cachedEnabledChainThresholds }
        set { notifications.cachedEnabledChainThresholds = newValue }
    }
    var chainThresholdDangerState: [Int: Bool] {
        get { notifications.chainThresholdDangerState }
        set { notifications.chainThresholdDangerState = newValue }
    }
    var notificationCoordinator: NotificationCoordinator { notifications.coordinator }
    static let chainWarningThreshold = NotificationSettingsStore.chainWarningThreshold

    // MARK: - Reference Catalog Facade
    var stocksMetadata: [Int: StockMetadata] {
        get { referenceCatalog.stocksMetadata }
        set { referenceCatalog.stocksMetadata = newValue }
    }
    var itemCatalog: [Int: String] {
        get { referenceCatalog.itemCatalog }
        set { referenceCatalog.itemCatalog = newValue }
    }
    var itemCatalogLookups: ItemCatalogLookups {
        get { referenceCatalog.itemCatalogLookups }
        set { referenceCatalog.itemCatalogLookups = newValue }
    }
    var itemCatalogLookupsVersion: UInt { referenceCatalog.itemCatalogLookupsVersion }
    var itemSearchIndex: [ItemSearchIndexEntry] {
        get { referenceCatalog.itemSearchIndex }
        set { referenceCatalog.itemSearchIndex = newValue }
    }
    var itemSearchIndexDirty: Bool {
        get { referenceCatalog.itemSearchIndexDirty }
        set { referenceCatalog.itemSearchIndexDirty = newValue }
    }
    var stocksBackoff: RetryBackoff {
        get { referenceCatalog.stocksBackoff }
        set { referenceCatalog.stocksBackoff = newValue }
    }
    var itemCatalogBackoff: RetryBackoff {
        get { referenceCatalog.itemCatalogBackoff }
        set { referenceCatalog.itemCatalogBackoff = newValue }
    }
    var itemCatalogFetchedAt: Date? {
        get { referenceCatalog.itemCatalogFetchedAt }
        set { referenceCatalog.itemCatalogFetchedAt = newValue }
    }
    var itemCatalogCacheExpanded: Bool {
        get { referenceCatalog.itemCatalogCacheExpanded }
        set { referenceCatalog.itemCatalogCacheExpanded = newValue }
    }
    var cachedShopCatalog: [ShopItem]? {
        get { referenceCatalog.cachedShopCatalog }
        set { referenceCatalog.cachedShopCatalog = newValue }
    }
    var cachedExpandedCatalog: [Int: CachedCatalogItem]? {
        get { referenceCatalog.cachedExpandedCatalog }
        set { referenceCatalog.cachedExpandedCatalog = newValue }
    }
    var itemCatalogGeneration: UInt {
        get { referenceCatalog.itemCatalogGeneration }
        set { referenceCatalog.itemCatalogGeneration = newValue }
    }
    var itemCatalogHydrationTask: Task<Void, Never>? {
        get { referenceCatalog.itemCatalogHydrationTask }
        set { referenceCatalog.itemCatalogHydrationTask = newValue }
    }
    var isHydratingItemCatalogCache: Bool {
        get { referenceCatalog.isHydratingItemCatalogCache }
        set { referenceCatalog.isHydratingItemCatalogCache = newValue }
    }
    var itemCatalogCacheDecoder: @Sendable (Data) async -> DecodedItemCatalogCache? {
        get { referenceCatalog.itemCatalogCacheDecoder }
        set { referenceCatalog.itemCatalogCacheDecoder = newValue }
    }

    // MARK: - Live Next Action Facade
    var menuBarNextEventEnabled: Bool {
        get { liveNextAction.menuBarNextEventEnabled }
        set { liveNextAction.menuBarNextEventEnabled = newValue }
    }
    var hiddenNextActionCategories: Set<NextActionCategory> {
        get { liveNextAction.hiddenNextActionCategories }
        set { liveNextAction.hiddenNextActionCategories = newValue }
    }
    var hiddenNextActionCategoriesVersion: UInt {
        get { liveNextAction.hiddenNextActionCategoriesVersion }
        set { liveNextAction.hiddenNextActionCategoriesVersion = newValue }
    }
    var cachedFutureNextEvents: [CachedNextEventDeadline] {
        get { liveNextAction.cachedFutureNextEvents }
        set { liveNextAction.cachedFutureNextEvents = newValue }
    }
    var nextActionScheduleCacheKey: NextActionScheduleCacheKey? {
        get { liveNextAction.nextActionScheduleCacheKey }
        set { liveNextAction.nextActionScheduleCacheKey = newValue }
    }
    var nextActionScheduleBuildCount: Int {
        get { liveNextAction.nextActionScheduleBuildCount }
        set { liveNextAction.nextActionScheduleBuildCount = newValue }
    }
    var liveTimer: RepeatingTimer { liveNextAction.liveTimer }

    // MARK: - App-level UI State
    var widgetStore: WidgetSnapshotStore?
    @ObservationIgnored var widgetPublicationTask: Task<Void, Never>?
    @ObservationIgnored var reloadWidgetTimelines: () -> Void = { WidgetCenter.shared.reloadAllTimelines() }
    var quickLinks: [KeyboardShortcut] = KeyboardShortcut.defaults
    var updateAvailable: GitHubRelease?
    var feedbackState: AppFeedbackState?
    var showFeedbackPrompt: Bool = false
    static let feedbackThresholds: [TimeInterval] = [3600, 7 * 86400, 30 * 86400]

    // MARK: - Derived Account Properties
    var factionData: FactionData? { faction.basic }

    var liveChain: Chain? {
        guard let chain = faction.basic?.chain else { return nil }
        return Chain(current: chain.current,
                     maximum: chain.max,
                     timeout: chain.timeout,
                     cooldown: chain.cooldown)
    }

    var serverNow: Date { player.serverClock.serverNow(time.now) }
    var serverFetchTime: Date { player.serverClock.serverNow(player.lastFetchTime) }

    // MARK: - Infrastructure Dependencies
    @ObservationIgnored let updateManager: UpdateManager
    @ObservationIgnored let requester: TornRequester
    @ObservationIgnored let notifier: Notifying
    @ObservationIgnored let connectivity: NetworkConnectivity
    @ObservationIgnored let accountSession: AccountSessionStore
    @ObservationIgnored let userSnapshotService: UserSnapshotServicing
    @ObservationIgnored let faction: FactionStore
    @ObservationIgnored let watchlist: MarketWatchService
    @ObservationIgnored let forumWatch: ForumWatchService
    @ObservationIgnored let stakeouts: StakeoutService
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored let time: TimeSource
    @ObservationIgnored private let accountResettableStores: [any AccountResettable]

    init(session: NetworkSession = URLSession.shared,
         connectivity: NetworkConnectivity? = nil,
         defaults: UserDefaults = .standard,
         preferences: PreferencesStore? = nil,
         time: TimeSource = SystemTimeSource(),
         pollingCoordinator: PollingCoordinator? = nil,
         accountSession: AccountSessionStore? = nil,
         userSnapshotService: UserSnapshotServicing? = nil,
         notifier: Notifying = SilentNotifier()) {
        let resolvedDefaults = preferences?.defaults ?? defaults
        let resolvedPreferences = preferences ?? PreferencesStore(defaults: resolvedDefaults)
        let resolvedConnectivity = connectivity ?? NetworkMonitor.shared
        let resolvedAccountSession = accountSession
            ?? AccountSessionStore(defaults: resolvedDefaults, credentialStore: InMemoryAPIKeyStore())
        let factionStore = FactionStore()
        let watchlistService = MarketWatchService(defaults: resolvedDefaults)
        let forumWatchService = ForumWatchService(defaults: resolvedDefaults)
        let tornRequester = TornRequester(session: session, time: time, account: resolvedAccountSession,
                                          budget: pollingCoordinator)
        let referenceCatalogStore = ReferenceCatalogStore(
            defaults: resolvedDefaults,
            time: time,
            requester: tornRequester,
            accountSession: resolvedAccountSession
        )
        let pollingStore = PollingSessionCoordinator(
            defaults: resolvedDefaults,
            time: time,
            connectivity: resolvedConnectivity,
            accountSession: resolvedAccountSession,
            requester: tornRequester,
            watchlist: watchlistService,
            forumWatch: forumWatchService
        )
        let notificationStore = NotificationSettingsStore(
            defaults: resolvedDefaults,
            notifier: notifier,
            time: time,
            refreshInterval: TimeInterval(pollingStore.refreshInterval)
        )
        let liveNextActionStore = LiveNextActionStore(
            preferences: resolvedPreferences,
            time: time,
            faction: factionStore,
            notifications: notificationStore,
            playerProvider: { PlayerState() }
        )
        let diagnosticsStore = DiagnosticsStore(
            requester: tornRequester,
            connectivity: resolvedConnectivity,
            notifier: notifier,
            accountSession: resolvedAccountSession,
            watchlist: watchlistService,
            forumWatch: forumWatchService,
            polling: pollingStore,
            time: time
        )
        let companionEnvironment = DefaultCompanionEnvironment(
            requester: tornRequester,
            connectivity: resolvedConnectivity,
            time: time,
            accountSession: resolvedAccountSession,
            catalogStore: referenceCatalogStore,
            alertDispatcher: notificationStore
        )
        let companionStore = CompanionStore(defaults: resolvedDefaults, environment: companionEnvironment)

        self.preferences = resolvedPreferences
        self.companion = companionStore
        self.foreignStocks = ForeignStockStore(session: session, preferences: resolvedPreferences, time: time)
        self.referenceCatalog = referenceCatalogStore
        self.notifications = notificationStore
        self.liveNextAction = liveNextActionStore
        self.polling = pollingStore
        self.diagnostics = diagnosticsStore
        self.notifier = notifier
        self.updateManager = UpdateManager(session: session)
        self.connectivity = resolvedConnectivity
        self.defaults = resolvedDefaults
        self.time = time
        self.accountSession = resolvedAccountSession
        self.userSnapshotService = userSnapshotService ?? UserSnapshotService(session: session)
        self.faction = factionStore
        self.watchlist = watchlistService
        self.forumWatch = forumWatchService
        self.stakeouts = StakeoutService(defaults: resolvedDefaults)
        self.requester = tornRequester
        self.accountResettableStores = [
            factionStore,
            companionStore,
            notificationStore,
            tornRequester,
            pollingStore,
            resolvedAccountSession,
            liveNextActionStore,
        ]
        self.quickLinks = QuickLinks.load(from: resolvedDefaults)

        companionEnvironment.hasActiveOrganizedCrimeProvider = { [weak self] in
            self?.player.organizedCrime != nil
        }
        liveNextActionStore.playerProvider = { [weak self] in
            self?.player ?? PlayerState()
        }
        liveNextActionStore.stockBonusReadyProvider = { [weak self] now in
            guard let self,
                  self.companion.enabled.contains(.stocks),
                  self.companion.errors["user.stocksv2"] == nil,
                  let checked = self.companion.fetchedAt["user.stocksv2"],
                  now.timeIntervalSince(checked) < 600 else { return false }
            return self.companion.stocks.contains { $0.bonus.available }
        }
        liveNextActionStore.onHiddenCategoriesChanged = { [weak self] in
            self?.publishWidgets()
        }
        diagnosticsStore.lastSuccessfulRefreshProvider = { [weak self] in
            self?.player.lastUpdated
        }
        referenceCatalogStore.onItemCatalogLoaded = { [weak self] in
            self?.backfillWatchlistNames()
        }
        notificationStore.onTravelNotificationSettingsChanged = { [weak self] in
            self?.syncScheduledTravelNotifications()
        }
        notificationStore.onChainAlertPreferencesChanged = { [weak self] in
            guard let self else { return }
            if self.liveChain?.isActive == true || self.liveTimer.isRunning {
                self.manageLiveTimer()
            }
        }
        notificationStore.onForeignStockAlertPreferencesChanged = { [weak self] in
            self?.syncForeignStockPolling()
        }
        pollingStore.lastFetchTimeProvider = { [weak self] in
            self?.player.lastFetchTime ?? .distantPast
        }
        pollingStore.onRefreshIntervalChanged = { [weak self] interval in
            self?.notifications.updateRefreshInterval(interval)
        }
        pollingStore.onFetchData = { [weak self] reusingPollSequence in
            self?.fetchData(reusingPollSequence: reusingPollSequence) ?? false
        }
        pollingStore.onTriggerReferenceData = { [weak self] in
            self?.triggerReferenceDataFetchIfNeeded()
        }
        pollingStore.onResetAccountScopedState = { [weak self] in
            self?.resetAccountScopedState()
        }
        pollingStore.onRefreshForumWatch = { [weak self] in
            self?.refreshForumWatch()
        }
        pollingStore.onRefreshPriceAlerts = { [weak self] in
            self?.refreshPriceAlerts()
        }
        pollingStore.onSyncForeignStockPolling = { [weak self] in
            self?.syncForeignStockPolling()
        }
        pollingStore.onStopForeignStockPolling = { [weak self] cancelInFlight in
            self?.stopForeignStockPolling(cancelInFlight: cancelInFlight)
        }
        pollingStore.onSyncStakeoutPolling = { [weak self] in
            self?.syncStakeoutPolling()
        }
        pollingStore.onStopStakeoutPolling = { [weak self] in
            self?.stopStakeoutPolling()
        }

        watchlist.load()
        forumWatch.load()
        stakeouts.load()
        loadFeedbackState()
        referenceCatalog.loadStocksMetadataFromCache()
        referenceCatalog.loadItemCatalogFromCache()

        resolvedPreferences.onMenuBarNextEventChanged = { [weak self] _ in
            self?.manageLiveTimer()
        }

        // When the network comes back after an outage, refresh once immediately instead of waiting up to a
        // full refresh interval. `refreshNow` routes through the same throttled, budget-gated path, so this
        // cannot stampede requests. The callback is only invoked on the main actor (NetworkMonitor hops to it).
        self.connectivity.onConnectivityRestored = { [weak self] in
            self?.refreshNow()
        }
        requester.onAccountError = { [weak self] error, endpointID in
            self?.handleAccountError(error, for: endpointID)
        }
        watchlist.onItemsChanged = { [weak self] in self?.syncPriceAlertPolling() }
        foreignStocks.onWatchStateChanged = { [weak self] in self?.syncForeignStockPolling() }
        foreignStocks.onWatchRuleUpserted = { [weak self] rule in
            self?.seedForeignStockRestockLatch(for: rule)
        }
        foreignStocks.onSnapshotUpdated = { [weak self] snapshot in
            self?.evaluateForeignStockRestockAlerts(for: snapshot)
        }
        forumWatch.onConfigChanged = { [weak self] in
            guard let self, self.forumTimer.isRunning,
                  self.forumTimer.interval != Double(self.forumWatch.config.pollingIntervalSeconds) else { return }
            self.installForumTimer()
        }
        stakeouts.onConfigChanged = { [weak self] in self?.syncStakeoutPolling() }
        stakeouts.onTargetsChanged = { [weak self] in self?.syncStakeoutPolling() }
    }

    /// Removes data that belongs to the previously authenticated Torn account. Local
    /// preferences (watchlist, watched threads, appearance) intentionally remain.
    func resetAccountScopedState() {
        clearWidgets()
        player = PlayerState()
        for store in accountResettableStores {
            store.resetForAccountChange()
        }
    }

    // MARK: - Quick Links

    @discardableResult
    func addQuickLink(name: String, url: String) -> Result<KeyboardShortcut, QuickLinkValidationError> {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return .failure(.emptyName) }
        switch QuickLinks.normalizedURL(from: url) {
        case .failure(let error):
            return .failure(error)
        case .success(let normalized):
            let shortcut = KeyboardShortcut(
                id: UUID().uuidString,
                name: trimmedName,
                url: normalized.absoluteString,
                keyEquivalent: "",
                modifiers: []
            )
            quickLinks.append(shortcut)
            QuickLinks.save(quickLinks, to: defaults)
            return .success(shortcut)
        }
    }

    func isQuickLinkPresetAdded(_ preset: QuickLinkPreset) -> Bool {
        QuickLinks.containsPreset(preset, in: quickLinks)
    }

    @discardableResult
    func addQuickLinkPreset(_ preset: QuickLinkPreset) -> KeyboardShortcut? {
        guard !isQuickLinkPresetAdded(preset) else { return nil }
        let shortcut = KeyboardShortcut(
            id: UUID().uuidString,
            name: preset.name,
            url: preset.url,
            keyEquivalent: "",
            modifiers: []
        )
        quickLinks.append(shortcut)
        QuickLinks.save(quickLinks, to: defaults)
        return shortcut
    }

    @discardableResult
    func updateQuickLink(id: String, name: String, url: String) -> Result<KeyboardShortcut, QuickLinkValidationError> {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return .failure(.emptyName) }
        switch QuickLinks.normalizedURL(from: url) {
        case .failure(let error):
            return .failure(error)
        case .success(let normalized):
            guard let index = quickLinks.firstIndex(where: { $0.id == id }) else {
                return .failure(.invalidURL)
            }
            quickLinks[index].name = trimmedName
            quickLinks[index].url = normalized.absoluteString
            QuickLinks.save(quickLinks, to: defaults)
            return .success(quickLinks[index])
        }
    }

    func moveQuickLinkUp(id: String) {
        guard let index = quickLinks.firstIndex(where: { $0.id == id }), index > 0 else { return }
        quickLinks.swapAt(index, index - 1)
        QuickLinks.save(quickLinks, to: defaults)
    }

    func moveQuickLinkDown(id: String) {
        guard let index = quickLinks.firstIndex(where: { $0.id == id }), index + 1 < quickLinks.count else { return }
        quickLinks.swapAt(index, index + 1)
        QuickLinks.save(quickLinks, to: defaults)
    }

    func removeQuickLink(id: String) {
        guard let index = quickLinks.firstIndex(where: { $0.id == id }) else { return }
        quickLinks.remove(at: index)
        QuickLinks.save(quickLinks, to: defaults)
    }

    func restoreQuickLink(_ shortcut: KeyboardShortcut, at index: Int) {
        guard !quickLinks.contains(where: { $0.id == shortcut.id }) else { return }
        let targetIndex = min(max(index, 0), quickLinks.count)
        quickLinks.insert(shortcut, at: targetIndex)
        QuickLinks.save(quickLinks, to: defaults)
    }

    func resetQuickLinks() {
        QuickLinks.reset(in: defaults)
        quickLinks = KeyboardShortcut.defaults
    }

    func restoreQuickLinks(_ shortcuts: [KeyboardShortcut]) {
        quickLinks = shortcuts
        QuickLinks.save(quickLinks, to: defaults)
    }
}
