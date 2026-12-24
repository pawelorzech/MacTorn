import Foundation
import Observation

/// Manages the opt-in live foreign stock feed, persisted travel capacity, and 60-second
/// refresh cooldown. Strictly off by default so MacTorn sends zero third-party requests
/// until the user opts in via Settings › Modules.
@MainActor @Observable
final class ForeignStockStore {
    typealias FetchOrigin = CommunityFeedFetchOrigin

    static let minimumRefreshCooldown: TimeInterval = CommunityFeedRefreshController.defaultMinimumRefreshCooldown

    @ObservationIgnored private let service: ForeignStockService
    @ObservationIgnored private let preferences: PreferencesStore
    @ObservationIgnored private let time: TimeSource
    @ObservationIgnored private let refreshController: CommunityFeedRefreshController
    @ObservationIgnored private var watchRulesStorage = PersistedList<ForeignStockWatchRule>(
        key: StoredPreference.foreignStockWatchRules
    )
    @ObservationIgnored var onWatchStateChanged: (() -> Void)?
    @ObservationIgnored var onWatchRuleUpserted: ((ForeignStockWatchRule) -> Void)?
    @ObservationIgnored var onSnapshotUpdated: ((ForeignStockSnapshot) -> Void)?

    var isEnabled: Bool {
        preferences.liveForeignStocksEnabled
    }

    var travelCapacity: Int {
        get { preferences.travelItemCapacity }
        set { preferences.travelItemCapacity = newValue }
    }

    private(set) var watchRules: [ForeignStockWatchRule] = [] {
        didSet {
            if !isApplyingWatchRulesHydration {
                watchRulesHydrationGeneration &+= 1
            }
            rebuildWatchRuleIndexes()
            watchRulesVersion &+= 1
        }
    }
    @ObservationIgnored private(set) var watchRulesHydrationGeneration: UInt = 0
    @ObservationIgnored private var isApplyingWatchRulesHydration = false
    /// Monotonic version bumped whenever `watchRules` updates, enabling O(1) change detection.
    private(set) var watchRulesVersion: UInt = 0
    /// O(1) lookup index kept in sync with `watchRules`. Tracked by `@Observable` so inline
    /// row views refresh when watch rules change even when `watchedOnly` is false.
    private(set) var watchRulesByID: [String: ForeignStockWatchRule] = [:]
    /// Cached set of watched rule IDs kept in sync with `watchRules`.
    private(set) var watchedRuleIDs: Set<String> = []

    var hasActiveWatchRules: Bool {
        watchRules.contains(where: \.enabled)
    }

    private(set) var snapshot: ForeignStockSnapshot? {
        didSet {
            snapshotVersion &+= 1
        }
    }
    /// Monotonic version bumped whenever `snapshot` updates, enabling O(1) change detection.
    private(set) var snapshotVersion: UInt = 0
    private(set) var statusNotice: String?

    var fetchTask: Task<Void, Never>? { refreshController.fetchTask }
    var activeFetchOrigin: FetchOrigin? { refreshController.activeFetchOrigin }
    var isLoading: Bool { refreshController.isLoading }
    var lastAttemptAt: Date? { refreshController.lastAttemptAt }

    init(
        session: NetworkSession = URLSession.shared,
        preferences: PreferencesStore,
        time: TimeSource = SystemTimeSource(),
        providers: [ForeignStockProvider] = ForeignStockProvider.fallbackOrder,
        loadPersistedState: Bool = true
    ) {
        self.service = ForeignStockService(session: session, providers: providers)
        self.preferences = preferences
        self.time = time
        self.refreshController = CommunityFeedRefreshController(
            time: time,
            minimumRefreshCooldown: Self.minimumRefreshCooldown
        )
        if loadPersistedState {
            loadWatchRules()
        }
    }

