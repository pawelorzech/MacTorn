import CryptoKit
import Darwin
import Foundation
import Observation

struct PendingBackupStockPriceAlertsRecord: Codable, Equatable, Sendable {
    let rules: [StockPriceAlertRule]
    let targetFingerprint: String?
}

enum PendingBackupBindingResult: Equatable, Sendable {
    case notNeeded
    case bound(generation: UInt)
    case failed
}

protocol PendingBackupStockAlertsStoring: Sendable {
    func load() -> Data?
    @discardableResult func save(_ data: Data) -> Bool
    @discardableResult func delete() -> Bool

    func saveAsync(_ data: Data) async -> Bool
    func deleteAsync() async -> Bool
}

extension PendingBackupStockAlertsStoring {
    func saveAsync(_ data: Data) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            self.save(data)
        }.value
    }

    func deleteAsync() async -> Bool {
        await Task.detached(priority: .userInitiated) {
            self.delete()
        }.value
    }
}

/// Crash-durable file-backed store for first-run pending backup stock-price alerts and their
/// target-account fingerprint binding. Writes to a sibling temporary file, flushes bytes to
/// physical storage via `F_FULLFSYNC` (falling back to `fsync`), atomically replaces the target
/// path via POSIX `rename`, and flushes the parent directory entry before returning.
struct FilePendingBackupStockAlertsStore: PendingBackupStockAlertsStoring {
    let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    static func defaultURL(fileManager: FileManager = .default) -> URL? {
        guard let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("MacTorn", isDirectory: true)
            .appendingPathComponent("pending-backup-stock-alerts.json", isDirectory: false)
    }

    func load() -> Data? {
        try? Data(contentsOf: fileURL)
    }

    @discardableResult
    func save(_ data: Data) -> Bool {
        let directoryURL = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        } catch {
            return false
        }

        let tempURL = directoryURL.appendingPathComponent(
            ".\(fileURL.lastPathComponent).tmp.\(UUID().uuidString)",
            isDirectory: false
        )
        let tempPath = tempURL.path
        let destPath = fileURL.path

        let fd = Darwin.open(tempPath, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        guard fd >= 0 else { return false }

        var writeSucceeded = true
        data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let written = Darwin.write(fd, baseAddress.advanced(by: totalWritten), rawBuffer.count - totalWritten)
                if written < 0 {
                    if errno == EINTR { continue }
                    writeSucceeded = false
                    break
                }
                if written == 0 {
                    writeSucceeded = false
                    break
                }
                totalWritten += written
            }
        }

        let syncedFile = writeSucceeded && Self.syncFileDescriptor(fd)
        let closedFile = Darwin.close(fd) == 0
        guard syncedFile && closedFile else {
            _ = Darwin.unlink(tempPath)
            return false
        }

        guard Darwin.rename(tempPath, destPath) == 0 else {
            _ = Darwin.unlink(tempPath)
            return false
        }

        return Self.syncDirectory(atPath: directoryURL.path)
    }

    @discardableResult
    func delete() -> Bool {
        let destPath = fileURL.path
        if Darwin.unlink(destPath) != 0 {
            if errno != ENOENT {
                return false
            }
            return true
        }
        return Self.syncDirectory(atPath: fileURL.deletingLastPathComponent().path)
    }

    private static func syncFileDescriptor(_ fd: Int32) -> Bool {
        if Darwin.fcntl(fd, F_FULLFSYNC) == 0 {
            return true
        }
        return Darwin.fsync(fd) == 0
    }

    private static func syncDirectory(atPath path: String) -> Bool {
        let dirFD = Darwin.open(path, O_RDONLY)
        guard dirFD >= 0 else { return false }
        let synced = syncFileDescriptor(dirFD)
        let closed = Darwin.close(dirFD) == 0
        return synced && closed
    }
}

/// In-memory default store for unit tests so tests never touch the user's Application Support directory.
final class InMemoryPendingBackupStockAlertsStore: PendingBackupStockAlertsStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?

    init(_ data: Data? = nil) {
        self.data = data
    }

    func load() -> Data? {
        lock.withLock { data }
    }

    @discardableResult
    func save(_ data: Data) -> Bool {
        lock.withLock { self.data = data }
        return true
    }

    @discardableResult
    func delete() -> Bool {
        lock.withLock { self.data = nil }
        return true
    }
}

struct ShopSearchIndexEntry: Sendable {
    let item: ShopItem
    let lowered: String
    let isASCII: Bool
}

struct ShopSearchIndex: Sendable {
    let allEntries: [ShopSearchIndexEntry]
    let entriesByCountry: [String: [ShopSearchIndexEntry]]

    static let empty = ShopSearchIndex(allEntries: [], entriesByCountry: [:])
}

struct ShopSearchResult: Sendable {
    let items: [ShopItem]
    let totalCount: Int

    static let empty = ShopSearchResult(items: [], totalCount: 0)
}

/// Narrow environment seam injected into `CompanionStore`, eliminating any direct
/// dependency on `AppState` and allowing isolated testing with a mock environment.
@MainActor
protocol CompanionEnvironment: AnyObject {
    var requester: TornRequester { get }
    var canTalkToTorn: Bool { get }
    var connectivity: NetworkConnectivity { get }
    var time: TimeSource { get }
    var accountSession: AccountSessionStore { get }
    var hasActiveOrganizedCrime: Bool { get }
    var catalogStore: ReferenceCatalogStore { get }
    var alertDispatcher: any AlertDispatching { get }
}

/// Production `CompanionEnvironment` backed by the focused domain stores composed in `AppState`.
@MainActor
final class DefaultCompanionEnvironment: CompanionEnvironment {
    let requester: TornRequester
    let connectivity: NetworkConnectivity
    let time: TimeSource
    let accountSession: AccountSessionStore
    let catalogStore: ReferenceCatalogStore
    let alertDispatcher: any AlertDispatching
    var hasActiveOrganizedCrimeProvider: @MainActor () -> Bool

    init(
        requester: TornRequester,
        connectivity: NetworkConnectivity,
        time: TimeSource,
        accountSession: AccountSessionStore,
        catalogStore: ReferenceCatalogStore,
        alertDispatcher: any AlertDispatching,
        hasActiveOrganizedCrime: @escaping @MainActor () -> Bool = { false }
    ) {
        self.requester = requester
        self.connectivity = connectivity
        self.time = time
        self.accountSession = accountSession
        self.catalogStore = catalogStore
        self.alertDispatcher = alertDispatcher
        self.hasActiveOrganizedCrimeProvider = hasActiveOrganizedCrime
    }

    var canTalkToTorn: Bool {
        accountSession.canTalkToTorn(using: connectivity)
    }

    var hasActiveOrganizedCrime: Bool {
        hasActiveOrganizedCrimeProvider()
    }
}

/// Per-feature `@Observable` cell so views checking `isRefreshing(_:)` for one companion
/// module are not invalidated when unrelated modules start or finish refreshing.
@MainActor
@Observable
private final class FeatureRefreshCell {
    var isRefreshing: Bool = false
}

/// Optional modules share the application's request pipeline and account boundary.
/// Only preferences and alert deduplication keys persist; private responses are session scoped.
@MainActor @Observable
final class CompanionStore: AccountResettable {
    enum Feature: String, CaseIterable {
        case recruiting, stocks, competition, trades, shops, company, awards
        var title: String {
            switch self {
            case .recruiting: return "Find open OC slots"
            case .stocks: return "Stock bonuses"
            case .competition: return "Competition tracker"
            case .trades: return "Trade monitor"
            case .shops: return "Travel shop prices"
            case .company: return "Company & job"
            case .awards: return "Awards & merits"
            }
        }

        /// What the module reads; its errors, spinners and "last checked" are keyed by these.
        var endpointIDs: [String] {
            switch self {
            case .recruiting: return ["user.recruiting"]
            case .stocks: return ["user.stocksv2", "torn.stocksv2"]
            case .competition: return ["user.competition", "torn.elimination"]
            case .trades: return ["user.trades"]
            case .shops: return ["torn.items"]
            case .company: return ["user.jobpoints", "user.workstats", "company.profile", "company.employees", "company.stock"]
            case .awards: return ["torn.honors", "torn.medals", "user.honors", "user.medals", "user.merits", "user.personalstats"]
            }
        }

        var canAlert: Bool { [.recruiting, .stocks, .trades].contains(self) }

        /// Persistent `NotificationCoordinator` key for this feature's alert baseline.
        var alertKey: String? {
            switch self {
            case .recruiting: return AlertKey.companionRecruiting
            case .stocks: return AlertKey.companionStockBonuses
            case .trades: return AlertKey.companionTrades
            case .competition, .shops, .company, .awards: return nil
            }
        }

        static func forEndpoint(_ id: String) -> Feature? {
            if id == "user.trade" { return .trades }
            return allCases.first { $0.endpointIDs.contains(id) }
        }
    }

    /// Torn's answer when a competition or elimination round is not running (code 33).
    private static let noCompetitionCode = 33
    private static let stockPriceAlertsKeyPrefix = "companion.stockPriceAlerts.v1."
    private static let pinnedAwardsDefaultsPrefix = "companion.pinnedAwards.v1."
    private static let awardCategoryDetailMinInterval: TimeInterval = 900
    static let maxPinnedAwards = 5

