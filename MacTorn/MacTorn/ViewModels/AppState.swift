import Foundation
import Observation
import WidgetKit
import os.log

/// Runs an async operation over a snapshot of inputs without ever having more than
/// `limit` child tasks in flight. Cancellation prevents queued inputs from starting and
/// is also propagated to the currently-running children.
enum BoundedTaskQueue {
    static func run<Element: Sendable>(
        _ elements: [Element],
        limit: Int,
        operation: @escaping @Sendable (Element) async -> Void
    ) async {
        precondition(limit > 0)
        guard !elements.isEmpty, !Task.isCancelled else { return }

        await withTaskGroup(of: Void.self) { group in
            var iterator = elements.makeIterator()

            for _ in 0..<min(limit, elements.count) {
                guard !Task.isCancelled, let element = iterator.next() else { break }
                group.addTask {
                    guard !Task.isCancelled else { return }
                    await operation(element)
                }
            }

            while await group.next() != nil {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    break
                }
                guard let element = iterator.next() else { continue }
                group.addTask {
                    guard !Task.isCancelled else { return }
                    await operation(element)
                }
            }
        }
    }
}

@MainActor
@Observable
class AppState {
    private static let appLogger = Logger(subsystem: TornConstants.logSubsystem, category: "AppState")
    var logger: Logger { Self.appLogger }
    let companion: CompanionStore
    let foreignStocks: ForeignStockStore
    /// Torn data for the signed-in account. Replaced wholesale on an account change.
    var player = PlayerState()