    convenience init(
        session: NetworkSession = URLSession.shared,
        defaults: UserDefaults = .standard,
        time: TimeSource = SystemTimeSource(),
        providers: [ForeignStockProvider] = ForeignStockProvider.fallbackOrder,
        loadPersistedState: Bool = true
    ) {
        self.init(
            session: session,
            preferences: PreferencesStore(defaults: defaults),
            time: time,
            providers: providers,
            loadPersistedState: loadPersistedState
        )
    }

    // MARK: - Watch Rules

    func loadWatchRules() {
        guard let data = preferences.defaults.data(forKey: StoredPreference.foreignStockWatchRules) else {
            watchRulesStorage.userEdited()
            watchRules = []
            return
        }
        if let saved = ForeignStockWatchRule.decodeLossyList(from: data) {
            watchRulesStorage.userEdited()
            watchRules = saved
        } else {
            // Top-level JSON is not a valid array; let PersistedList lock and back it up.
            _ = watchRulesStorage.load(from: preferences.defaults)
            watchRules = []
        }
    }

    func applyHydratedWatchRules(
        _ result: PersistedListDecodeResult<ForeignStockWatchRule>,
        expectedGeneration: UInt
    ) {
        guard watchRulesHydrationGeneration == expectedGeneration else { return }
        let hadActive = hasActiveWatchRules
        isApplyingWatchRulesHydration = true
        defer { isApplyingWatchRulesHydration = false }
        if let saved = watchRulesStorage.applyDecoded(result, to: preferences.defaults) {
            watchRules = saved
        } else {
            watchRules = []
        }
        if hasActiveWatchRules != hadActive {
            onWatchStateChanged?()
        }
    }

    func saveWatchRules() {
        watchRulesStorage.save(watchRules, to: preferences.defaults)
    }

    struct BackupState {
        let watchRules: [ForeignStockWatchRule]
        let persistedList: PersistedList<ForeignStockWatchRule>.BackupState
    }

    func captureBackupState() -> BackupState {
        BackupState(
            watchRules: watchRules,
            persistedList: watchRulesStorage.captureBackupState(from: preferences.defaults)
        )
    }

    @discardableResult
    func applyPreEncodedWatchRules(_ newRules: [ForeignStockWatchRule], encodedData: Data) -> Bool {
        watchRules = newRules
        let saved = watchRulesStorage.writePreEncoded(encodedData, elements: newRules, to: preferences.defaults)
        onWatchStateChanged?()
        return saved
    }

    @discardableResult
    func restoreBackupState(_ state: BackupState) -> Bool {
        isApplyingWatchRulesHydration = true
        watchRules = state.watchRules
        isApplyingWatchRulesHydration = false
        let restored = watchRulesStorage.restoreBackupState(state.persistedList, to: preferences.defaults)
        onWatchStateChanged?()
        return restored
    }

    @discardableResult
    func replaceWatchRules(_ newRules: [ForeignStockWatchRule]) -> Bool {
        let deduplicated = ForeignStockWatchRule.deduplicated(newRules)
        guard let encoded = try? JSONEncoder().encode(deduplicated) else { return false }
        return applyPreEncodedWatchRules(deduplicated, encodedData: encoded)
    }

    func watchRule(id: String) -> ForeignStockWatchRule? {
        watchRulesByID[id]
    }

    private func rebuildWatchRuleIndexes() {
        var byID: [String: ForeignStockWatchRule] = [:]
        byID.reserveCapacity(watchRules.count)
        var ids = Set<String>()
        ids.reserveCapacity(watchRules.count)
        for rule in watchRules {
            let id = rule.id
            byID[id] = rule
            ids.insert(id)
        }
        watchRulesByID = byID
        watchedRuleIDs = ids
    }

    func watchRule(for entry: ForeignStockEntry) -> ForeignStockWatchRule? {
        watchRule(id: entry.id)
    }