    private struct LossyStockPriceAlertRule: Decodable {
        let value: StockPriceAlertRule?
        init(from decoder: Decoder) {
            value = try? StockPriceAlertRule(from: decoder)
        }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let environment: any CompanionEnvironment
    @ObservationIgnored private let pendingBackupStore: any PendingBackupStockAlertsStoring
    var enabled: Set<Feature>
    var alerts: Set<Feature>
    var minimumCPR: Int { didSet { defaults.set(minimumCPR, forKey: "companion.minimumCPR") } }
    var recruiting: [RecruitingCrime] = []
    var stocks: [StockV2] = []
    var stockReferences: [StockReferenceV2] = [] {
        didSet {
            stockReferenceByID = Dictionary(stockReferences.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        }
    }
    private(set) var stockReferenceByID: [Int: StockReferenceV2] = [:]
    /// Persisted per-stock price alert rules and unowned watchlist entries, scoped to the active account.
    private(set) var stockPriceAlerts: [Int: StockPriceAlertRule] = [:]
    @ObservationIgnored private(set) var stockPriceAlertsUnreadable = false
    /// Stock-price alert rules imported during first-run setup before an API key exists.
    /// Durably bound to the explicitly confirmed target account's fingerprint before Keychain
    /// persistence, applied once for that matching account, then cleared.
    private(set) var pendingBackupStockPriceAlerts: [Int: StockPriceAlertRule] = [:]
    private(set) var pendingBackupStockPriceAlertsTargetFingerprint: String?
    @ObservationIgnored private(set) var pendingBackupGeneration: UInt = 0
    var competition: CompetitionV2?
    var teams: [EliminationTeam] = []
    var calendarActivities: [(activity: CalendarActivity, isCompetition: Bool)] = [] {
        didSet { rebuildCalendarEntries() }
    }
    var calendarStartTime: String? {
        didSet { rebuildCalendarEntries() }
    }
    /// Calendar activities with trustworthy dates and the user's personal start applied.
    /// Cached and rebuilt only when activities or start time change, not on every view render.
    private(set) var calendarEntries: [CalendarEntry] = []
    /// Tracks whether `torn.calendar` has completed at least one authoritative fetch for the
    /// current account session so an empty calendar can be distinguished from pre-fetch state.
    @ObservationIgnored private(set) var hasLoadedCalendar = false
    /// Authoritative calendar entries once `torn.calendar` has loaded (including an authoritative
    /// empty list), or `nil` before the first fetch completes.
    var loadedCalendarEntries: [CalendarEntry]? {
        (hasLoadedCalendar || !calendarEntries.isEmpty) ? calendarEntries : nil
    }
    @ObservationIgnored private(set) var calendarVersion: UInt = 0
    @ObservationIgnored var onCalendarEntriesUpdated: (() -> Void)?
    /// Torn code 32/33 per endpoint: healthy but nothing to serve right now. Not an error.
    var notAvailable: [String: Int] = [:]
    var trades: [TradeV2] = []
    var shops: [ShopItem] = [] {
        didSet {
            var unique = Set<String>()
            for item in shops {
                for shop in item.value.shops {
                    unique.insert(shop.country)
                }
            }
            shopCountries = unique.sorted()
            shopSearchIndex = .empty
            shopSearchIndexDirty = !shops.isEmpty
        }
    }
    /// Sorted unique countries present in `shops`, cached to avoid scanning all items per keystroke.
    private(set) var shopCountries: [String] = []
    /// Prebuilt lowercased and country-bucketed search mirror of `shops`. Built off `@MainActor`
    /// during `refreshShops`, or rebuilt lazily on the first `searchShops` call after a direct
    /// `shops` assignment.
    @ObservationIgnored var shopSearchIndex: ShopSearchIndex = .empty
    /// Tracks whether `shopSearchIndex` needs to be rebuilt on the next `searchShops` call.
    @ObservationIgnored var shopSearchIndexDirty = false
    var tradeDetails: [Int: [TradeDetailItem]] = [:]
    var warfare: [WarfareCategory: [WarfareEntry]] = [:]
    var nextWarPage: [WarfareCategory: Int] = [:]
    var jobPoints: UserJobPoints?
    var workStats: UserWorkStats?
    var companyProfile: CompanyProfile?
    var companyEmployees: [CompanyEmployee] = []
    var companyStock: [CompanyStockItem] = []
    var honorsCatalog: [Int: TornHonorDefinition] = [:]
    var medalsCatalog: [Int: TornMedalDefinition] = [:]
    /// Tri-state: `nil` until `user/honors` succeeds (never treated as confirmed empty).
    var userHonors: [UserAwardRecord]? = nil
    /// Tri-state: `nil` until `user/medals` succeeds (never treated as confirmed empty).
    var userMedals: [UserAwardRecord]? = nil
    /// Authoritative per-award unlock/progress details from `/v2/user/honors?cat=<cat>`.
    var userHonorDetails: [Int: UserAwardDetail] = [:]
    /// Authoritative per-award unlock/progress details from `/v2/user/medals?cat=<cat>`.
    var userMedalDetails: [Int: UserAwardDetail] = [:]
    var userMerits: UserMeritsSnapshot?
    var userPersonalStats: UserPersonalStatsSnapshot?
    private(set) var pinnedAwardIDs: [AwardID] = []
    private(set) var awardsSummary: AwardsSummary?
    @ObservationIgnored private var awardsCatalogLoadedAt: Date?
    @ObservationIgnored private var awardCategoryDetailsFetchedAt: [String: Date] = [:]
    @ObservationIgnored var onCompanyDataUpdated: (() -> Void)?
    @ObservationIgnored var onCompanyEnabledChanged: (() -> Void)?
    var errors: [String: String] = [:]
    var fetchedAt: [String: Date] = [:]
    @ObservationIgnored private(set) var featureTasks: [Feature: Task<Void, Never>] = [:]
    @ObservationIgnored private var featureRefreshCells: [Feature: FeatureRefreshCell] = [:]
    var isRefreshing: Bool {
        Feature.allCases.contains { featureRefreshCell(for: $0).isRefreshing }
    }
    @ObservationIgnored private var featureGenerations: [Feature: UInt] = [:]
    @ObservationIgnored private var resetGeneration: UInt = 0
    @ObservationIgnored private let concurrencyGate = ConcurrencyLimiter(limit: ConcurrencyLimiter.defaultLimit)
    @ObservationIgnored private var shopsLoadedAt: Date?

    init(
        defaults: UserDefaults,
        environment: any CompanionEnvironment,
        pendingBackupStore: any PendingBackupStockAlertsStoring = InMemoryPendingBackupStockAlertsStore()
    ) {
        self.defaults = defaults
        self.environment = environment
        self.pendingBackupStore = pendingBackupStore
        enabled = Set((defaults.stringArray(forKey: "companion.enabled") ?? []).compactMap(Feature.init))
        alerts = Set((defaults.stringArray(forKey: "companion.alerts") ?? []).compactMap(Feature.init))
        minimumCPR = min(100, max(0, defaults.integer(forKey: "companion.minimumCPR")))
        let loadedPending = Self.loadPendingBackupStockPriceAlerts(from: pendingBackupStore)
        pendingBackupStockPriceAlerts = loadedPending.rules
        pendingBackupStockPriceAlertsTargetFingerprint = loadedPending.targetFingerprint
        reloadStockPriceAlerts()
        reloadPinnedAwards()
    }

    func setEnabled(_ feature: Feature, _ value: Bool) {
        if value { enabled.insert(feature) } else { enabled.remove(feature) }
        defaults.set(enabled.map(\.rawValue), forKey: "companion.enabled")
        // An in-flight response from before this preference change must not publish.
        invalidate(feature)
        forgetAlertBaseline(feature)
        if feature == .company {
            onCompanyEnabledChanged?()
        }
    }

    func setAlerts(_ feature: Feature, _ value: Bool) {
        if value { alerts.insert(feature) } else { alerts.remove(feature) }
        defaults.set(alerts.map(\.rawValue), forKey: "companion.alerts")
        forgetAlertBaseline(feature)
    }

    struct BackupState {
        let enabled: Set<Feature>
        let alerts: Set<Feature>
        let minimumCPR: Int
        let stockPriceAlerts: [Int: StockPriceAlertRule]
        let stockPriceAlertsUnreadable: Bool
        let pendingBackupStockPriceAlerts: [Int: StockPriceAlertRule]
        let pendingBackupStockPriceAlertsTargetFingerprint: String?
        let enabledEntry: UserDefaultsBackupEntry
        let alertsEntry: UserDefaultsBackupEntry
        let minimumCPREntry: UserDefaultsBackupEntry
        let stockPriceAlertsEntry: UserDefaultsBackupEntry
        let pendingBackupStockPriceAlertsRawData: Data?
    }

    func captureBackupState() -> BackupState {
        let activeKey = Self.stockPriceAlertsDefaultsKey(for: environment.accountSession.apiKey)
        return BackupState(
            enabled: enabled,
            alerts: alerts,
            minimumCPR: minimumCPR,
            stockPriceAlerts: stockPriceAlerts,
            stockPriceAlertsUnreadable: stockPriceAlertsUnreadable,
            pendingBackupStockPriceAlerts: pendingBackupStockPriceAlerts,
            pendingBackupStockPriceAlertsTargetFingerprint: pendingBackupStockPriceAlertsTargetFingerprint,
            enabledEntry: defaults.captureBackupEntry(forKey: "companion.enabled"),
            alertsEntry: defaults.captureBackupEntry(forKey: "companion.alerts"),
            minimumCPREntry: defaults.captureBackupEntry(forKey: "companion.minimumCPR"),
            stockPriceAlertsEntry: defaults.captureBackupEntry(forKey: activeKey),
            pendingBackupStockPriceAlertsRawData: pendingBackupStore.load()
        )
    }

    @discardableResult
    func applyPreEncodedBackupSettings(
        enabled newEnabled: Set<Feature>,
        alerts newAlerts: Set<Feature>,
        minimumCPR newMinimumCPR: Int,
        stockPriceAlerts mappedAlerts: [Int: StockPriceAlertRule],
        encodedStockAlertsData: Data?,
        deferInvalidation: Bool = false
    ) -> Bool {
        guard !environment.accountSession.isSavingAPIKey else { return false }

        let previousEnabled = enabled
        let previousAlerts = alerts
        let clampedCPR = min(100, max(0, newMinimumCPR))

        enabled = newEnabled
        let enabledValues = enabled.map(\.rawValue).sorted()
        defaults.set(enabledValues, forKey: "companion.enabled")

        alerts = newAlerts
        let alertValues = alerts.map(\.rawValue).sorted()
        defaults.set(alertValues, forKey: "companion.alerts")

        minimumCPR = clampedCPR

        let activeAPIKey = environment.accountSession.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let verifiedStockAlerts: Bool
        let verifiedPendingStockAlerts: Bool
        if activeAPIKey.isEmpty {
            // First-run restore before an API key exists: defer account-scoped stock price alerts
            // in the durable pending store until the user explicitly confirms an API key instead
            // of writing into the empty-key "default" namespace.
            pendingBackupStockPriceAlerts = mappedAlerts
            pendingBackupStockPriceAlertsTargetFingerprint = nil
            pendingBackupGeneration &+= 1
            verifiedStockAlerts = true
            if mappedAlerts.isEmpty {
                verifiedPendingStockAlerts = pendingBackupStore.delete()
            } else if let recordData = Self.encodePendingBackupRecord(rules: mappedAlerts, targetFingerprint: nil) {
                verifiedPendingStockAlerts = pendingBackupStore.save(recordData)
            } else {
                verifiedPendingStockAlerts = false
            }
        } else {
            // Remap stock price alerts strictly to the active player account's scoped key, and
            // clear any stale deferred first-run alerts.
            pendingBackupStockPriceAlerts = [:]
            pendingBackupStockPriceAlertsTargetFingerprint = nil
            pendingBackupGeneration &+= 1
            verifiedPendingStockAlerts = pendingBackupStore.delete()
            stockPriceAlertsUnreadable = false
            stockPriceAlerts = mappedAlerts
            let activeKey = Self.stockPriceAlertsDefaultsKey(for: activeAPIKey)
            if let encodedStockAlertsData {
                defaults.set(encodedStockAlertsData, forKey: activeKey)
            } else {
                defaults.removeObject(forKey: activeKey)
            }
            verifiedStockAlerts = UserDefaults.backupValuesEqual(defaults.object(forKey: activeKey), encodedStockAlertsData)
        }

        let verifiedEnabled = UserDefaults.backupValuesEqual(defaults.object(forKey: "companion.enabled"), enabledValues)
        let verifiedAlerts = UserDefaults.backupValuesEqual(defaults.object(forKey: "companion.alerts"), alertValues)
        let verifiedCPR = defaults.integer(forKey: "companion.minimumCPR") == clampedCPR
        let verified = verifiedEnabled && verifiedAlerts && verifiedCPR && verifiedStockAlerts && verifiedPendingStockAlerts

        if verified && !deferInvalidation {
            commitBackupInvalidation(previousEnabled: previousEnabled, previousAlerts: previousAlerts)
        }

        return verified
    }

    /// Invalidates in-flight companion fetches and clears persisted notification baselines for
    /// features whose `enabled` or `alerts` membership changed. Called by `SettingsBackupService`
    /// only after all nine backup write steps succeed so a rolled-back import never erases
    /// established `NotificationCoordinator` epochs.
    func commitBackupInvalidation(
        previousEnabled: Set<Feature>,
        previousAlerts: Set<Feature>
    ) {
        let changedEnabled = previousEnabled.symmetricDifference(enabled)
        let changedAlerts = previousAlerts.symmetricDifference(alerts)
        for feature in changedEnabled {
            invalidate(feature)
        }
        for feature in changedEnabled.union(changedAlerts) {
            forgetAlertBaseline(feature)
        }
        if changedEnabled.contains(.company) {
            onCompanyEnabledChanged?()
        }
    }

    @discardableResult
    func restoreBackupState(_ state: BackupState) -> Bool {
        enabled = state.enabled
        alerts = state.alerts
        minimumCPR = state.minimumCPR
        stockPriceAlertsUnreadable = state.stockPriceAlertsUnreadable
        stockPriceAlerts = state.stockPriceAlerts
        pendingBackupStockPriceAlerts = state.pendingBackupStockPriceAlerts
        pendingBackupStockPriceAlertsTargetFingerprint = state.pendingBackupStockPriceAlertsTargetFingerprint
        pendingBackupGeneration &+= 1

        let restoredEnabled = defaults.restoreBackupEntry(state.enabledEntry)
        let restoredAlerts = defaults.restoreBackupEntry(state.alertsEntry)
        let restoredCPR = defaults.restoreBackupEntry(state.minimumCPREntry)
        let restoredStockAlerts = defaults.restoreBackupEntry(state.stockPriceAlertsEntry)
        let restoredPendingStockAlerts: Bool
        if let rawData = state.pendingBackupStockPriceAlertsRawData {
            restoredPendingStockAlerts = pendingBackupStore.save(rawData)
        } else {
            restoredPendingStockAlerts = pendingBackupStore.delete()
        }
        return restoredEnabled && restoredAlerts && restoredCPR && restoredStockAlerts
            && restoredPendingStockAlerts
    }

    private func forgetAlertBaseline(_ feature: Feature) {
        guard let key = feature.alertKey else { return }
        environment.alertDispatcher.forgetBaseline(forKey: key)
    }

    private func generation(for feature: Feature) -> UInt {
        featureGenerations[feature] ?? 0
    }

    private func bumpGeneration(for feature: Feature) {
        featureGenerations[feature, default: 0] &+= 1
    }

    private func featureRefreshCell(for feature: Feature) -> FeatureRefreshCell {
        if let existing = featureRefreshCells[feature] {
            return existing
        }
        let created = FeatureRefreshCell()
        featureRefreshCells[feature] = created
        return created
    }

    private func setRefreshing(_ active: Bool, for feature: Feature) {
        let cell = featureRefreshCell(for: feature)
        if cell.isRefreshing != active {
            cell.isRefreshing = active
        }
    }

    private func invalidate(_ feature: Feature) {
        bumpGeneration(for: feature)
        featureTasks.removeValue(forKey: feature)?.cancel()
        setRefreshing(false, for: feature)
        if feature == .shops { shopsLoadedAt = nil }
        if feature == .awards { awardsCatalogLoadedAt = nil }
        environment.requester.makeDue(feature.endpointIDs)
    }

    func resetForAccountChange() {
        reset()
    }

    func reset() {
        resetGeneration &+= 1
        for feature in Feature.allCases {
            bumpGeneration(for: feature)
        }
        let running = featureTasks.values
        featureTasks.removeAll()
        for cell in featureRefreshCells.values where cell.isRefreshing {
            cell.isRefreshing = false
        }
        for task in running {
            task.cancel()
        }
        hasLoadedCalendar = false
        shopsLoadedAt = nil
        recruiting = []; stocks = []; stockReferences = []; competition = nil
        calendarActivities = []; calendarStartTime = nil; notAvailable = [:]
        teams = []; trades = []; tradeDetails = [:]; shops = []; warfare = [:]; nextWarPage = [:]
        jobPoints = nil; workStats = nil; companyProfile = nil; companyEmployees = []; companyStock = []
        honorsCatalog = [:]; medalsCatalog = [:]; userHonors = nil; userMedals = nil
        userHonorDetails = [:]; userMedalDetails = [:]
        userMerits = nil; userPersonalStats = nil; awardsSummary = nil
        awardsCatalogLoadedAt = nil; awardCategoryDetailsFetchedAt = [:]
        errors = [:]; fetchedAt = [:]
        reloadStockPriceAlerts()
        reloadPinnedAwards()
    }

    func start() {
        guard !enabled.isEmpty, environment.canTalkToTorn else { return }
        for feature in Feature.allCases where enabled.contains(feature) {
            start(feature)
        }
    }

    private func hasDueWork(for feature: Feature) -> Bool {
        switch feature {
        case .recruiting:
            return !environment.hasActiveOrganizedCrime && environment.requester.isDue("user.recruiting")
        case .stocks:
            return environment.requester.isDue("torn.stocksv2") || environment.requester.isDue("user.stocksv2")
        case .competition:
            let cadence: TimeInterval = competition.map { $0.isElimination ? 60 : 300 } ?? 3600
            return environment.requester.isDue("user.competition", every: cadence)
                || (competition?.isElimination == true && environment.requester.isDue("torn.elimination"))
                || environment.requester.isDue("torn.calendar")
                || environment.requester.isDue("user.calendar")
        case .trades:
            return environment.requester.isDue("user.trades")
        case .shops:
            return shopsLoadedAt.map({ environment.time.now.timeIntervalSince($0) >= ReferenceCatalogStore.itemCatalogMaxAge }) ?? true
        case .company:
            if environment.requester.isDue("user.jobpoints") || environment.requester.isDue("user.workstats") {
                return true
            }
            let keyInfo = environment.requester.keyInfo
            if keyInfo?.access.company == true && keyInfo?.user.companyId != nil {
                return Self.companyAccessDependentEndpointIDs.contains { environment.requester.isDue($0) }
            }
            guard !environment.requester.isKeyInfoFromCache else { return false }
            // Access was lost: one more pass is due to clear the director data still held.
            return companyProfile != nil || !companyEmployees.isEmpty || !companyStock.isEmpty
                || Self.companyAccessDependentEndpointIDs.contains { fetchedAt[$0] != nil || errors[$0] != nil }
        case .awards:
            let catalogDue = awardsCatalogLoadedAt.map({ environment.time.now.timeIntervalSince($0) >= ReferenceCatalogStore.awardsCatalogMaxAge }) ?? true
            return catalogDue
                || environment.requester.isDue("user.honors")
                || environment.requester.isDue("user.medals")
                || environment.requester.isDue("user.merits")
                || environment.requester.isDue("user.personalstats")
        }
    }

    private func start(_ feature: Feature) {
        guard featureTasks[feature] == nil,
              enabled.contains(feature),
              environment.canTalkToTorn,
              hasDueWork(for: feature) else { return }
        let token = generation(for: feature)
        let resetToken = resetGeneration
        featureTasks[feature] = Task { [weak self] in
            guard let self else { return }
            await self.refresh(feature, token: token, resetToken: resetToken)
            if self.resetGeneration == resetToken && self.generation(for: feature) == token {
                self.featureTasks[feature] = nil
                self.setRefreshing(false, for: feature)
            }
        }
        setRefreshing(true, for: feature)
    }

    /// Seeds without alerting; only edges since a successful prior read are announced.
    /// Persisted via `AlertDispatching` (`NotificationCoordinator`) so restarts do not re-alert.
    func newlyAvailable(_ values: Set<String>, feature: Feature) -> Set<String> {
        guard let key = feature.alertKey else { return [] }
        return environment.alertDispatcher.newlyAvailable(values, forKey: key)
    }

    var eligibleSlots: [(crime: RecruitingCrime, slot: RecruitingCrime.Slot)] {
        recruiting.filter { $0.status == "Recruiting" }.flatMap { crime in
            crime.slots.filter { $0.user == nil && $0.checkpointPassRate >= minimumCPR }.map { (crime, $0) }
        }
    }

    func isRefreshing(_ feature: Feature) -> Bool {
        featureRefreshCell(for: feature).isRefreshing
    }

    func isLoading(_ feature: Feature) -> Bool {
        feature.endpointIDs.contains(where: environment.requester.isInFlight)
    }

    func retry(_ feature: Feature) {
        guard featureTasks[feature] == nil else { return }
        if feature == .awards {
            let userEndpoints = ["user.honors", "user.medals", "user.merits", "user.personalstats"]
            environment.requester.makeDue(userEndpoints.filter { environment.requester.isDue($0, every: 30) })
            if honorsCatalog.isEmpty || medalsCatalog.isEmpty {
                awardsCatalogLoadedAt = nil
            }
            start(feature)
            return
        }
        // A refresh within thirty seconds of the last read just waits for that read.
        environment.requester.makeDue(feature.endpointIDs.filter { environment.requester.isDue($0, every: 30) })
        if feature == .shops { shopsLoadedAt = nil }
        start(feature)
    }

    private func isFeatureActive(_ feature: Feature, token: UInt, resetToken: UInt) -> Bool {
        resetGeneration == resetToken && generation(for: feature) == token && !Task.isCancelled && enabled.contains(feature)
    }

    private func refresh(_ feature: Feature, token: UInt, resetToken: UInt) async {
        switch feature {
        case .recruiting:
            await refreshRecruiting(token: token, resetToken: resetToken)
        case .stocks:
            await refreshStocks(token: token, resetToken: resetToken)
        case .competition:
            await refreshCompetition(token: token, resetToken: resetToken)
        case .trades:
            await refreshTrades(token: token, resetToken: resetToken)
        case .shops:
            await refreshShopsFeature(token: token, resetToken: resetToken)
        case .company:
            await refreshCompany(token: token, resetToken: resetToken)
        case .awards:
            await refreshAwards(token: token, resetToken: resetToken)
        }
    }

    // MARK: - Awards & Merits

    static func pinnedAwardsDefaultsKey(for apiKey: String) -> String {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return pinnedAwardsDefaultsPrefix + "default" }
        let digest = SHA256.hash(data: Data(trimmed.utf8))
        let scope = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return pinnedAwardsDefaultsPrefix + scope
    }

