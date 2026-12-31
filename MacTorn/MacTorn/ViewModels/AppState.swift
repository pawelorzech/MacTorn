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
    let npcLoot: NPCLootStore
    let referenceCatalog: ReferenceCatalogStore
    let notifications: NotificationSettingsStore
    let liveNextAction: LiveNextActionStore
    let polling: PollingSessionCoordinator
    let diagnostics: DiagnosticsStore
    /// Torn data for the signed-in account. Replaced wholesale on an account change.
    var player = PlayerState()

    /// Signed-in player's ID, preferring hydrated profile data and falling back to cached key info.
    var effectivePlayerId: Int? {
        player.data?.playerId ?? requester.keyInfo?.user.id
    }

    /// The player's missing OC item requirement, if their active OC slot requires an unavailable item.
    var missingOCItemRequirement: OCItemRequirement? {
        guard let oc = player.organizedCrime, let playerId = effectivePlayerId else { return nil }
        return oc.missingItemRequirement(playerId: playerId)
    }

    /// True when the player's active OC slot is currently blocked by a missing required item.
    var hasMissingOCItem: Bool {
        missingOCItemRequirement != nil
    }
    /// Suppresses the Sentry opt-in modal during first-run onboarding until the player has
    /// viewed live dashboard data and closed the panel.
    var isDeferringSentryPromptForOnboarding = false
    /// True while `updateAPIKey(_:)` is durably binding pending backup state and persisting to Keychain.
    private(set) var isPreparingAPIKeySave = false

    var isAPIKeySaveInFlight: Bool {
        isPreparingAPIKeySave || accountSession.isSavingAPIKey
    }

    // MARK: - Persisted Account & Polling Facade
    var apiKey: String {
        get { accountSession.apiKey }
        set {
            guard !isAPIKeySaveInFlight else { return }
            let previousKey = accountSession.apiKey
            let bindingResult = preparePendingBackupBindingIfNeeded(
                previousKey: previousKey,
                newValue: newValue
            )
            let boundGeneration: UInt?
            switch bindingResult {
            case .notNeeded:
                boundGeneration = nil
            case .bound(let generation):
                boundGeneration = generation
            case .failed:
                accountSession.recordPersistenceError(
                    "Could not save pending backup settings before updating your API key. Try again."
                )
                return
            }
            guard accountSession.updateAPIKeySynchronously(newValue) else {
                if let boundGeneration {
                    companion.clearPendingBackupStockPriceAlertsTargetBinding(expectedGeneration: boundGeneration)
                }
                return
            }
            applyAPIKeyChange(newValue, previousKey: previousKey, boundPendingGeneration: boundGeneration)
        }
    }

    @discardableResult
    func updateAPIKey(_ newValue: String) async -> Bool {
        guard !isAPIKeySaveInFlight else { return false }
        isPreparingAPIKeySave = true
        defer { isPreparingAPIKeySave = false }

        let previousKey = accountSession.apiKey
        let bindingResult = await preparePendingBackupBindingIfNeededAsync(
            previousKey: previousKey,
            newValue: newValue
        )
        let boundGeneration: UInt?
        switch bindingResult {
        case .notNeeded:
            boundGeneration = nil
        case .bound(let generation):
            boundGeneration = generation
        case .failed:
            accountSession.recordPersistenceError(
                "Could not save pending backup settings before updating your API key. Try again."
            )
            return false
        }
        guard await accountSession.updateAPIKey(newValue) else {
            if let boundGeneration {
                await companion.clearPendingBackupStockPriceAlertsTargetBindingAsync(
                    expectedGeneration: boundGeneration
                )
            }
            return false
        }
        applyAPIKeyChange(newValue, previousKey: previousKey, boundPendingGeneration: boundGeneration)
        return true
    }

    private func preparePendingBackupBindingIfNeeded(
        previousKey: String,
        newValue: String
    ) -> PendingBackupBindingResult {
        guard !accountSession.isHydratingCredentials,
              previousKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .notNeeded
        }
        return companion.bindPendingBackupStockPriceAlerts(toAPIKey: newValue)
    }

    private func preparePendingBackupBindingIfNeededAsync(
        previousKey: String,
        newValue: String
    ) async -> PendingBackupBindingResult {
        guard !accountSession.isHydratingCredentials,
              previousKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .notNeeded
        }
        return await companion.bindPendingBackupStockPriceAlertsAsync(toAPIKey: newValue)
    }

    private func applyAPIKeyChange(
        _ newValue: String,
        previousKey: String,
        boundPendingGeneration: UInt?
    ) {
        resetAccountScopedState()
        // Dedup latches are per-account facts (this chain already alerted, this OC was announced, this
        // bounty was reported), so switching accounts must forget them. Done here rather than in
        // `resetAccountScopedState()` on purpose: that method also runs on a transient permanent-key
        // error, where clearing the latches would re-fire alerts the user has already seen.
        notifications.resetDeduplicationForAPIKeyChange()
        requester.removePersistedKeyInfo(keeping: newValue.isEmpty ? nil : newValue)
        if newValue != previousKey {
            NetworthBaselineStore.clear(defaults: defaults)
        }
        if newValue.isEmpty {
            if !previousKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               companion.pendingBackupStockPriceAlertsTargetFingerprint == nil {
                companion.clearPendingBackupStockPriceAlerts()
            }
            stopPolling()
            stopStakeoutPolling()
            stopEnemyRosterPolling()
        } else {
            if previousKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                companion.applyPendingBackupStockPriceAlertsIfNeeded(expectedGeneration: boundPendingGeneration)
            }
            requester.restoreCachedKeyInfo()
        }
        keyValidation = .idle
    }

    /// True after a permanent key error (Torn codes 1/2/18) halted polling.
    /// Blocks auto-restart (e.g. on MenuBarExtra open) until the user changes the key.
    /// `internal` for `@testable`.
    var keyHalted: Bool {
        get { accountSession.isHalted }
        set { accountSession.isHalted = newValue }
    }

    /// A key to spend, not halted, and online: the precondition for any Torn call.
    var canTalkToTorn: Bool { accountSession.canTalkToTorn(using: connectivity) }

    // MARK: - Polling & Key Validation Facade
    var keyValidation: KeyValidationState {
        get { polling.keyValidation }
        set { polling.keyValidation = newValue }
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
    var npcLootTimer: RepeatingTimer { polling.npcLootTimer }
    var stakeoutTimer: RepeatingTimer { polling.stakeoutTimer }
    var enemyRosterTimer: RepeatingTimer { polling.enemyRosterTimer }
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
    var updateCheckTask: Task<Void, Never>? {
        get { polling.updateCheckTask }
        set { polling.updateCheckTask = newValue }
    }

    static let refreshIntervals = PollingSessionCoordinator.refreshIntervals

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
    var itemCatalogCacheExpanded: Bool {
        get { referenceCatalog.itemCatalogCacheExpanded }
        set { referenceCatalog.itemCatalogCacheExpanded = newValue }
    }
    var cachedShopCatalog: [ShopItem]? {
        get { referenceCatalog.cachedShopCatalog }
        set { referenceCatalog.cachedShopCatalog = newValue }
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
    var menuBarActiveChainEnabled: Bool {
        get { liveNextAction.menuBarActiveChainEnabled }
        set { liveNextAction.menuBarActiveChainEnabled = newValue }
    }
    var menuBarNextEventEnabled: Bool {
        get { liveNextAction.menuBarNextEventEnabled }
        set { liveNextAction.menuBarNextEventEnabled = newValue }
    }
    var hiddenNextActionCategories: Set<NextActionCategory> {
        get { liveNextAction.hiddenNextActionCategories }
        set { liveNextAction.hiddenNextActionCategories = newValue }
    }
    var cachedFutureNextEvents: [CachedNextEventDeadline] {
        get { liveNextAction.cachedFutureNextEvents }
        set { liveNextAction.cachedFutureNextEvents = newValue }
    }
    var nextActionScheduleBuildCount: Int {
        get { liveNextAction.nextActionScheduleBuildCount }
        set { liveNextAction.nextActionScheduleBuildCount = newValue }
    }
    var liveTimer: RepeatingTimer { liveNextAction.liveTimer }

    // MARK: - App-level UI State
    var widgetStore: WidgetSnapshotStore?
    @ObservationIgnored var widgetPublicationTask: Task<Void, Never>?
    @ObservationIgnored var lastPublishedWidgetSnapshot: WidgetSnapshot?
    @ObservationIgnored let widgetPublicationCoordinator = WidgetPublicationCoordinator()
    @ObservationIgnored var widgetPublicationPending = false
    @ObservationIgnored var widgetPublicationBatchDepth = 0
    @ObservationIgnored var writeWidgetSnapshotToStore: @Sendable (WidgetSnapshotStore, WidgetSnapshot, @Sendable () throws -> Bool) throws -> Bool = { _, _, commit in
        try commit()
    }
    @ObservationIgnored var reloadWidgetTimelines: () -> Void = {
        Task.detached(priority: .utility) {
            WidgetCenter.shared.reloadAllTimelines()
        }
    }
    @ObservationIgnored private var hasStartedLaunchServices = false
    @ObservationIgnored var backgroundServicesTask: Task<Void, Never>?
    @ObservationIgnored var companyPreResetTask: Task<Void, Never>?
    @ObservationIgnored var companyPreResetSleep: @MainActor (TimeInterval) async throws -> Void = {
        try await Task.sleep(for: .seconds($0))
    }
    var quickLinks: [KeyboardShortcut] = KeyboardShortcut.defaults {
        didSet {
            if !isApplyingQuickLinksHydration {
                quickLinksHydrationGeneration &+= 1
            }
        }
    }
    var updateAvailable: GitHubRelease?
    var feedbackState: AppFeedbackState? {
        didSet {
            if !isApplyingFeedbackHydration {
                feedbackStateHydrationGeneration &+= 1
            }
        }
    }
    var showFeedbackPrompt: Bool = false
    private(set) var isHydratingPersistedState: Bool = false
    @ObservationIgnored private(set) var quickLinksHydrationGeneration: UInt = 0
    @ObservationIgnored private var isApplyingQuickLinksHydration = false
    @ObservationIgnored var feedbackStateHydrationGeneration: UInt = 0
    @ObservationIgnored var isApplyingFeedbackHydration = false
    @ObservationIgnored private(set) var persistedStateHydrationTask: Task<Void, Never>?
    static let feedbackThresholds: [TimeInterval] = [3600, 7 * 86400, 30 * 86400]

    // MARK: - Derived Account Properties
    var factionData: FactionData? { faction.basic }

    var isInFaction: Bool {
        if let keyInfo = requester.keyInfo {
            return keyInfo.user.factionId != nil
        }
        return factionData != nil
    }

    var liveChain: Chain? { faction.liveChain }

    var serverNow: Date { player.serverClock.serverNow(time.now) }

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
         notifier: Notifying = SilentNotifier(),
         hydratePersistedStateSynchronously: Bool = false,
         startupHydrationDecoder: (@Sendable (StartupHydrationSnapshot) async -> StartupHydrationPayload)? = nil,
         itemCatalogCacheURL: URL? = nil,
         pendingBackupStockAlertsStore: (any PendingBackupStockAlertsStoring)? = nil) {
        let resolvedDefaults = preferences?.defaults ?? defaults
        let resolvedPreferences = preferences ?? PreferencesStore(defaults: resolvedDefaults)
        let resolvedConnectivity = connectivity ?? NetworkMonitor.shared
        let resolvedAccountSession = accountSession
            ?? AccountSessionStore(
                defaults: resolvedDefaults,
                credentialStore: InMemoryAPIKeyStore(),
                hydrateSynchronously: true
            )
        let factionStore = FactionStore()
        let watchlistService = MarketWatchService(defaults: resolvedDefaults)
        let forumWatchService = ForumWatchService(defaults: resolvedDefaults)
        let stakeoutService = StakeoutService(defaults: resolvedDefaults)
        let tornRequester = TornRequester(session: session, time: time, account: resolvedAccountSession,
                                          budget: pollingCoordinator, defaults: resolvedDefaults)
        let referenceCatalogStore = ReferenceCatalogStore(
            defaults: resolvedDefaults,
            time: time,
            requester: tornRequester,
            accountSession: resolvedAccountSession,
            itemCatalogCacheURL: itemCatalogCacheURL
        )
        let pollingStore = PollingSessionCoordinator(
            defaults: resolvedDefaults,
            time: time,
            connectivity: resolvedConnectivity,
            accountSession: resolvedAccountSession,
            requester: tornRequester,
            watchlist: watchlistService,
            forumWatch: forumWatchService,
            stakeouts: stakeoutService
        )
        let notificationStore = NotificationSettingsStore(
            defaults: resolvedDefaults,
            notifier: notifier,
            time: time,
            refreshInterval: TimeInterval(pollingStore.refreshInterval),
            loadPersistedState: hydratePersistedStateSynchronously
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
        let companionStore = CompanionStore(
            defaults: resolvedDefaults,
            environment: companionEnvironment,
            pendingBackupStore: pendingBackupStockAlertsStore ?? InMemoryPendingBackupStockAlertsStore()
        )

        resolvedAccountSession.onCredentialsHydrated = { [weak tornRequester, weak companionStore, weak notificationStore] in
            tornRequester?.restoreCachedKeyInfo()
            companionStore?.reloadStockPriceAlerts()
            notificationStore?.deliverSuppressedDigestIfNeeded()
        }

        self.preferences = resolvedPreferences
        self.companion = companionStore
        self.foreignStocks = ForeignStockStore(
            session: session,
            preferences: resolvedPreferences,
            time: time,
            loadPersistedState: hydratePersistedStateSynchronously
        )
        self.npcLoot = NPCLootStore(
            session: session,
            preferences: resolvedPreferences,
            time: time
        )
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
        self.stakeouts = stakeoutService
        self.requester = tornRequester
        self.accountResettableStores = [
            factionStore,
            companionStore,
            notificationStore,
            forumWatchService,
            tornRequester,
            pollingStore,
            resolvedAccountSession,
            liveNextActionStore,
        ]
        if hydratePersistedStateSynchronously {
            self.quickLinks = QuickLinks.load(from: resolvedDefaults)
        }

        companionEnvironment.hasActiveOrganizedCrimeProvider = { [weak self] in
            self?.player.organizedCrime != nil
        }
        companionStore.onCompanyDataUpdated = { [weak self] in
            self?.syncCompanyPreResetAlertSchedule()
        }
        companionStore.onCompanyEnabledChanged = { [weak self] in
            self?.syncCompanyPreResetAlertSchedule()
        }
        companionStore.onCalendarEntriesUpdated = { [weak self] in
            guard let self else { return }
            self.syncScheduledCalendarNotifications()
            self.scheduleLiveTimerUpdate()
            self.publishWidgets()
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
        liveNextActionStore.npcLootVersionProvider = { [weak self] in
            guard let self, self.npcLoot.isEnabled else { return 0 }
            return self.npcLoot.snapshotVersion
        }
        liveNextActionStore.npcLootNextActionProvider = { [weak self] nowUnix in
            guard let self, self.npcLoot.isEnabled else { return nil }
            return self.npcLoot.snapshot?.soonestNextAction(at: nowUnix)
        }
        liveNextActionStore.calendarVersionProvider = { [weak self] in
            self?.companion.calendarVersion ?? 0
        }
        liveNextActionStore.calendarEntriesProvider = { [weak self] in
            self?.companion.calendarEntries ?? []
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
        notificationStore.onRankedWarAlertPreferencesChanged = { [weak self] in
            self?.syncScheduledRankedWarNotifications()
        }
        notificationStore.onForeignStockAlertPreferencesChanged = { [weak self] in
            self?.syncForeignStockPolling()
        }
        notificationStore.onNPCLootAlertPreferencesChanged = { [weak self] in
            guard let self else { return }
            self.syncScheduledNPCLootNotifications()
            self.syncNPCLootPolling()
            if self.isNPCLootBackgroundPollingEligible, self.npcLoot.snapshot == nil {
                self.refreshNPCLootInBackground()
            }
        }
        notificationStore.onPropertyRentAlertPreferencesChanged = { [weak self] in
            guard let self else { return }
            self.scheduleLiveTimerUpdate()
            self.publishWidgets()
        }
        notificationStore.onCooldownReleaseAlertPreferencesChanged = { [weak self] in
            self?.syncScheduledCooldownAndReleaseNotifications()
        }
        notificationStore.onCalendarAlertPreferencesChanged = { [weak self] in
            self?.syncScheduledCalendarNotifications()
        }
        notificationStore.externalAlertTypeEnabledProvider = { [weak self] type in
            guard let self else { return true }
            switch type {
            case .ocOpportunity:
                return self.companion.alerts.contains(.recruiting)
            case .stockBonus:
                return self.companion.alerts.contains(.stocks)
            case .tradeChanged:
                return self.companion.alerts.contains(.trades)
            case .stockPriceAlert:
                return self.companion.hasConfiguredStockPriceTargets
            case .priceAlert:
                return self.watchlist.items.contains { $0.priceThreshold != nil }
            case .forumNewPosts:
                return self.forumWatch.threads.contains { $0.notificationsEnabled }
            case .factionNewThread:
                return self.forumWatch.activeCategoryID != nil
            default:
                return true
            }
        }
        notificationStore.isSuppressedDigestDeliveryDeferredProvider = { [weak self] in
            guard let self else { return false }
            return self.isHydratingPersistedState || self.accountSession.isHydratingCredentials
        }
        notificationStore.onCompanyAlertPreferencesChanged = { [weak self] in
            self?.syncCompanyPreResetAlertSchedule()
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
        pollingStore.onRefreshStakeouts = { [weak self] in
            self?.refreshStakeouts()
        }
        pollingStore.onSyncForeignStockPolling = { [weak self] in
            self?.syncForeignStockPolling()
        }
        pollingStore.onStopForeignStockPolling = { [weak self] cancelInFlight in
            self?.stopForeignStockPolling(cancelInFlight: cancelInFlight)
        }
        pollingStore.onSyncNPCLootPolling = { [weak self] in
            self?.syncNPCLootPolling()
        }
        pollingStore.onStopNPCLootPolling = { [weak self] cancelInFlight in
            self?.stopNPCLootPolling(cancelInFlight: cancelInFlight)
        }

        if hydratePersistedStateSynchronously {
            watchlist.load()
            forumWatch.load()
            stakeouts.load()
            loadFeedbackState()
            referenceCatalog.loadStocksMetadataFromCache()
        } else {
            startPersistedStateHydration(decoder: startupHydrationDecoder)
        }
        referenceCatalog.loadItemCatalogFromCache()

        resolvedPreferences.onMenuBarActiveChainChanged = { [weak self] _ in
            self?.manageLiveTimer()
        }
        resolvedPreferences.onMenuBarNextEventChanged = { [weak self] _ in
            self?.manageLiveTimer()
        }
        resolvedPreferences.onHiddenNextActionCategoriesChanged = { [weak self] _ in
            guard let self else { return }
            self.liveNextAction.handleHiddenNextActionCategoriesChanged()
            self.publishWidgets()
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
        npcLoot.onEnabledChanged = { [weak self] in
            guard let self else { return }
            self.syncScheduledNPCLootNotifications()
            self.syncNPCLootPolling()
            self.scheduleLiveTimerUpdate()
            self.publishWidgets()
            if self.isNPCLootBackgroundPollingEligible, self.npcLoot.snapshot == nil {
                self.refreshNPCLootInBackground()
            }
        }
        npcLoot.onSnapshotUpdated = { [weak self] _ in
            guard let self else { return }
            self.syncScheduledNPCLootNotifications()
            self.scheduleLiveTimerUpdate()
            self.publishWidgets()
        }
        forumWatch.onConfigChanged = { [weak self] in
            guard let self, self.forumTimer.isRunning,
                  self.forumTimer.interval != Double(self.forumWatch.config.pollingIntervalSeconds) else { return }
            self.installForumTimer()
        }
        stakeouts.onConfigChanged = { [weak self] in self?.syncStakeoutPolling() }
        stakeouts.onTargetsChanged = { [weak self] in self?.syncStakeoutPolling() }
    }

    // MARK: - Startup Hydration

    private func startPersistedStateHydration(
        decoder: (@Sendable (StartupHydrationSnapshot) async -> StartupHydrationPayload)?
    ) {
        let snapshot = StartupHydrationSnapshot(defaults: defaults)
        if snapshot.appFeedbackStateData == nil {
            isApplyingFeedbackHydration = true
            feedbackState = AppFeedbackState(
                firstLaunchDate: time.now,
                hasResponded: false,
                dismissCount: 0,
                lastDismissedDate: nil
            )
            isApplyingFeedbackHydration = false
        }

        guard snapshot.hasAnyData else {
            isHydratingPersistedState = false
            return
        }

        let expectedWatchlistGeneration = watchlist.hydrationGeneration
        let expectedForumThreadsGeneration = forumWatch.threadsHydrationGeneration
        let expectedForumConfigGeneration = forumWatch.configHydrationGeneration
        let expectedStakeoutTargetsGeneration = stakeouts.targetsHydrationGeneration
        let expectedStakeoutConfigGeneration = stakeouts.configHydrationGeneration
        let expectedFeedbackGeneration = feedbackStateHydrationGeneration
        let expectedStocksMetadataGeneration = referenceCatalog.stocksMetadataHydrationGeneration
        let expectedAlertPrefsGeneration = notifications.alertPreferencesHydrationGeneration
        let expectedNotificationRulesGeneration = notifications.notificationRulesHydrationGeneration
        let expectedTravelSettingsGeneration = notifications.travelSettingsHydrationGeneration
        let expectedForeignWatchRulesGeneration = foreignStocks.watchRulesHydrationGeneration
        let expectedQuickLinksGeneration = quickLinksHydrationGeneration

        let decode = decoder ?? { await StartupHydrationCoordinator.decodeOffMainActor($0) }
        isHydratingPersistedState = true

        persistedStateHydrationTask = Task { @MainActor [weak self] in
            let payload = await decode(snapshot)
            guard let self else { return }
            guard !Task.isCancelled else {
                self.isHydratingPersistedState = false
                self.persistedStateHydrationTask = nil
                return
            }

            self.watchlist.applyHydratedWatchlist(
                payload.watchlist,
                expectedGeneration: expectedWatchlistGeneration
            )
            self.forumWatch.applyHydratedThreads(
                payload.forumWatchedThreads,
                expectedGeneration: expectedForumThreadsGeneration
            )
            self.forumWatch.applyHydratedConfig(
                payload.forumWatchConfig,
                expectedGeneration: expectedForumConfigGeneration
            )
            self.stakeouts.applyHydratedTargets(
                payload.stakeoutTargets,
                expectedGeneration: expectedStakeoutTargetsGeneration
            )
            self.stakeouts.applyHydratedConfig(
                payload.stakeoutConfig,
                expectedGeneration: expectedStakeoutConfigGeneration
            )
            self.applyHydratedFeedbackState(
                payload.appFeedbackState,
                expectedGeneration: expectedFeedbackGeneration
            )
            self.referenceCatalog.applyHydratedStocksMetadata(
                payload.stocksMetadataCache,
                expectedGeneration: expectedStocksMetadataGeneration
            )
            self.notifications.applyHydratedNotificationRules(
                payload.notificationRules,
                expectedGeneration: expectedNotificationRulesGeneration
            )
            self.notifications.applyHydratedTravelNotificationSettings(
                payload.travelNotificationSettings,
                expectedGeneration: expectedTravelSettingsGeneration
            )
            self.notifications.applyHydratedAlertPreferences(
                payload.alertPreferences,
                expectedGeneration: expectedAlertPrefsGeneration
            )
            self.foreignStocks.applyHydratedWatchRules(
                payload.foreignStockWatchRules,
                expectedGeneration: expectedForeignWatchRulesGeneration
            )
            self.applyHydratedQuickLinks(
                payload.quickLinks,
                expectedGeneration: expectedQuickLinksGeneration
            )
            self.isHydratingPersistedState = false
            self.persistedStateHydrationTask = nil
            self.notifications.deliverSuppressedDigestIfNeeded()
        }
    }

    private func applyHydratedQuickLinks(
        _ result: PersistedValueDecodeResult<[KeyboardShortcut]>,
        expectedGeneration: UInt
    ) {
        guard quickLinksHydrationGeneration == expectedGeneration else { return }
        guard case .decoded(let saved) = result else { return }
        isApplyingQuickLinksHydration = true
        defer { isApplyingQuickLinksHydration = false }
        quickLinks = saved
    }

    /// Hydrates Keychain credentials off `@MainActor` after scene creation and automatically
    /// starts background services once credentials resolve.
    func hydrateCredentialsIfNeeded() async {
        let wasHydrated = accountSession.hasHydratedCredentials
        await accountSession.hydrateCredentials()
        guard !wasHydrated else { return }
        startBackgroundServices()
    }

    /// Waits for both startup JSON hydration and credential hydration to finish.
    func waitForHydration() async {
        await persistedStateHydrationTask?.value
        if accountSession.isHydratingCredentials {
            await accountSession.hydrateCredentials()
        }
    }

    /// Starts background polling timers and one-time launch tasks (notification permission
    /// and update check) at app launch without waiting for `ContentView` to mount.
    /// Safe to call repeatedly across view appearances.
    func startBackgroundServices() {
        guard !accountSession.isHydratingCredentials else { return }
        guard !apiKey.isEmpty else {
            isDeferringSentryPromptForOnboarding = true
            clearWidgets()
            return
        }
        startPolling()
        startForumPolling()
        startStakeoutPolling()
        guard !hasStartedLaunchServices else { return }
        hasStartedLaunchServices = true
        backgroundServicesTask = Task { [weak self] in
            guard let self else { return }
            await self.notifier.requestPermission()
            guard !Task.isCancelled else { return }
            self.checkForAppUpdates()
        }
    }

    /// Removes data that belongs to the previously authenticated Torn account. Local
    /// preferences (watchlist, watched threads, appearance) intentionally remain.
    func resetAccountScopedState() {
        cancelCompanyPreResetAlertSchedule()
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

    struct QuickLinksBackupState {
        let quickLinks: [KeyboardShortcut]
        let rawEntry: UserDefaultsBackupEntry
    }

    func captureQuickLinksBackupState() -> QuickLinksBackupState {
        QuickLinksBackupState(
            quickLinks: quickLinks,
            rawEntry: defaults.captureBackupEntry(forKey: QuickLinks.storageKey)
        )
    }

    @discardableResult
    func applyPreEncodedQuickLinks(_ shortcuts: [KeyboardShortcut], encodedData: Data) -> Bool {
        quickLinks = shortcuts
        defaults.set(encodedData, forKey: QuickLinks.storageKey)
        return UserDefaults.backupValuesEqual(defaults.object(forKey: QuickLinks.storageKey), encodedData)
    }

    @discardableResult
    func restoreQuickLinksBackupState(_ state: QuickLinksBackupState) -> Bool {
        isApplyingQuickLinksHydration = true
        quickLinks = state.quickLinks
        isApplyingQuickLinksHydration = false
        return defaults.restoreBackupEntry(state.rawEntry)
    }

    func restoreQuickLinks(_ shortcuts: [KeyboardShortcut]) {
        quickLinks = shortcuts
        QuickLinks.save(quickLinks, to: defaults)
    }
}