    @discardableResult
    func addWatchRule(
        country: TornDestination,
        itemId: Int,
        itemName: String,
        minimumQuantity: Int = ForeignStockLimits.minWatchQuantity,
        enabled: Bool = true
    ) -> ForeignStockWatchRule {
        let rule = ForeignStockWatchRule(
            country: country,
            itemId: itemId,
            itemName: itemName,
            minimumQuantity: minimumQuantity,
            enabled: enabled
        )
        watchRulesStorage.userEdited()
        if let index = watchRules.firstIndex(where: { $0.id == rule.id }) {
            watchRules[index] = rule
        } else {
            watchRules.append(rule)
        }
        saveWatchRules()
        onWatchRuleUpserted?(rule)
        onWatchStateChanged?()
        return rule
    }

    @discardableResult
    func addWatchRule(
        for entry: ForeignStockEntry,
        minimumQuantity: Int = ForeignStockLimits.minWatchQuantity
    ) -> ForeignStockWatchRule {
        addWatchRule(
            country: entry.country,
            itemId: entry.itemId,
            itemName: entry.name,
            minimumQuantity: minimumQuantity,
            enabled: true
        )
    }

    func updateWatchRule(
        id: String,
        minimumQuantity: Int? = nil,
        enabled: Bool? = nil,
        itemName: String? = nil
    ) {
        guard let index = watchRules.firstIndex(where: { $0.id == id }) else { return }
        watchRulesStorage.userEdited()
        if let minimumQuantity {
            watchRules[index].minimumQuantity = ForeignStockLimits.clampedWatchQuantity(minimumQuantity)
        }
        if let enabled {
            watchRules[index].enabled = enabled
        }
        if let itemName {
            let trimmed = itemName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                watchRules[index].itemName = trimmed
            }
        }
        let updated = watchRules[index]
        saveWatchRules()
        onWatchRuleUpserted?(updated)
        onWatchStateChanged?()
    }

    func removeWatchRule(id: String) {
        guard let index = watchRules.firstIndex(where: { $0.id == id }) else { return }
        watchRulesStorage.userEdited()
        watchRules.remove(at: index)
        saveWatchRules()
        onWatchStateChanged?()
    }

    @discardableResult
    func restoreWatchRule(_ rule: ForeignStockWatchRule, at originalIndex: Int) -> Bool {
        guard watchRules.reinsert(rule, at: originalIndex) else { return false }
        watchRulesStorage.userEdited()
        saveWatchRules()
        onWatchRuleUpserted?(rule)
        onWatchStateChanged?()
        return true
    }

    /// Enables or disables live foreign stock fetching. Disabling immediately cancels any
    /// in-flight request and suppresses further third-party calls.
    func setEnabled(_ enabled: Bool) {
        guard preferences.liveForeignStocksEnabled != enabled else { return }
        preferences.liveForeignStocksEnabled = enabled
        if !enabled {
            cancel()
            statusNotice = nil
        }
        onWatchStateChanged?()
    }

    var canRefreshNow: Bool {
        refreshController.canRefreshNow
    }

    func secondsUntilNextRefresh(at now: Date? = nil) -> Int {
        refreshController.secondsUntilNextRefresh(at: now)
    }

    /// Refreshes live foreign stocks if enabled, connected, idle, and past the cooldown.
    func refreshIfDue(isConnected: Bool, origin: FetchOrigin = .foreground) async {
        guard isEnabled, isConnected, !isLoading, canRefreshNow else { return }
        await startAndAwaitFetch(origin: origin)
    }

    /// Triggered by the user's manual refresh button; respects the minimum cooldown.
    func refreshManually(isConnected: Bool) {
        guard isEnabled, !isLoading else { return }
        guard isConnected else {
            statusNotice = snapshot == nil
                ? "No internet connection. Reconnect to load live foreign stocks."
                : "No internet connection. Showing the last valid stock snapshot."
            return
        }
        guard canRefreshNow else { return }
        startFetchTask(origin: .foreground)
    }

    /// Cancels an in-flight fetch only if it was started by background restock polling,
    /// leaving panel-initiated initial loads and manual refreshes untouched.
    func cancelBackgroundPollingFetch() {
        refreshController.cancelBackgroundPollingFetch()
    }

    func cancel() {
        refreshController.cancel()
    }

    private func startAndAwaitFetch(origin: FetchOrigin) async {
        let task = startFetchTask(origin: origin)
        await task?.value
    }

    @discardableResult
    private func startFetchTask(origin: FetchOrigin) -> Task<Void, Never>? {
        let service = self.service
        let time = self.time
        return refreshController.startFetch(
            origin: origin,
            isEnabled: { [weak self] in self?.isEnabled ?? false },
            operation: {
                await service.fetchLatest(now: time.now)
            },
            onComplete: { [weak self] outcome, _ in
                guard let self else { return nil }
                var loadedSnapshot: ForeignStockSnapshot?
                switch outcome {
                case .loaded(let newSnapshot, let fallbackNotice):
                    self.snapshot = newSnapshot
                    self.statusNotice = fallbackNotice
                    loadedSnapshot = newSnapshot
                case .failed(let message):
                    if self.snapshot != nil {
                        self.statusNotice = "\(message) Showing the last valid snapshot."
                    } else {
                        self.statusNotice = message
                    }
                }
                guard let loadedSnapshot else { return nil }
                return { [weak self] in
                    self?.onSnapshotUpdated?(loadedSnapshot)
                }
            }
        )
    }
}