    func reloadPinnedAwards() {
        let key = Self.pinnedAwardsDefaultsKey(for: environment.accountSession.apiKey)
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([AwardID].self, from: data) else {
            pinnedAwardIDs = []
            rebuildAwardsSummary()
            return
        }
        var seen = Set<AwardID>()
        var normalized: [AwardID] = []
        for id in decoded where id.numericID > 0 && seen.insert(id).inserted {
            normalized.append(id)
            if normalized.count == Self.maxPinnedAwards { break }
        }
        pinnedAwardIDs = normalized
        rebuildAwardsSummary()
    }

    func isAwardPinned(_ awardID: AwardID) -> Bool {
        pinnedAwardIDs.contains(awardID)
    }

    @discardableResult
    func togglePinnedAward(_ awardID: AwardID) -> Bool {
        if let index = pinnedAwardIDs.firstIndex(of: awardID) {
            pinnedAwardIDs.remove(at: index)
        } else {
            guard pinnedAwardIDs.count < Self.maxPinnedAwards else { return false }
            pinnedAwardIDs.append(awardID)
        }
        persistPinnedAwards()
        rebuildAwardsSummary()
        return true
    }

    private func persistPinnedAwards() {
        let key = Self.pinnedAwardsDefaultsKey(for: environment.accountSession.apiKey)
        if pinnedAwardIDs.isEmpty {
            defaults.removeObject(forKey: key)
            return
        }
        if let data = try? JSONEncoder().encode(pinnedAwardIDs) {
            defaults.set(data, forKey: key)
        }
    }