    // MARK: - Persisted
    var apiKey: String {
        get { accountSession.apiKey }
        set {
            guard accountSession.updateAPIKey(newValue) else { return }
            resetAccountScopedState()
            // Dedup latches are per-account facts (this chain already alerted, this OC was announced, this
            // bounty was reported), so switching accounts must forget them. Done here rather than in
            // `resetAccountScopedState()` on purpose: that method also runs on a transient permanent-key
            // error, where clearing the latches would re-fire alerts the user has already seen.
            notificationCoordinator.reset()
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

    // MARK: - Key validation
    /// Onboarding "Test Connection" state. Drives the SettingsView result panel.
    var keyValidation: KeyValidationState = .idle {
        didSet {
            // Editing Settings invalidates an in-flight test as well as its displayed result.
            if keyValidation == .idle { keyValidationGeneration &+= 1 }
        }
    }
    @ObservationIgnored var keyValidationGeneration: UInt = 0

    // A stored property with a `didSet` write-through to UserDefaults (not `@AppStorage`), so
    // `@Observable` change tracking sees it. The initial value is loaded in `init()`.
    var refreshInterval: Int = 30 {
        didSet {
            guard refreshInterval != oldValue else { return }
            guard Self.refreshIntervals.contains(refreshInterval) else {
                refreshInterval = 30
                return
            }
            defaults.set(refreshInterval, forKey: "refreshInterval")
            // The notification dedup measures "how stale is the previous observation" in
            // multiples of the poll cadence, so it has to hear about a cadence change.
            notificationCoordinator.refreshInterval = TimeInterval(refreshInterval)
            // A running timer keeps the cadence it was installed with and `startPolling` returns early while
            // one runs, so the change has to reinstall it.
            if pollTimer.isRunning { installPollingTimer() }
        }
    }

    // MARK: - Observable State
    var widgetStore: WidgetSnapshotStore?
    @ObservationIgnored var widgetPublicationTask: Task<Void, Never>?
    @ObservationIgnored var reloadWidgetTimelines: () -> Void = { WidgetCenter.shared.reloadAllTimelines() }
    var errorMsg: String?
    var isLoading: Bool = false
    var notificationRules: [NotificationRule] = []
    var travelNotificationSettings: [TravelNotificationSetting] = []
    var quickLinks: [KeyboardShortcut] = KeyboardShortcut.defaults
    var alertPreferences: AlertPreferences = AlertPreferences() {
        didSet {
            guard alertPreferences != oldValue else { return }
            if alertPreferences.chainThresholds != oldValue.chainThresholds {
                cachedEnabledChainThresholds = alertPreferences.enabledChainThresholds
            }
            saveAlertPreferences()
            if alertPreferences.masterEnabled != oldValue.masterEnabled
                || alertPreferences.sound != oldValue.sound {
                syncScheduledTravelNotifications()
            }
            if (alertPreferences.masterEnabled != oldValue.masterEnabled
                || alertPreferences.chainExpiringEnabled != oldValue.chainExpiringEnabled
                || alertPreferences.chainThresholds != oldValue.chainThresholds),
               liveChain?.isActive == true || liveTimer.isRunning {
                manageLiveTimer()
            }
            if alertPreferences.masterEnabled != oldValue.masterEnabled
                || alertPreferences.foreignStockRestockEnabled != oldValue.foreignStockRestockEnabled {
                syncForeignStockPolling()
            }
        }
    }
    /// Pre-sorted enabled chain alert thresholds cached in memory so `tick()` and
    /// `checkChainNotification` never re-filter or re-sort `alertPreferences.chainThresholds`.
    @ObservationIgnored var cachedEnabledChainThresholds: [ChainAlertSetting] = AlertPreferences().enabledChainThresholds

    // MARK: - New Data Sources
    // Row-based, display-only data pulled on a slow cadence (see fetchActivityData). Kept off `data`
    // so the fast poll, which does not request events/messages, never clobbers it.
    var factionData: FactionData? {
        faction.basic
    }

    /// The live chain, sourced from the **faction** endpoint, the only place Torn returns it: the v1
    /// `user` endpoint has no `chain` selection, so `data?.chain` is never populated in production.
    ///
    /// Both `Chain.timeout` and `FactionChain.timeout` are absolute Unix timestamps, so the mapping is a
    /// straight field copy.
    var liveChain: Chain? {
        guard let chain = faction.basic?.chain else { return nil }
        return Chain(current: chain.current,
                     maximum: chain.max,
                     timeout: chain.timeout,
                     cooldown: chain.cooldown)
    }
    var stocksMetadata: [Int: StockMetadata] = [:]
    /// Torn's global item catalogue, id → name. Empty until the first successful fetch or
    /// background cache hydration; everything that reads it degrades to `Item #id` rather
    /// than waiting on it.
    var itemCatalog: [Int: String] = [:] {
        didSet {
            guard itemCatalog != oldValue else { return }
            itemSearchIndex = []
            itemSearchIndexDirty = !itemCatalog.isEmpty
        }
    }
    /// Cached item catalog market prices and types, built off `@MainActor` during
    /// cache hydration and `/v2/torn/items` fetches so views never decode or scan the
    /// catalog synchronously on render.
    var itemCatalogLookups: ItemCatalogLookups = .empty {
        didSet {
            guard itemCatalogLookups != oldValue else { return }
            itemCatalogLookupsVersion &+= 1
        }
    }
    /// Monotonic version bumped whenever `itemCatalogLookups` changes, enabling O(1)
    /// change detection in views without comparing large dictionaries on `@MainActor`.
    private(set) var itemCatalogLookupsVersion: UInt = 0
    /// Pre-sorted lowercased mirror of `itemCatalog`, used by `searchItems`. Prebuilt off
    /// `@MainActor` during background cache hydration and catalog fetches, or rebuilt lazily
    /// on the first query after a direct `itemCatalog` assignment.
    @ObservationIgnored var itemSearchIndex: [ItemSearchIndexEntry] = []
    /// Tracks whether `itemSearchIndex` needs to be rebuilt on the next `searchItems` call.
    @ObservationIgnored var itemSearchIndexDirty = false

    // MARK: - Update State
    var updateAvailable: GitHubRelease?

    // MARK: - Feedback State
    var feedbackState: AppFeedbackState?
    var showFeedbackPrompt: Bool = false
    static let feedbackThresholds: [TimeInterval] = [3600, 7 * 86400, 30 * 86400]

    // MARK: - Fetch Time (for live countdown calculations)


    /// "Now" on Torn's clock. The only `now` any countdown should compare against.
    var serverNow: Date { player.serverClock.serverNow(time.now) }

    /// The instant of the last successful fetch, expressed on Torn's clock. Pair it with
    /// `serverNow` whenever a duration is relative to the response (`travel.time_left`,
    /// `bar.fulltime`) so the elapsed time is a same-clock subtraction.
    var serverFetchTime: Date { player.serverClock.serverNow(player.lastFetchTime) }


    // MARK: - Next Action
    /// Whether the menu bar shows the soonest Next Action event when no higher-priority
    /// timer is active. Cached in memory so `tick()` performs zero `UserDefaults` reads;
    /// seeded from `defaults` in `init()` and kept in sync on preference mutations.
    var menuBarNextEventEnabled: Bool = false {
        didSet {
            guard menuBarNextEventEnabled != oldValue else { return }
            defaults.set(menuBarNextEventEnabled, forKey: StoredPreference.menuBarNextEvent)
            manageLiveTimer()
        }
    }
    /// Categories the user has hidden from the Next Action timeline. Persisted.
    var hiddenNextActionCategories: Set<NextActionCategory> = [] {
        didSet {
            guard hiddenNextActionCategories != oldValue else { return }
            hiddenNextActionCategoriesVersion &+= 1
            saveHiddenNextActionCategories()
            if menuBarNextEventEnabled || liveTimer.isRunning {
                manageLiveTimer()
            }
        }
    }
    @ObservationIgnored var hiddenNextActionCategoriesVersion: UInt = 0
    /// Sorted future Next Action deadlines cached across ticks and rebuilt only when
    /// player/faction schedule inputs or `hiddenNextActionCategories` change.
    @ObservationIgnored var cachedFutureNextEvents: [CachedNextEventDeadline] = []
    @ObservationIgnored var nextActionScheduleCacheKey: NextActionScheduleCacheKey?
    /// Number of times `cachedFutureNextEvents` has been rebuilt (`internal` for `@testable` assertions).
    @ObservationIgnored var nextActionScheduleBuildCount: Int = 0

    // MARK: - Live Travel Countdown
    @ObservationIgnored let liveTimer = RepeatingTimer()

    // MARK: - Managers
    @ObservationIgnored let updateManager: UpdateManager
    /// Handle for the in-flight (if any) update-check `Task` started by `checkForAppUpdates()`.
    /// Cancelled alongside polling teardown so an in-flight GitHub request doesn't outlive the `AppState`
    /// that started it.
    @ObservationIgnored var updateCheckTask: Task<Void, Never>?

    // MARK: - Networking
    @ObservationIgnored let requester: TornRequester
    @ObservationIgnored let notifier: Notifying
    @ObservationIgnored let connectivity: NetworkConnectivity
    @ObservationIgnored let accountSession: AccountSessionStore
    @ObservationIgnored let userSnapshotService: UserSnapshotServicing
    @ObservationIgnored let faction: FactionStore
    @ObservationIgnored let watchlist: MarketWatchService
    @ObservationIgnored let forumWatch: ForumWatchService
    @ObservationIgnored let stakeouts: StakeoutService

    // MARK: - Timer
    @ObservationIgnored let pollTimer = RepeatingTimer()
    @ObservationIgnored let forumTimer = RepeatingTimer()
    /// Runs only while polling does and at least one watchlist item has a threshold.
    @ObservationIgnored let priceAlertTimer = RepeatingTimer()
    /// Runs only while polling does, live foreign stocks are enabled, and at least one watch rule is enabled.
    @ObservationIgnored let foreignStockTimer = RepeatingTimer()
    /// Runs only while authenticated, unpaused, and at least one player is staked out.
    @ObservationIgnored let stakeoutTimer = RepeatingTimer()
    @ObservationIgnored var lastForumFetchAt: Date?
    @ObservationIgnored var lastStakeoutFetchAt: Date?
    /// Monotonic epoch bumped whenever stakeout polling stops (pause, empty list, key halt,
    /// key clear, or account switch) so in-flight checks cannot publish after stopping.
    @ObservationIgnored var stakeoutStopGeneration: UInt = 0
    /// Per-target monotonic generation bumped on every started check or target removal so an
    /// older add-triggered or batch response resolving late cannot regress a newer observation.
    @ObservationIgnored var stakeoutTargetGenerations: [Int: UInt] = [:]
    /// In-flight single-target fetches (from add or undo-restore), cancelled alongside
    /// `.stakeouts` when polling stops, a full batch refresh starts, or the target is removed.
    @ObservationIgnored var stakeoutSingleTargetTasks: [Int: Task<Void, Never>] = [:]

    /// Monotonic identity for accepted user snapshot polls. Deferred cleanup from an
    /// older, cancelled poll must never mutate the loading state owned by a newer one.
    @ObservationIgnored var pollSequence: UInt = 0

    /// Manual refresh debounce is account-generation scoped: saving a different API
    /// key must be able to fetch immediately even if the previous account just did.
    @ObservationIgnored var lastManualRefreshAt: Date?
    @ObservationIgnored var lastManualRefreshGeneration: UInt?
    static let manualRefreshMinInterval: TimeInterval = 3

    @ObservationIgnored var stocksBackoff = RetryBackoff()
    @ObservationIgnored var itemCatalogBackoff = RetryBackoff()
    /// In-memory staleness anchor, seeded from `UserDefaults` once at launch and refreshed on every
    /// successful fetch, so `itemCatalogIsStale` reads only these fields instead of decoding the cached
    /// blob on every poll.
    @ObservationIgnored var itemCatalogFetchedAt: Date?
    ///
    /// True once an *expanded* (`[Int: CachedCatalogItem]`) cache was decoded. A legacy name-only cache
    /// leaves this false so the catalogue is refreshed into the expanded shape.
    @ObservationIgnored var itemCatalogCacheExpanded = false
    /// In-memory shop list derived lazily from the expanded item catalogue cache, avoiding
    /// eager sorting at launch or repeated full-catalogue JSON decodes from `UserDefaults`.
    @ObservationIgnored var cachedShopCatalog: [ShopItem]?
    /// In-memory decoded expanded catalogue kept for lazy `[ShopItem]` construction without
    /// re-decoding `UserDefaults` when the optional shops module is opened.
    @ObservationIgnored var cachedExpandedCatalog: [Int: CachedCatalogItem]?
    /// Monotonic generation bumped when cache hydration starts or a fresher network catalogue
    /// lands, preventing an older in-flight hydration from overwriting newer data.
    @ObservationIgnored var itemCatalogGeneration: UInt = 0
    /// In-flight background cache hydration task started by `loadItemCatalogFromCache()`.
    @ObservationIgnored var itemCatalogHydrationTask: Task<Void, Never>?
    /// True while a background cache hydration task is running.
    @ObservationIgnored var isHydratingItemCatalogCache = false
    /// Off-MainActor cache decode closure. Defaults to `Task.detached` running
    /// `AppState.decodeItemCatalogCache(from:)`; tests can override it to coordinate timing.
    @ObservationIgnored var itemCatalogCacheDecoder: @Sendable (Data) async -> DecodedItemCatalogCache? = { data in
        await Task.detached(priority: .utility) {
            AppState.decodeItemCatalogCache(from: data)
        }.value
    }

    /// Non-secret persistence store. Injected so tests get an isolated `UserDefaults` suite instead of
    /// the process-wide `.standard`, which under parallel testing races across test classes on shared
    /// keys (e.g. "watchlist"). Production always passes `.standard`.
    @ObservationIgnored let defaults: UserDefaults

    /// Persistent notification de-duplication. Built from the same injected `defaults`, so tests get
    /// isolated dedup state alongside isolated persistence.
    @ObservationIgnored let notificationCoordinator: NotificationCoordinator

    /// Shared clock (injected). Used for the daily-row-limit pause windows below.
    @ObservationIgnored let time: TimeSource

    /// In-flight background `/key/info` load (see `loadKeyInfoIfNeeded`). Held so a
    /// burst of poll ticks cannot start several at once.
    @ObservationIgnored var keyInfoTask: Task<Void, Never>?

    /// The first poll of a session, ordered behind the key-capabilities load. Held so an
    /// account change can cancel a fetch that is still waiting on `/key/info`.
    @ObservationIgnored var firstFetchTask: Task<Void, Never>?

    /// Monotonic id for first-fetch attempts, so a superseded one cannot clear the window
    /// a newer one opened.
    @ObservationIgnored var firstFetchGeneration: UInt = 0

    /// True while the first poll of a session is waiting on `/key/info`.
    ///
    /// Holds back the timer and manual refresh for that window, so neither can issue the
    /// un-narrowed request the wait exists to prevent.
    @ObservationIgnored var awaitingFirstKeyInfo = false

    /// How long a `/key/info` answer is trusted before it is read again.
    ///
    /// The gate refuses requests on the strength of this snapshot, so a stale one is not
    /// merely out of date: it keeps a working endpoint switched off. An hour is short
    /// enough that joining a faction or widening a key recovers within a sitting, and long
    /// enough that the extra call is invisible against the poll cadence.
    static let keyInfoMaxAge: TimeInterval = 3_600

    /// Scheduled resume after a recoverable key error (federal jail, key cooldown, IP
    /// block). Held so a newer error, or an account change, can cancel the old wake-up.
    @ObservationIgnored var keyResumeTask: Task<Void, Never>?

    /// Default chain timeout threshold (seconds remaining) used when callers omit an explicit step.
    static let chainWarningThreshold = 60

    /// In-memory mirror of each chain threshold's last danger state (`thresholdSeconds -> inDanger`).
    /// Gates per-second `tick()` checks so steady-state ticks perform zero `UserDefaults` writes and
    /// only touch `notificationCoordinator` when a threshold transitions or during `fetchFactionData()`.
    @ObservationIgnored var chainThresholdDangerState: [Int: Bool] = [:]

    init(session: NetworkSession = URLSession.shared,
         connectivity: NetworkConnectivity? = nil,
         defaults: UserDefaults = .standard,
         time: TimeSource = SystemTimeSource(),
         pollingCoordinator: PollingCoordinator? = nil,
         accountSession: AccountSessionStore? = nil,
         userSnapshotService: UserSnapshotServicing? = nil,
         notifier: Notifying = SilentNotifier()) {
        self.companion = CompanionStore(defaults: defaults, notifier: notifier)
        self.foreignStocks = ForeignStockStore(session: session, defaults: defaults, time: time)
        self.notifier = notifier
        self.updateManager = UpdateManager(session: session)
        self.connectivity = connectivity ?? NetworkMonitor.shared
        self.defaults = defaults
        self.time = time
        self.accountSession = accountSession
            ?? AccountSessionStore(defaults: defaults, credentialStore: InMemoryAPIKeyStore())
        self.userSnapshotService = userSnapshotService ?? UserSnapshotService(session: session)
        self.faction = FactionStore()
        self.watchlist = MarketWatchService(defaults: defaults)
        self.forumWatch = ForumWatchService(defaults: defaults)
        self.stakeouts = StakeoutService(defaults: defaults)
        self.notificationCoordinator = NotificationCoordinator(defaults: defaults, time: time)
        self.requester = TornRequester(session: session, time: time, account: self.accountSession,
                                       budget: pollingCoordinator)

        // Seeded by hand from UserDefaults; `didSet` does not fire during `init`, so these assignments do
        // not write back.
        if let stored = defaults.object(forKey: "refreshInterval") as? Int,
           Self.refreshIntervals.contains(stored) {
            self.refreshInterval = stored
        }
        // didSet does not fire on init, so the dedup staleness window is seeded by hand
        // here and kept in step by the didSet from then on.
        self.notificationCoordinator.refreshInterval = TimeInterval(self.refreshInterval)

        // didSet does not fire on init, so alert preferences and cached flags are seeded directly here.
        if let storedAlerts = defaults.decoded(AlertPreferences.self, forKey: Self.alertPreferencesKey) {
            self.alertPreferences = storedAlerts
        }
        self.cachedEnabledChainThresholds = self.alertPreferences.enabledChainThresholds
        self.menuBarNextEventEnabled = defaults.bool(forKey: StoredPreference.menuBarNextEvent)
        self.quickLinks = QuickLinks.load(from: defaults)

        loadNotificationRules()
        loadTravelNotificationSettings()
        watchlist.load()
        forumWatch.load()
        stakeouts.load()
        loadFeedbackState()
        loadStocksMetadataFromCache()
        loadItemCatalogFromCache()
        loadHiddenNextActionCategories()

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
        stakeouts.onConfigChanged = { [weak self] oldConfig, newConfig in
            self?.handleStakeoutConfigChanged(from: oldConfig, to: newConfig)
        }
        stakeouts.onTargetRemoved = { [weak self] playerID in
            self?.cancelStakeoutFetch(for: playerID)
        }
        stakeouts.onTargetsChanged = { [weak self] in self?.syncStakeoutPolling() }
    }

    /// The main poll cadences Settings offers, fastest first.
    static let refreshIntervals = [15, 30, 60, 120]

    /// Removes data that belongs to the previously authenticated Torn account. Local
    /// preferences (watchlist, watched threads, appearance) intentionally remain.
    func resetAccountScopedState() {
        keyValidationGeneration &+= 1
        clearWidgets()
        player = PlayerState()
        errorMsg = nil
        isLoading = false
        faction.reset()
        companion.reset()
        // Landing alerts were scheduled for the old account's flight. Left pending, they
        // fire later for an account that is not travelling (or a key that no longer works).
        cancelLandingAlerts()
        // Bounty dedup is deliberately NOT cleared here, for the reason the apiKey setter documents: it is a
        // dedup latch, and a transient permanent-key error routes through this method. It lives in
        // `notificationCoordinator` (persisted), and the setter clears it via
        // `notificationCoordinator.reset()` on a real account change.
        requester.reset()
        keyInfoTask?.cancel()
        keyInfoTask = nil
        firstFetchTask?.cancel()
        firstFetchTask = nil
        awaitingFirstKeyInfo = false
        // The old account's timer must not keep polling under the new account's key. Cancelling it is also
        // what lets `startPolling` run again: its early-return guard reads `pollTimer.isRunning` and
        // `lastFetchTime`, which an account change would otherwise leave untouched.
        pollTimer.stop()
        stopPriceAlertPolling()
        stopForeignStockPolling(cancelInFlight: true)
        stopStakeoutPolling()
        accountSession.cancelAllTasks()
        keyResumeTask?.cancel()
        keyResumeTask = nil
        liveTimer.stop()
        chainThresholdDangerState.removeAll()
        cachedFutureNextEvents.removeAll()
        nextActionScheduleCacheKey = nil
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