struct ForeignStockRowComputationInput: Sendable {
    let snapshot: ForeignStockSnapshot?
    let preclassifiedEntries: [ClassifiedForeignStockEntry]?
    let snapshotEntryIDs: Set<String>?
    let catalogPrices: [Int: Int]
    let watchlistPrices: [Int: Int]
    let catalogTypes: [Int: String]
    let watchRules: [ForeignStockWatchRule]
    let query: ForeignStockFilterQuery
}

struct ForeignStockRowComputationOutput: Sendable {
    let classifiedEntries: [ClassifiedForeignStockEntry]
    let snapshotEntryIDs: Set<String>?
    let rows: [ForeignStockProfitRow]
    let orphanedWatchRules: [ForeignStockWatchRule]
    let timerFilterHidesMatches: Bool

    init(
        classifiedEntries: [ClassifiedForeignStockEntry],
        snapshotEntryIDs: Set<String>?,
        rows: [ForeignStockProfitRow],
        orphanedWatchRules: [ForeignStockWatchRule],
        timerFilterHidesMatches: Bool = false
    ) {
        self.classifiedEntries = classifiedEntries
        self.snapshotEntryIDs = snapshotEntryIDs
        self.rows = rows
        self.orphanedWatchRules = orphanedWatchRules
        self.timerFilterHidesMatches = timerFilterHidesMatches
    }
}

/// Coordinates off-`@MainActor` pre-classification, debounced search filtering, and
/// generation-gated row sorting for `ForeignStockPanel`.
@MainActor @Observable
final class ForeignStockRowCoordinator {
    static let defaultSearchDebounceDuration: Duration = .milliseconds(120)

    typealias Worker = @Sendable (ForeignStockRowComputationInput) async -> ForeignStockRowComputationOutput

    struct VersionTokens: Equatable {
        let snapshotVersion: UInt
        let catalogLookupsVersion: UInt
        let watchlistPricesVersion: UInt
        let watchRulesVersion: UInt

        init(
            snapshotVersion: UInt,
            catalogLookupsVersion: UInt,
            watchlistPricesVersion: UInt,
            watchRulesVersion: UInt = 0
        ) {
            self.snapshotVersion = snapshotVersion
            self.catalogLookupsVersion = catalogLookupsVersion
            self.watchlistPricesVersion = watchlistPricesVersion
            self.watchRulesVersion = watchRulesVersion
        }
    }

    private enum ClassificationKey: Equatable {
        case versioned(snapshotVersion: UInt, catalogLookupsVersion: UInt)
        case unversioned(snapshot: ForeignStockSnapshot, catalogTypes: [Int: String])
    }