    /// Prunes ONLY pinned IDs that are authoritatively confirmed earned by Torn (`user/honors`,
    /// `user/medals`, or detailed `is_unlocked == true`). Never prunes pins because of missing
    /// catalogs, denied endpoints, or failed reads.
    private func pruneConfirmedEarnedPins() {
        guard !pinnedAwardIDs.isEmpty else { return }
        var confirmedEarned = Set<AwardID>()
        if let userHonors {
            for record in userHonors {
                confirmedEarned.insert(AwardID(kind: .honor, numericID: record.id))
            }
        }
        for detail in userHonorDetails.values where detail.isUnlocked {
            confirmedEarned.insert(AwardID(kind: .honor, numericID: detail.id))
        }
        if let userMedals {
            for record in userMedals {
                confirmedEarned.insert(AwardID(kind: .medal, numericID: record.id))
            }
        }
        for detail in userMedalDetails.values where detail.isUnlocked {
            confirmedEarned.insert(AwardID(kind: .medal, numericID: detail.id))
        }
        guard !confirmedEarned.isEmpty else { return }
        let beforeCount = pinnedAwardIDs.count
        pinnedAwardIDs.removeAll { confirmedEarned.contains($0) }
        if pinnedAwardIDs.count != beforeCount {
            persistPinnedAwards()
        }
    }

    func rebuildAwardsSummary() {
        let hasAnyData = !honorsCatalog.isEmpty
            || !medalsCatalog.isEmpty
            || userHonors != nil
            || userMedals != nil
            || !userHonorDetails.isEmpty
            || !userMedalDetails.isEmpty
            || userMerits != nil
            || userPersonalStats != nil
            || !pinnedAwardIDs.isEmpty
        guard hasAnyData else {
            awardsSummary = nil
            return
        }
        awardsSummary = AwardsProgressEvaluator.evaluate(
            honorsCatalog: honorsCatalog,
            medalsCatalog: medalsCatalog,
            achievedHonors: userHonors,
            achievedMedals: userMedals,
            honorDetails: userHonorDetails,
            medalDetails: userMedalDetails,
            merits: userMerits,
            personalStats: userPersonalStats,
            pinnedIDs: pinnedAwardIDs
        )
    }

    /// Loads authoritative `is_unlocked` and `progress` details for a specific category via
    /// Torn's official `/v2/user/honors?cat=<cat>` and `/v2/user/medals?cat=<cat>` endpoints,
    /// throttled per category to `awardCategoryDetailMinInterval` (900s).
    func loadAwardCategoryDetailsIfNeeded(for category: AwardCategory) {
        guard enabled.contains(.awards),
              environment.canTalkToTorn,
              category != .all else { return }
        let token = generation(for: .awards)
        let resetToken = resetGeneration
        Task { [weak self] in
            guard let self else { return }
            await self.refreshAwardCategoryDetails(for: category, token: token, resetToken: resetToken)
        }
    }

    func refreshAwardCategoryDetails(for category: AwardCategory) async {
        guard enabled.contains(.awards),
              environment.canTalkToTorn,
              category != .all else { return }
        await refreshAwardCategoryDetails(
            for: category,
            token: generation(for: .awards),
            resetToken: resetGeneration
        )
    }

    private func refreshAwardCategoryDetails(for category: AwardCategory, token: UInt, resetToken: UInt) async {
        let honorCats = category.tornHonorCategories
        let medalCats = category.tornMedalCategories
        var updated = false

        for tornCat in honorCats {
            guard isFeatureActive(.awards, token: token, resetToken: resetToken) else { return }
            let cacheKey = "honor:\(tornCat)"
            if let last = awardCategoryDetailsFetchedAt[cacheKey],
               environment.time.now.timeIntervalSince(last) < Self.awardCategoryDetailMinInterval {
                continue
            }
            if let response: UserHonorsDetailedResponse = await request(
                "user.honors",
                feature: .awards,
                query: [URLQueryItem(name: "cat", value: tornCat)]
            ), isFeatureActive(.awards, token: token, resetToken: resetToken) {
                awardCategoryDetailsFetchedAt[cacheKey] = environment.time.now
                for detail in response.honors {
                    userHonorDetails[detail.id] = detail
                }
                updated = true
            }
        }

        for tornCat in medalCats {
            guard isFeatureActive(.awards, token: token, resetToken: resetToken) else { return }
            let cacheKey = "medal:\(tornCat)"
            if let last = awardCategoryDetailsFetchedAt[cacheKey],
               environment.time.now.timeIntervalSince(last) < Self.awardCategoryDetailMinInterval {
                continue
            }
            if let response: UserMedalsDetailedResponse = await request(
                "user.medals",
                feature: .awards,
                query: [URLQueryItem(name: "cat", value: tornCat)]
            ), isFeatureActive(.awards, token: token, resetToken: resetToken) {
                awardCategoryDetailsFetchedAt[cacheKey] = environment.time.now
                for detail in response.medals {
                    userMedalDetails[detail.id] = detail
                }
                updated = true
            }
        }

        guard updated, isFeatureActive(.awards, token: token, resetToken: resetToken) else { return }
        pruneConfirmedEarnedPins()
        rebuildAwardsSummary()
    }

    private func refreshAwards(token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.awards, token: token, resetToken: resetToken) else { return }

        async let honorsCatalogTask: Void = refreshHonorsCatalog(token: token, resetToken: resetToken)
        async let medalsCatalogTask: Void = refreshMedalsCatalog(token: token, resetToken: resetToken)
        async let userHonorsTask: Void = refreshUserHonors(token: token, resetToken: resetToken)
        async let userMedalsTask: Void = refreshUserMedals(token: token, resetToken: resetToken)
        async let userMeritsTask: Void = refreshUserMerits(token: token, resetToken: resetToken)
        async let userPersonalStatsTask: Void = refreshUserPersonalStats(token: token, resetToken: resetToken)
        _ = await (honorsCatalogTask, medalsCatalogTask, userHonorsTask, userMedalsTask, userMeritsTask, userPersonalStatsTask)

        guard isFeatureActive(.awards, token: token, resetToken: resetToken) else { return }
        if !honorsCatalog.isEmpty && !medalsCatalog.isEmpty {
            awardsCatalogLoadedAt = environment.time.now
        }
        pruneConfirmedEarnedPins()
        rebuildAwardsSummary()
    }