    private enum RequestKey: Equatable {
        case versioned(hasSnapshot: Bool, tokens: VersionTokens, query: ForeignStockFilterQuery)
        case unversioned(
            snapshot: ForeignStockSnapshot?,
            catalogLookups: ItemCatalogLookups,
            watchlistPrices: [Int: Int],
            watchRules: [ForeignStockWatchRule],
            query: ForeignStockFilterQuery
        )
    }

    private(set) var rows: [ForeignStockProfitRow] = []
    private(set) var orphanedWatchRules: [ForeignStockWatchRule] = []
    private(set) var timerFilterHidesMatches = false
    private(set) var isComputing = false
    private(set) var hasComputedRows = false

    @ObservationIgnored private let searchDebounceDuration: Duration
    @ObservationIgnored private let worker: Worker
    @ObservationIgnored private var computeGeneration: UInt = 0
    @ObservationIgnored private(set) var computeTask: Task<Void, Never>?
    @ObservationIgnored private var cachedClassificationKey: ClassificationKey?
    @ObservationIgnored private var cachedClassifiedEntries: [ClassifiedForeignStockEntry]?
    @ObservationIgnored private var cachedSnapshotEntryIDs: Set<String>?
    @ObservationIgnored private var lastScheduledRequest: RequestKey?

    init(
        searchDebounceDuration: Duration = ForeignStockRowCoordinator.defaultSearchDebounceDuration,
        worker: @escaping Worker = ForeignStockRowCoordinator.defaultWorker
    ) {
        self.searchDebounceDuration = searchDebounceDuration
        self.worker = worker
    }

    nonisolated static func defaultWorker(
        _ input: ForeignStockRowComputationInput
    ) async -> ForeignStockRowComputationOutput {
        await Task.detached(priority: .userInitiated) {
            let classified: [ClassifiedForeignStockEntry]
            let entryIDs: Set<String>?
            let rows: [ForeignStockProfitRow]

            if let snapshot = input.snapshot {
                let resolvedClassified = input.preclassifiedEntries
                    ?? ForeignStockCatalog.classifyEntries(
                        from: snapshot,
                        catalogTypes: input.catalogTypes
                    )
                classified = resolvedClassified
                if let cachedEntryIDs = input.snapshotEntryIDs {
                    entryIDs = cachedEntryIDs
                } else if input.query.watchedOnly, !input.watchRules.isEmpty {
                    entryIDs = Set(snapshot.entries.map(\.id))
                } else {
                    entryIDs = nil
                }
                rows = ForeignStockCatalog.rows(
                    from: resolvedClassified,
                    catalogPrices: input.catalogPrices,
                    watchlistPrices: input.watchlistPrices,
                    query: input.query
                )
            } else {
                classified = []
                entryIDs = nil
                rows = []
            }

            let orphanedWatchRules = ForeignStockCatalog.orphanedWatchRules(
                from: input.watchRules,
                snapshot: input.snapshot,
                catalogTypes: input.catalogTypes,
                query: input.query,
                snapshotEntryIDs: entryIDs
            )

            let timerFilterHidesMatches: Bool
            if rows.isEmpty && orphanedWatchRules.isEmpty && input.query.fitsTimerWindow {
                timerFilterHidesMatches = ForeignStockCatalog.timerFilterHidesMatches(
                    from: classified,
                    snapshotEntryIDs: entryIDs,
                    catalogTypes: input.catalogTypes,
                    watchRules: input.watchRules,
                    query: input.query
                )
            } else {
                timerFilterHidesMatches = false
            }

            return ForeignStockRowComputationOutput(
                classifiedEntries: classified,
                snapshotEntryIDs: entryIDs,
                rows: rows,
                orphanedWatchRules: orphanedWatchRules,
                timerFilterHidesMatches: timerFilterHidesMatches
            )
        }.value
    }

    /// Schedules an off-`@MainActor` filter/sort computation. Pass `debounced: true` for
    /// rapid search keystrokes and `debounced: false` for discrete control or data changes.
    func schedule(
        snapshot: ForeignStockSnapshot?,
        catalogLookups: ItemCatalogLookups,
        watchlistPrices: [Int: Int],
        watchRules: [ForeignStockWatchRule] = [],
        query: ForeignStockFilterQuery,
        versionTokens: VersionTokens? = nil,
        debounced: Bool
    ) {
        if snapshot == nil && (!query.watchedOnly || watchRules.isEmpty) {
            clear()
            return
        }

        let requestKey: RequestKey
        let classificationKey: ClassificationKey?
        if let versionTokens {
            requestKey = .versioned(hasSnapshot: snapshot != nil, tokens: versionTokens, query: query)
            classificationKey = snapshot == nil ? nil : .versioned(
                snapshotVersion: versionTokens.snapshotVersion,
                catalogLookupsVersion: versionTokens.catalogLookupsVersion
            )
        } else {
            requestKey = .unversioned(
                snapshot: snapshot,
                catalogLookups: catalogLookups,
                watchlistPrices: watchlistPrices,
                watchRules: watchRules,
                query: query
            )
            classificationKey = snapshot.map {
                .unversioned(snapshot: $0, catalogTypes: catalogLookups.types)
            }
        }

        if lastScheduledRequest == requestKey, (computeTask != nil || hasComputedRows) {
            return
        }
        lastScheduledRequest = requestKey

        if cachedClassificationKey != classificationKey || classificationKey == nil {
            cachedClassificationKey = nil
            cachedClassifiedEntries = nil
            cachedSnapshotEntryIDs = nil
        }

        computeGeneration &+= 1
        let generation = computeGeneration
        computeTask?.cancel()
        isComputing = true

        let input = ForeignStockRowComputationInput(
            snapshot: snapshot,
            preclassifiedEntries: cachedClassifiedEntries,
            snapshotEntryIDs: cachedSnapshotEntryIDs,
            catalogPrices: catalogLookups.prices,
            watchlistPrices: watchlistPrices,
            catalogTypes: catalogLookups.types,
            watchRules: watchRules,
            query: query
        )
        let debounce = debounced ? searchDebounceDuration : .zero
        let worker = self.worker

        computeTask = Task { [weak self] in
            if debounce > .zero {
                do {
                    try await Task.sleep(for: debounce)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }

            let output = await worker(input)
            guard let self,
                  !Task.isCancelled,
                  self.computeGeneration == generation else { return }

            if let classificationKey {
                self.cachedClassificationKey = classificationKey
                self.cachedClassifiedEntries = output.classifiedEntries
                self.cachedSnapshotEntryIDs = output.snapshotEntryIDs
            } else {
                self.cachedClassificationKey = nil
                self.cachedClassifiedEntries = nil
                self.cachedSnapshotEntryIDs = nil
            }
            self.rows = output.rows
            if self.orphanedWatchRules != output.orphanedWatchRules {
                self.orphanedWatchRules = output.orphanedWatchRules
            }
            if self.timerFilterHidesMatches != output.timerFilterHidesMatches {
                self.timerFilterHidesMatches = output.timerFilterHidesMatches
            }
            self.hasComputedRows = true
            self.isComputing = false
            self.computeTask = nil
        }
    }

    func cancel() {
        computeGeneration &+= 1
        computeTask?.cancel()
        computeTask = nil
        isComputing = false
        lastScheduledRequest = nil
    }

    private func clear() {
        computeGeneration &+= 1
        computeTask?.cancel()
        computeTask = nil
        cachedClassificationKey = nil
        cachedClassifiedEntries = nil
        cachedSnapshotEntryIDs = nil
        lastScheduledRequest = nil
        isComputing = false
        hasComputedRows = false
        if !rows.isEmpty {
            rows = []
        }
        if !orphanedWatchRules.isEmpty {
            orphanedWatchRules = []
        }
        if timerFilterHidesMatches {
            timerFilterHidesMatches = false
        }
    }
}