    private func refreshHonorsCatalog(token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.awards, token: token, resetToken: resetToken) else { return }
        let identity = environment.accountSession.identity
        guard let result = await concurrencyGate.withPermit({
            guard self.isFeatureActive(.awards, token: token, resetToken: resetToken),
                  self.environment.accountSession.isCurrent(identity) else {
                return nil as AwardsCatalogRefreshResult<[Int: TornHonorDefinition]>?
            }
            return await self.environment.catalogStore.honorsCatalogRefreshingIfNeeded()
        }), let unwrapped = result else { return }
        guard isFeatureActive(.awards, token: token, resetToken: resetToken),
              environment.accountSession.isCurrent(identity) else { return }
        switch unwrapped {
        case .success(let catalog):
            honorsCatalog = catalog
            fetchedAt["torn.honors"] = environment.catalogStore.honorsCatalogFetchedAt ?? environment.time.now
            errors["torn.honors"] = nil
        case .denied(let message, let catalog):
            if !catalog.isEmpty { honorsCatalog = catalog }
            errors["torn.honors"] = message
        case .failed(let catalog):
            if !catalog.isEmpty { honorsCatalog = catalog }
            errors["torn.honors"] = "Could not refresh the honor catalog."
        }
    }

    private func refreshMedalsCatalog(token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.awards, token: token, resetToken: resetToken) else { return }
        let identity = environment.accountSession.identity
        guard let result = await concurrencyGate.withPermit({
            guard self.isFeatureActive(.awards, token: token, resetToken: resetToken),
                  self.environment.accountSession.isCurrent(identity) else {
                return nil as AwardsCatalogRefreshResult<[Int: TornMedalDefinition]>?
            }
            return await self.environment.catalogStore.medalsCatalogRefreshingIfNeeded()
        }), let unwrapped = result else { return }
        guard isFeatureActive(.awards, token: token, resetToken: resetToken),
              environment.accountSession.isCurrent(identity) else { return }
        switch unwrapped {
        case .success(let catalog):
            medalsCatalog = catalog
            fetchedAt["torn.medals"] = environment.catalogStore.medalsCatalogFetchedAt ?? environment.time.now
            errors["torn.medals"] = nil
        case .denied(let message, let catalog):
            if !catalog.isEmpty { medalsCatalog = catalog }
            errors["torn.medals"] = message
        case .failed(let catalog):
            if !catalog.isEmpty { medalsCatalog = catalog }
            errors["torn.medals"] = "Could not refresh the medal catalog."
        }
    }

    private func refreshUserHonors(token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.awards, token: token, resetToken: resetToken),
              environment.requester.isDue("user.honors"),
              let value: UserHonorsResponse = await request("user.honors", feature: .awards),
              isFeatureActive(.awards, token: token, resetToken: resetToken) else { return }
        userHonors = value.honors
        for detail in value.detailed {
            userHonorDetails[detail.id] = detail
        }
    }

    private func refreshUserMedals(token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.awards, token: token, resetToken: resetToken),
              environment.requester.isDue("user.medals"),
              let value: UserMedalsResponse = await request("user.medals", feature: .awards),
              isFeatureActive(.awards, token: token, resetToken: resetToken) else { return }
        userMedals = value.medals
        for detail in value.detailed {
            userMedalDetails[detail.id] = detail
        }
    }

    private func refreshUserMerits(token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.awards, token: token, resetToken: resetToken),
              environment.requester.isDue("user.merits"),
              let value: UserMeritsResponse = await request("user.merits", feature: .awards),
              isFeatureActive(.awards, token: token, resetToken: resetToken) else { return }
        userMerits = value.merits
    }

    private func refreshUserPersonalStats(token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.awards, token: token, resetToken: resetToken),
              environment.requester.isDue("user.personalstats"),
              let value: UserPersonalStatsResponse = await request("user.personalstats", feature: .awards),
              isFeatureActive(.awards, token: token, resetToken: resetToken) else { return }
        userPersonalStats = value.personalstats
    }

    private static let companyAccessDependentEndpointIDs = [
        "company.profile",
        "company.employees",
        "company.stock",
    ]

    private func clearCompanyAccessDependentState() {
        companyProfile = nil
        companyEmployees = []
        companyStock = []
        for id in Self.companyAccessDependentEndpointIDs {
            errors[id] = nil
            notAvailable[id] = nil
            fetchedAt[id] = nil
        }
        environment.requester.makeDue(Self.companyAccessDependentEndpointIDs)
    }

    private func refreshCompany(token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.company, token: token, resetToken: resetToken) else { return }
        let keyInfo = environment.requester.keyInfo
        let canQueryCompany = keyInfo?.access.company == true && keyInfo?.user.companyId != nil

        async let jobPointsTask: Void = refreshJobPoints(token: token, resetToken: resetToken)
        async let workStatsTask: Void = refreshWorkStats(token: token, resetToken: resetToken)
        if canQueryCompany {
            async let profileTask: Void = refreshCompanyProfile(token: token, resetToken: resetToken)
            async let employeesTask: Void = refreshCompanyEmployees(token: token, resetToken: resetToken)
            async let stockTask: Void = refreshCompanyStock(token: token, resetToken: resetToken)
            _ = await (jobPointsTask, workStatsTask, profileTask, employeesTask, stockTask)
        } else {
            // Clear stale director data, errors, and freshness only once live key
            // capabilities confirm missing company access. While capabilities are still
            // loaded from cache, preserve previously loaded state until refresh settles.
            if !environment.requester.isKeyInfoFromCache {
                clearCompanyAccessDependentState()
            }
            _ = await (jobPointsTask, workStatsTask)
        }

        guard isFeatureActive(.company, token: token, resetToken: resetToken) else { return }
        onCompanyDataUpdated?()
    }

    private func refreshJobPoints(token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.company, token: token, resetToken: resetToken),
              environment.requester.isDue("user.jobpoints"),
              let value: JobPointsResponse = await request("user.jobpoints", feature: .company),
              isFeatureActive(.company, token: token, resetToken: resetToken) else { return }
        jobPoints = value.jobpoints
    }

    private func refreshWorkStats(token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.company, token: token, resetToken: resetToken),
              environment.requester.isDue("user.workstats"),
              let value: WorkStatsResponse = await request("user.workstats", feature: .company),
              isFeatureActive(.company, token: token, resetToken: resetToken) else { return }
        workStats = value.workstats
    }

    private func refreshCompanyProfile(token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.company, token: token, resetToken: resetToken),
              environment.requester.isDue("company.profile"),
              let value: CompanyProfileResponse = await request("company.profile", feature: .company),
              isFeatureActive(.company, token: token, resetToken: resetToken) else { return }
        companyProfile = value.company
    }

    private func refreshCompanyEmployees(token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.company, token: token, resetToken: resetToken),
              environment.requester.isDue("company.employees"),
              let value: CompanyEmployeesResponse = await request("company.employees", feature: .company),
              isFeatureActive(.company, token: token, resetToken: resetToken) else { return }
        companyEmployees = value.employees
    }

    private func refreshCompanyStock(token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.company, token: token, resetToken: resetToken),
              environment.requester.isDue("company.stock"),
              let value: CompanyStockResponse = await request("company.stock", feature: .company),
              isFeatureActive(.company, token: token, resetToken: resetToken) else { return }
        companyStock = value.stock
    }

    private func refreshRecruiting(token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.recruiting, token: token, resetToken: resetToken),
              !environment.hasActiveOrganizedCrime,
              environment.requester.isDue("user.recruiting"),
              let value: RecruitingResponse = await request("user.recruiting", feature: .recruiting),
              isFeatureActive(.recruiting, token: token, resetToken: resetToken) else { return }
        if recruiting != value.organizedcrimes {
            recruiting = value.organizedcrimes
        }
        let fresh = newlyAvailable(Set(eligibleSlots.map { "\($0.crime.id):\($0.slot.positionInfo.id)" }), feature: .recruiting)
        if alerts.contains(.recruiting), !fresh.isEmpty {
            environment.alertDispatcher.sendAlert(
                title: "Open OC slots",
                body: "\(fresh.count) new slots meet your CPR filter.",
                type: .ocOpportunity
            )
        }
    }

    private func refreshStocks(token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.stocks, token: token, resetToken: resetToken) else { return }
        async let referencesTask: Void = refreshStockReferences(token: token, resetToken: resetToken)
        async let holdingsTask: Void = refreshUserStocks(token: token, resetToken: resetToken)
        _ = await (referencesTask, holdingsTask)
    }

    private func refreshStockReferences(token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.stocks, token: token, resetToken: resetToken),
              environment.requester.isDue("torn.stocksv2"),
              let value: StockReferencesResponse = await request("torn.stocksv2", feature: .stocks),
              isFeatureActive(.stocks, token: token, resetToken: resetToken) else { return }
        if stockReferences != value.stocks {
            stockReferences = value.stocks
        }
        evaluateStockPriceAlerts(using: value.stocks)
    }

    // MARK: - Stock Price Alerts & Watchlist

    static func pendingBackupTargetFingerprint(for apiKey: String) -> String? {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let digest = SHA256.hash(data: Data(trimmed.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func stockPriceAlertsDefaultsKey(for apiKey: String) -> String {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return stockPriceAlertsKeyPrefix + "default" }
        let digest = SHA256.hash(data: Data(trimmed.utf8))
        let scope = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return stockPriceAlertsKeyPrefix + scope
    }

    /// Loads the rules saved for the current key. Runs again once the Keychain read finishes,
    /// because the key is still empty when the store is created. If an interrupted first-run
    /// backup import was durably bound to this exact account, recovers and consumes it here.
    func reloadStockPriceAlerts() {
        if applyPendingBackupStockPriceAlertsIfNeeded() {
            return
        }
        let saved = Self.loadStockPriceAlerts(from: defaults, accountKey: environment.accountSession.apiKey)
        stockPriceAlertsUnreadable = saved == nil
        stockPriceAlerts = saved ?? [:]
    }

    /// Durably binds an unbound first-run pending import to the explicitly confirmed target
    /// account's fingerprint before Keychain persistence runs.
    func bindPendingBackupStockPriceAlerts(toAPIKey apiKey: String) -> PendingBackupBindingResult {
        guard !pendingBackupStockPriceAlerts.isEmpty,
              pendingBackupStockPriceAlertsTargetFingerprint == nil else {
            return .notNeeded
        }
        guard let fingerprint = Self.pendingBackupTargetFingerprint(for: apiKey),
              let recordData = Self.encodePendingBackupRecord(
                  rules: pendingBackupStockPriceAlerts,
                  targetFingerprint: fingerprint
              ) else {
            return .failed
        }
        guard pendingBackupStore.save(recordData) else {
            return .failed
        }
        pendingBackupStockPriceAlertsTargetFingerprint = fingerprint
        pendingBackupGeneration &+= 1
        return .bound(generation: pendingBackupGeneration)
    }

    /// Asynchronously durably binds an unbound first-run pending import off `@MainActor`
    /// before Keychain persistence runs, revalidating `pendingBackupGeneration` upon completion.
    func bindPendingBackupStockPriceAlertsAsync(toAPIKey apiKey: String) async -> PendingBackupBindingResult {
        guard !pendingBackupStockPriceAlerts.isEmpty,
              pendingBackupStockPriceAlertsTargetFingerprint == nil else {
            return .notNeeded
        }
        let expectedGeneration = pendingBackupGeneration
        let rulesSnapshot = pendingBackupStockPriceAlerts
        guard let fingerprint = Self.pendingBackupTargetFingerprint(for: apiKey),
              let recordData = Self.encodePendingBackupRecord(
                  rules: rulesSnapshot,
                  targetFingerprint: fingerprint
              ) else {
            return .failed
        }
        let saved = await pendingBackupStore.saveAsync(recordData)
        guard saved,
              pendingBackupGeneration == expectedGeneration,
              pendingBackupStockPriceAlertsTargetFingerprint == nil,
              !pendingBackupStockPriceAlerts.isEmpty else {
            return .failed
        }
        pendingBackupStockPriceAlertsTargetFingerprint = fingerprint
        pendingBackupGeneration &+= 1
        return .bound(generation: pendingBackupGeneration)
    }

    func clearPendingBackupStockPriceAlertsTargetBinding(expectedGeneration: UInt? = nil) {
        if let expectedGeneration, pendingBackupGeneration != expectedGeneration {
            return
        }
        guard !pendingBackupStockPriceAlerts.isEmpty else {
            clearPendingBackupStockPriceAlerts()
            return
        }
        guard let recordData = Self.encodePendingBackupRecord(
            rules: pendingBackupStockPriceAlerts,
            targetFingerprint: nil
        ), pendingBackupStore.save(recordData) else {
            return
        }
        pendingBackupStockPriceAlertsTargetFingerprint = nil
        pendingBackupGeneration &+= 1
    }

    func clearPendingBackupStockPriceAlertsTargetBindingAsync(expectedGeneration: UInt? = nil) async {
        if let expectedGeneration, pendingBackupGeneration != expectedGeneration {
            return
        }
        guard !pendingBackupStockPriceAlerts.isEmpty else {
            clearPendingBackupStockPriceAlerts()
            return
        }
        let rulesSnapshot = pendingBackupStockPriceAlerts
        let beforeSaveGeneration = pendingBackupGeneration
        guard let recordData = Self.encodePendingBackupRecord(
            rules: rulesSnapshot,
            targetFingerprint: nil
        ) else {
            return
        }
        let saved = await pendingBackupStore.saveAsync(recordData)
        guard saved, pendingBackupGeneration == beforeSaveGeneration else { return }
        pendingBackupStockPriceAlertsTargetFingerprint = nil
        pendingBackupGeneration &+= 1
    }

    func clearPendingBackupStockPriceAlerts() {
        pendingBackupStockPriceAlerts = [:]
        pendingBackupStockPriceAlertsTargetFingerprint = nil
        pendingBackupGeneration &+= 1
        discardPendingBackupRecord()
    }

    /// A record that cannot be deleted is emptied, so it can never be applied a second time
    /// over changes made since.
    private func discardPendingBackupRecord() {
        if !pendingBackupStore.delete() {
            _ = pendingBackupStore.save(Data())
        }
    }

    /// Consumes stock-price alert rules deferred during a first-run backup restore and persists
    /// them under the active account's scoped namespace. A record bound to another account is
    /// discarded. An unbound record with an active key comes from a restore made while the
    /// saved key could not be read, so it belongs to that key.
    @discardableResult
    func applyPendingBackupStockPriceAlertsIfNeeded(expectedGeneration: UInt? = nil) -> Bool {
        if let expectedGeneration, pendingBackupGeneration != expectedGeneration {
            return false
        }
        let activeAPIKey = environment.accountSession.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let activeFingerprint = Self.pendingBackupTargetFingerprint(for: activeAPIKey) else {
            return false
        }
        guard !pendingBackupStockPriceAlerts.isEmpty else {
            clearPendingBackupStockPriceAlerts()
            return false
        }
        if let target = pendingBackupStockPriceAlertsTargetFingerprint, target != activeFingerprint {
            clearPendingBackupStockPriceAlerts()
            return false
        }

        let rulesToApply = pendingBackupStockPriceAlerts
        let sorted = rulesToApply.values.sorted { $0.stockId < $1.stockId }
        guard let encoded = try? JSONEncoder().encode(sorted) else { return false }

        let activeKey = Self.stockPriceAlertsDefaultsKey(for: activeAPIKey)
        defaults.set(encoded, forKey: activeKey)
        guard UserDefaults.backupValuesEqual(defaults.object(forKey: activeKey), encoded) else {
            return false
        }

        stockPriceAlertsUnreadable = false
        stockPriceAlerts = rulesToApply
        clearPendingBackupStockPriceAlerts()
        return true
    }

    private static func encodePendingBackupRecord(
        rules: [Int: StockPriceAlertRule],
        targetFingerprint: String?
    ) -> Data? {
        let sorted = rules.values.sorted { $0.stockId < $1.stockId }
        guard !sorted.isEmpty else { return nil }
        let record = PendingBackupStockPriceAlertsRecord(
            rules: sorted,
            targetFingerprint: targetFingerprint
        )
        return try? JSONEncoder().encode(record)
    }

    private static func loadPendingBackupStockPriceAlerts(
        from store: any PendingBackupStockAlertsStoring
    ) -> (rules: [Int: StockPriceAlertRule], targetFingerprint: String?) {
        guard let data = store.load(),
              let record = try? JSONDecoder().decode(PendingBackupStockPriceAlertsRecord.self, from: data) else {
            return ([:], nil)
        }
        var rules: [Int: StockPriceAlertRule] = [:]
        for rule in record.rules {
            guard rule.stockId > 0, rule.hasAnyTarget || rule.isWatched else { continue }
            rules[rule.stockId] = rule
        }
        guard !rules.isEmpty else {
            _ = store.delete()
            return ([:], nil)
        }
        let fingerprint = record.targetFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (rules, fingerprint?.isEmpty == false ? fingerprint : nil)
    }

    /// `nil` when a saved blob exists but cannot be decoded.
    private static func loadStockPriceAlerts(
        from defaults: UserDefaults,
        accountKey: String
    ) -> [Int: StockPriceAlertRule]? {
        let key = stockPriceAlertsDefaultsKey(for: accountKey)
        guard let data = defaults.data(forKey: key) else { return [:] }
        guard let decoded = try? JSONDecoder().decode([LossyStockPriceAlertRule].self, from: data) else {
            backUpStockPriceAlerts(data, forKey: key, in: defaults)
            return nil
        }
        // A single rule that does not decode is dropped here, and the next save would lose it.
        if decoded.contains(where: { $0.value == nil }) {
            backUpStockPriceAlerts(data, forKey: key, in: defaults)
        }
        var rules: [Int: StockPriceAlertRule] = [:]
        for entry in decoded {
            guard let rule = entry.value, rule.hasAnyTarget || rule.isWatched else { continue }
            rules[rule.stockId] = rule
        }
        return rules
    }

    /// Copies bytes that could not be fully read to the first free `.unreadable` slot. A backup is
    /// never overwritten: a later, already reduced list must not replace the one that still has
    /// every rule.
    private static func backUpStockPriceAlerts(_ data: Data, forKey key: String, in defaults: UserDefaults) {
        var slot = "\(key).unreadable"
        var number = 1
        while let existing = defaults.data(forKey: slot) {
            guard existing != data else { return }
            number += 1
            slot = "\(key).unreadable.\(number)"
        }
        defaults.set(data, forKey: slot)
    }

    private func persistStockPriceAlerts() {
        // Never overwrite an unreadable blob during background saves; explicit user edits clear the guard first.
        guard !stockPriceAlertsUnreadable else { return }
        let key = Self.stockPriceAlertsDefaultsKey(for: environment.accountSession.apiKey)
        let sorted = stockPriceAlerts.values.sorted { $0.stockId < $1.stockId }
        if sorted.isEmpty {
            defaults.removeObject(forKey: key)
            return
        }
        if let data = try? JSONEncoder().encode(sorted) {
            defaults.set(data, forKey: key)
        }
    }

    private func persistStockPriceAlertsAfterUserEdit() {
        stockPriceAlertsUnreadable = false
        persistStockPriceAlerts()
    }

    func stockPriceAlertRule(for stockId: Int) -> StockPriceAlertRule? {
        stockPriceAlerts[stockId]
    }

    /// Whether at least one enabled stock price alert rule has a configured buy-below or sell-above target.
    var hasConfiguredStockPriceTargets: Bool {
        stockPriceAlerts.values.contains { $0.isEnabled && $0.hasAnyTarget }
    }

    /// Watched stock rules excluding any stocks currently owned by the player.
    func watchedStockRules(excluding ownedStockIDs: Set<Int>) -> [StockPriceAlertRule] {
        stockPriceAlerts.values
            .filter { $0.isWatched && !ownedStockIDs.contains($0.stockId) }
            .sorted { lhs, rhs in
                let lhsCode = (stockReferenceByID[lhs.stockId]?.acronym ?? lhs.acronym ?? "").uppercased()
                let rhsCode = (stockReferenceByID[rhs.stockId]?.acronym ?? rhs.acronym ?? "").uppercased()
                if lhsCode != rhsCode { return lhsCode < rhsCode }
                return lhs.stockId < rhs.stockId
            }
    }

    /// Sets or updates buy-below and sell-above targets for a stock.
    /// Editing a direction re-arms that direction so the new threshold can fire on crossing.
    func setStockPriceAlert(
        stockId: Int,
        acronym: String? = nil,
        name: String? = nil,
        priceFalls: Double?,
        priceReaches: Double?,
        isEnabled: Bool = true,
        isWatched: Bool? = nil
    ) {
        guard stockId > 0 else { return }
        let existing = stockPriceAlerts[stockId]
        let resolvedWatched = isWatched ?? existing?.isWatched ?? false
        let resolvedAcronym = acronym ?? stockReferenceByID[stockId]?.acronym ?? existing?.acronym
        let resolvedName = name ?? stockReferenceByID[stockId]?.name ?? existing?.name

        var updated = StockPriceAlertRule(
            stockId: stockId,
            acronym: resolvedAcronym,
            name: resolvedName,
            priceFalls: priceFalls,
            priceReaches: priceReaches,
            isEnabled: isEnabled,
            isWatched: resolvedWatched,
            fallsTriggered: existing?.fallsTriggered ?? false,
            reachesTriggered: existing?.reachesTriggered ?? false,
            lastTriggeredFallsAt: existing?.lastTriggeredFallsAt,
            lastTriggeredReachesAt: existing?.lastTriggeredReachesAt
        )

        let wasDisabled = existing?.isEnabled == false && isEnabled
        if updated.priceFalls != existing?.priceFalls || wasDisabled {
            updated.fallsTriggered = false
            updated.lastTriggeredFallsAt = nil
        }
        if updated.priceReaches != existing?.priceReaches || wasDisabled {
            updated.reachesTriggered = false
            updated.lastTriggeredReachesAt = nil
        }

        if !updated.hasAnyTarget && !updated.isWatched {
            guard existing != nil else { return }
            stockPriceAlerts.removeValue(forKey: stockId)
        } else {
            stockPriceAlerts[stockId] = updated
        }
        persistStockPriceAlertsAfterUserEdit()
    }

    /// Clears buy-below and sell-above targets for a stock, removing the rule unless it is watched.
    func clearStockPriceTargets(stockId: Int) {
        guard var rule = stockPriceAlerts[stockId] else { return }
        if rule.isWatched {
            rule.priceFalls = nil
            rule.priceReaches = nil
            rule.fallsTriggered = false
            rule.reachesTriggered = false
            rule.lastTriggeredFallsAt = nil
            rule.lastTriggeredReachesAt = nil
            stockPriceAlerts[stockId] = rule
        } else {
            stockPriceAlerts.removeValue(forKey: stockId)
        }
        persistStockPriceAlertsAfterUserEdit()
    }

    /// Adds an unowned stock to the Watched stocks list with optional buy-below / sell-above targets.
    func watchStock(
        stockId: Int,
        acronym: String?,
        name: String?,
        priceFalls: Double? = nil,
        priceReaches: Double? = nil
    ) {
        setStockPriceAlert(
            stockId: stockId,
            acronym: acronym,
            name: name,
            priceFalls: priceFalls,
            priceReaches: priceReaches,
            isEnabled: true,
            isWatched: true
        )
    }

    /// Removes a stock from the Watched stocks list and clears its unowned alert rule.
    func unwatchStock(stockId: Int) {
        guard stockPriceAlerts.removeValue(forKey: stockId) != nil else { return }
        persistStockPriceAlertsAfterUserEdit()
    }

    /// Restores a previously captured stock price alert rule (e.g. after Undo),
    /// preserving its watched status, targets, and trigger history.
    ///
    /// Returns `true` if the rule was restored, or `false` if the rule was invalid or the
    /// stock's current rule has already changed (e.g. edited or re-added after clearing/removing),
    /// preventing silent overwrites of newer alerts.
    @discardableResult
    func restoreStockPriceAlert(
        _ rule: StockPriceAlertRule,
        expectingRemoved: Bool = false
    ) -> Bool {
        guard rule.stockId > 0, rule.hasAnyTarget || rule.isWatched else { return false }
        let current = stockPriceAlerts[rule.stockId]
        if expectingRemoved || !rule.isWatched {
            guard current == nil else { return false }
        } else {
            guard let current, current.isWatched, !current.hasAnyTarget else { return false }
        }
        stockPriceAlerts[rule.stockId] = rule
        persistStockPriceAlertsAfterUserEdit()
        return true
    }

    /// Searches loaded `stockReferences` by acronym or name, prioritizing acronym prefix matches.
    func searchStockReferences(
        query: String,
        excluding excludedIDs: Set<Int> = [],
        limit: Int = 6
    ) -> [StockReferenceV2] {
        let cap = max(0, limit)
        guard cap > 0 else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let eligible = stockReferences.filter { !excludedIDs.contains($0.id) }
        if trimmed.isEmpty {
            return Array(eligible.sorted { $0.acronym.localizedCaseInsensitiveCompare($1.acronym) == .orderedAscending }.prefix(cap))
        }
        let lowered = trimmed.lowercased()
        let matches = eligible.filter {
            $0.acronym.lowercased().contains(lowered) || $0.name.lowercased().contains(lowered)
        }
        let ranked = matches.sorted { lhs, rhs in
            let lhsAcronymExact = lhs.acronym.lowercased() == lowered
            let rhsAcronymExact = rhs.acronym.lowercased() == lowered
            if lhsAcronymExact != rhsAcronymExact { return lhsAcronymExact }
            let lhsAcronymPrefix = lhs.acronym.lowercased().hasPrefix(lowered)
            let rhsAcronymPrefix = rhs.acronym.lowercased().hasPrefix(lowered)
            if lhsAcronymPrefix != rhsAcronymPrefix { return lhsAcronymPrefix }
            return lhs.acronym.localizedCaseInsensitiveCompare(rhs.acronym) == .orderedAscending
        }
        return Array(ranked.prefix(cap))
    }

    /// Evaluates all persisted stock price alert rules against the latest `torn/stocks` snapshot.
    /// Dispatches a single `.stockPriceAlert` notification (individual or batched summary) when
    /// one or more armed thresholds are crossed.
    @discardableResult
    func evaluateStockPriceAlerts(using references: [StockReferenceV2]) -> [StockPriceAlertTrigger] {
        guard !stockPriceAlerts.isEmpty, !references.isEmpty else { return [] }
        let byID = Dictionary(references.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let now = environment.time.now
        var triggers: [StockPriceAlertTrigger] = []
        var anyChanged = false

        for stockId in stockPriceAlerts.keys.sorted() {
            guard var rule = stockPriceAlerts[stockId],
                  let reference = byID[stockId] else { continue }
            let (fired, changed) = rule.evaluate(
                currentPrice: reference.market.price,
                acronym: reference.acronym,
                name: reference.name,
                at: now
            )
            if changed {
                stockPriceAlerts[stockId] = rule
                anyChanged = true
            }
            triggers.append(contentsOf: fired)
        }

        if anyChanged {
            persistStockPriceAlerts()
        }

        if let banner = StockPriceAlertBatchFormatter.notification(for: triggers) {
            environment.alertDispatcher.sendAlert(
                title: banner.title,
                body: banner.body,
                type: .stockPriceAlert
            )
        }
        return triggers
    }

    private func refreshUserStocks(token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.stocks, token: token, resetToken: resetToken),
              environment.requester.isDue("user.stocksv2"),
              let value: StocksV2Response = await request("user.stocksv2", feature: .stocks),
              isFeatureActive(.stocks, token: token, resetToken: resetToken) else { return }
        if stocks != value.stocks {
            stocks = value.stocks
        }
        let fresh = newlyAvailable(Set(stocks.filter { $0.bonus.available }.map { String($0.id) }), feature: .stocks)
        if alerts.contains(.stocks), !fresh.isEmpty {
            environment.alertDispatcher.sendAlert(
                title: "Stock bonus ready",
                body: "\(fresh.count) stock bonuses can be collected in Torn.",
                type: .stockBonus
            )
        }
    }

    private func refreshCompetition(token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.competition, token: token, resetToken: resetToken) else { return }
        async let statusAndElimination: Void = refreshCompetitionStatusAndElimination(token: token, resetToken: resetToken)
        async let calendar: Void = refreshCalendars(resetToken: resetToken)
        _ = await (statusAndElimination, calendar)
    }

    /// Refreshes `torn.calendar` and `user.calendar` on their 6-hour cadence independently of
    /// the opt-in `.competition` module so every account gets calendar alerts and Next Up timers.
    func refreshCalendar() async {
        guard environment.canTalkToTorn else { return }
        await refreshCalendars(resetToken: resetGeneration)
    }

    /// Requests both calendars together but always applies the personal start time first, so an
    /// event is never published (and its alerts never scheduled) with the 00:00 TCT fallback
    /// just because `torn.calendar` answered sooner.
    private func refreshCalendars(resetToken: UInt) async {
        async let tornCalendar = fetchTornCalendar(resetToken: resetToken)
        async let userCalendar = fetchUserCalendar(resetToken: resetToken)
        let (torn, user) = await (tornCalendar, userCalendar)
        guard !Task.isCancelled, resetGeneration == resetToken else { return }
        if let user { applyUserCalendar(user) }
        if let torn { applyTornCalendar(torn) }
    }

    private func refreshCompetitionStatusAndElimination(token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.competition, token: token, resetToken: resetToken) else { return }
        // Elimination changes by the minute; other competitions slowly; none rarely.
        let cadence: TimeInterval = competition.map { $0.isElimination ? 60 : 300 } ?? 3600
        let competitionDue = environment.requester.isDue("user.competition", every: cadence)
        let eliminationDue = environment.requester.isDue("torn.elimination")

        if competition?.isElimination == true, competitionDue, eliminationDue {
            async let competitionResponse: CompetitionResponse? = request("user.competition", feature: .competition)
            async let eliminationResponse: EliminationResponse? = request("torn.elimination", feature: .competition)
            let (competitionValue, eliminationValue) = await (competitionResponse, eliminationResponse)
            guard isFeatureActive(.competition, token: token, resetToken: resetToken) else { return }
            applyCompetitionStatus(competitionValue)
            applyEliminationStandings(eliminationValue)
            return
        }

        if competitionDue {
            let value: CompetitionResponse? = await request("user.competition", feature: .competition)
            guard isFeatureActive(.competition, token: token, resetToken: resetToken) else { return }
            applyCompetitionStatus(value)
        }
        if isFeatureActive(.competition, token: token, resetToken: resetToken),
           competition?.isElimination == true,
           environment.requester.isDue("torn.elimination") {
            let value: EliminationResponse? = await request("torn.elimination", feature: .competition)
            guard isFeatureActive(.competition, token: token, resetToken: resetToken) else { return }
            applyEliminationStandings(value)
        }
    }

    private func applyCompetitionStatus(_ value: CompetitionResponse?) {
        if let value {
            if competition != value.competition {
                competition = value.competition
            }
            if competition?.isElimination != true, !teams.isEmpty {
                teams = []
            }
        } else if notAvailable["user.competition"] == Self.noCompetitionCode {
            if competition != nil {
                competition = nil
            }
            if !teams.isEmpty {
                teams = []
            }
        }
    }

    private func applyEliminationStandings(_ value: EliminationResponse?) {
        if let value {
            if competition?.isElimination == true {
                let sortedTeams = value.elimination.sorted { $0.position < $1.position }
                if teams != sortedTeams {
                    teams = sortedTeams
                }
            }
        } else if notAvailable["torn.elimination"] == Self.noCompetitionCode {
            if competition != nil {
                competition = nil
            }
            if !teams.isEmpty {
                teams = []
            }
        }
    }

    private func fetchTornCalendar(resetToken: UInt) async -> TornCalendarResponse? {
        guard !Task.isCancelled,
              resetGeneration == resetToken,
              environment.canTalkToTorn,
              environment.requester.isDue("torn.calendar") else { return nil }
        return await request("torn.calendar")
    }

    private func applyTornCalendar(_ value: TornCalendarResponse) {
        let becameLoaded = !hasLoadedCalendar
        hasLoadedCalendar = true
        let updated = value.calendar.competitions.map { (activity: $0, isCompetition: true) }
            + value.calendar.events.map { (activity: $0, isCompetition: false) }
        if !calendarActivities.elementsEqual(updated, by: { $0.activity == $1.activity && $0.isCompetition == $1.isCompetition }) {
            calendarActivities = updated
        } else if becameLoaded {
            onCalendarEntriesUpdated?()
        }
    }

    private func fetchUserCalendar(resetToken: UInt) async -> UserCalendarResponse? {
        // Optional: without it non-fixed events just keep the 00:00 TCT start.
        guard !Task.isCancelled,
              resetGeneration == resetToken,
              environment.canTalkToTorn,
              environment.requester.isDue("user.calendar") else { return nil }
        return await request("user.calendar")
    }

    private func applyUserCalendar(_ value: UserCalendarResponse) {
        if calendarStartTime != value.calendar.startTime {
            calendarStartTime = value.calendar.startTime
        }
    }

    private func refreshTrades(token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.trades, token: token, resetToken: resetToken),
              environment.requester.isDue("user.trades"),
              let value: TradesResponse = await request("user.trades", feature: .trades),
              isFeatureActive(.trades, token: token, resetToken: resetToken) else { return }
        if alerts.contains(.trades) {
            let snapshot = Self.tradesSnapshotDigest(for: value.trades)
            if environment.alertDispatcher.hasSnapshotChanged(snapshot, forKey: AlertKey.companionTrades) {
                environment.alertDispatcher.sendAlert(
                    title: "Trades changed",
                    body: "Your active trades have changed. Open Torn to review them.",
                    type: .tradeChanged
                )
            }
        }
        if trades != value.trades {
            trades = value.trades
            if !tradeDetails.isEmpty {
                tradeDetails = [:] // Details are point-in-time; refetch after trade changes.
            }
        }
    }

    private static func tradesSnapshotDigest(for trades: [TradeV2]) -> String {
        let byID = Dictionary(trades.map { ($0.id, $0.signature) }, uniquingKeysWith: { _, new in new })
        var hasher = SHA256()
        for (id, signature) in byID.sorted(by: { $0.key < $1.key }) {
            let entry = "\(id):\(signature.utf8.count):\(signature)\n"
            hasher.update(data: Data(entry.utf8))
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func refreshShopsFeature(token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.shops, token: token, resetToken: resetToken),
              shopsLoadedAt.map({ environment.time.now.timeIntervalSince($0) >= ReferenceCatalogStore.itemCatalogMaxAge }) ?? true else { return }
        await refreshShops(isActive: { self.isFeatureActive(.shops, token: token, resetToken: resetToken) })
    }

    /// Builds a lowercased, country-bucketed search index from `shops`, preserving item order,
    /// skipping items without shops, and deduplicating repeated countries per item.
    /// `nonisolated` so `refreshShops` builds the index off `@MainActor`.
    nonisolated static func buildShopSearchIndex(from shops: [ShopItem]) -> ShopSearchIndex {
        var allEntries: [ShopSearchIndexEntry] = []
        allEntries.reserveCapacity(shops.count)
        var entriesByCountry: [String: [ShopSearchIndexEntry]] = [:]

        for item in shops {
            guard !item.value.shops.isEmpty else { continue }
            let entry = ShopSearchIndexEntry(
                item: item,
                lowered: item.name.lowercased(),
                isASCII: item.name.utf8.allSatisfy { $0 < 0x80 }
            )
            allEntries.append(entry)

            if item.value.shops.count == 1 {
                entriesByCountry[item.value.shops[0].country, default: []].append(entry)
            } else {
                var seenCountries = Set<String>()
                for shop in item.value.shops where seenCountries.insert(shop.country).inserted {
                    entriesByCountry[shop.country, default: []].append(entry)
                }
            }
        }

        return ShopSearchIndex(allEntries: allEntries, entriesByCountry: entriesByCountry)
    }

    private func installShops(_ value: [ShopItem], searchIndex: ShopSearchIndex) {
        shops = value
        shopSearchIndex = searchIndex
        shopSearchIndexDirty = false
    }

    /// Rebuilds the shop search index synchronously. Called lazily on the first `searchShops`
    /// call after a direct `shops` assignment.
    func rebuildShopSearchIndex() {
        shopSearchIndex = Self.buildShopSearchIndex(from: shops)
        shopSearchIndexDirty = false
    }

    /// Searches `shops` using the prebuilt lowercased, country-bucketed index, returning at most
    /// `limit` items while preserving the exact `totalCount` and original item order.
    func searchShops(query: String, country: String? = nil, limit: Int) -> ShopSearchResult {
        if shopSearchIndexDirty, !shops.isEmpty {
            rebuildShopSearchIndex()
        }

        let candidates: [ShopSearchIndexEntry]
        if let country {
            candidates = shopSearchIndex.entriesByCountry[country] ?? []
        } else {
            candidates = shopSearchIndex.allEntries
        }
        guard !candidates.isEmpty else { return .empty }

        let cap = max(0, limit)
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedQuery.isEmpty {
            let items = cap > 0 ? candidates.prefix(cap).map(\.item) : []
            return ShopSearchResult(items: items, totalCount: candidates.count)
        }

        let queryIsASCII = trimmedQuery.utf8.allSatisfy { $0 < 0x80 }
        let needleBytes = queryIsASCII ? Array(trimmedQuery.lowercased().utf8) : []

        var items: [ShopItem] = []
        items.reserveCapacity(min(cap, candidates.count))
        var totalCount = 0

        for entry in candidates {
            let matched: Bool
            if queryIsASCII && entry.isASCII {
                matched = ReferenceCatalogStore.utf8Contains(entry.lowered, needle: needleBytes)
            } else {
                matched = entry.item.name.localizedCaseInsensitiveContains(trimmedQuery)
            }
            if matched {
                totalCount += 1
                if items.count < cap {
                    items.append(entry.item)
                }
            }
        }

        return ShopSearchResult(items: items, totalCount: totalCount)
    }

    /// The shop module reads the same public catalogue (and cache) as item-name search,
    /// so a fresh catalogue never costs a second full download.
    private func refreshShops(isActive: () -> Bool) async {
        let identity = environment.accountSession.identity
        shopsLoadedAt = environment.time.now
        guard let wrappedResult = await concurrencyGate.withPermit({
            guard isActive(), self.environment.accountSession.isCurrent(identity) else { return nil as ShopCatalogRefreshResult? }
            return await self.environment.catalogStore.shopCatalogRefreshingIfNeeded()
        }), let result = wrappedResult else { return }
        guard isActive(), environment.accountSession.isCurrent(identity) else { return }
        let value: [ShopItem]
        switch result {
        case .success(let items), .pending(let items), .denied(_, let items), .failed(let items):
            value = items
        }
        let searchIndex: ShopSearchIndex
        if value.isEmpty {
            searchIndex = .empty
        } else {
            searchIndex = await Task.detached(priority: .utility) {
                Self.buildShopSearchIndex(from: value)
            }.value
        }
        guard isActive(), environment.accountSession.isCurrent(identity) else { return }
        switch result {
        case .success:
            installShops(value, searchIndex: searchIndex)
            fetchedAt["torn.items"] = environment.time.now
            errors["torn.items"] = nil
        case .pending:
            installShops(value, searchIndex: searchIndex)
            // Ask again next tick, so the module notices when the shared request lands.
            shopsLoadedAt = nil
        case .denied(let message, _):
            installShops(value, searchIndex: searchIndex)
            errors["torn.items"] = message
            shopsLoadedAt = nil
        case .failed:
            installShops(value, searchIndex: searchIndex)
            errors["torn.items"] = "Could not refresh the item catalog. Previous shop data may be out of date."
            shopsLoadedAt = nil
        }
    }

    private func rebuildCalendarEntries() {
        let updated: [CalendarEntry]
        if calendarActivities.isEmpty {
            updated = []
        } else {
            let offset = CalendarEntry.offset(from: calendarStartTime)
            updated = calendarActivities.map {
                CalendarEntry($0.activity, isCompetition: $0.isCompetition, personalOffset: offset)
            }
        }
        guard calendarEntries != updated else { return }
        calendarEntries = updated
        calendarVersion &+= 1
        onCalendarEntriesUpdated?()
    }

    func request<Value: Decodable>(_ id: String, feature: Feature? = nil, query: [URLQueryItem] = []) async -> Value? {
        await loadDecodable(id, feature: feature, extraQuery: query)
    }

    private func loadDecodable<Value: Decodable>(_ id: String, to: Int? = nil, parameter: Int? = nil,
                                                 feature: Feature? = nil,
                                                 extraQuery: [URLQueryItem] = []) async -> Value? {
        await performLoad(id, to: to, parameter: parameter, feature: feature, extraQuery: extraQuery) { requester, query in
            await requester.fetchDecodable(id, as: Value.self, parameter: parameter, query: query)
        }
    }

    private func load<Value>(_ id: String, to: Int? = nil, parameter: Int? = nil,
                             feature: Feature? = nil,
                             extraQuery: [URLQueryItem] = [],
                             parse: @escaping @Sendable (Data, [String: Any]) -> Value?) async -> Value? {
        await performLoad(id, to: to, parameter: parameter, feature: feature, extraQuery: extraQuery) { requester, query in
            await requester.fetch(id, parameter: parameter, query: query, decode: parse)
        }
    }

    private func performLoad<Value>(_ id: String, to: Int? = nil, parameter: Int? = nil,
                                    feature: Feature? = nil,
                                    extraQuery: [URLQueryItem] = [],
                                    execute: @MainActor (TornRequester, [URLQueryItem]) async -> TornFetch<Value>) async -> Value? {
        let requester = environment.requester
        guard !Task.isCancelled, !requester.isInFlight(id) else { return nil }
        guard !environment.accountSession.apiKey.isEmpty, !environment.accountSession.isHalted else {
            errors[id] = "Connect a valid API key in Settings to load this data."
            return nil
        }
        guard environment.connectivity.isConnected else {
            errors[id] = "No internet connection. Reconnect and try again."
            return nil
        }
        if let denial = requester.denial(id) {
            errors[id] = denial.userExplanation
            return nil
        }
        guard requester.url(id, parameter: parameter) != nil else {
            errors[id] = "This data is unavailable with your current API key. Check Settings."
            return nil
        }
        let resolvedFeature = feature ?? Feature.forEndpoint(id)
        let resetToken = resetGeneration
        let featureToken = resolvedFeature.map { generation(for: $0) }
        let query = (to.map { [URLQueryItem(name: "to", value: String($0))] } ?? []) + extraQuery
        guard let result: TornFetch<Value> = await concurrencyGate.withPermit({
            guard !Task.isCancelled, !requester.isInFlight(id) else { return .superseded }
            guard self.resetGeneration == resetToken else { return .superseded }
            if let resolvedFeature, self.generation(for: resolvedFeature) != featureToken { return .superseded }
            return await execute(requester, query)
        }) else { return nil }
        guard resetGeneration == resetToken else { return nil }
        if let resolvedFeature, generation(for: resolvedFeature) != featureToken { return nil }
        switch result {
        case .loaded(let value):
            fetchedAt[id] = environment.time.now
            errors[id] = nil
            notAvailable[id] = nil
            return value
        case .nothingToServe(let code):
            errors[id] = nil
            notAvailable[id] = code
            fetchedAt[id] = environment.time.now
            return nil
        case .failed(let failure):
            errors[id] = failure.userMessage
            return nil
        case .skipped, .superseded:
            return nil
        }
    }

    func loadTrade(_ tradeID: Int) async {
        guard enabled.contains(.trades) else { return }
        guard let detail: TradeDetailResponse = await loadDecodable("user.trade", parameter: tradeID, feature: .trades) else { return }
        guard detail.trade.id == tradeID else { errors["user.trade"] = "Unexpected trade returned by Torn."; return }
        tradeDetails[tradeID] = detail.trade.items
    }

    func loadWarfare(_ category: WarfareCategory, more: Bool = false) async {
        let id = category.endpointID
        let cursor = more ? nextWarPage[category] : nil
        if more && cursor == nil { return }
        guard let page: WarfarePage = await load(id, to: cursor, parse: { _, json in
            WarfarePage.parse(json, category: category)
        }) else { return }
        var seen = Set<Int>()
        let combined = (more ? warfare[category] ?? [] : []) + page.entries
        warfare[category] = combined.filter { seen.insert($0.id).inserted }
        // Stop broken or repeating pagination instead of issuing the same request forever.
        nextWarPage[category] = page.nextTo == cursor ? nil : page.nextTo
    }
}
