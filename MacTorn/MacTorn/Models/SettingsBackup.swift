import Foundation

/// Errors thrown while validating, decoding, reading, writing, or applying a settings backup.
/// Error descriptions never include Keychain secrets or API key values.
enum SettingsBackupError: Error, Equatable, LocalizedError, Sendable {
    case fileTooLarge(bytes: Int, maxBytes: Int)
    case emptyFile
    case invalidUTF8
    case invalidJSON
    case noSettingsSections
    case containsAPIKey
    case missingSchemaVersion
    case unsupportedSchemaVersion(found: Int, maxSupported: Int)
    case fileReadFailed(String)
    case fileWriteFailed(String)
    case persistenceFailed(String)
    case rollbackFailed(step: String, failedRollbackSteps: [String])

    var errorDescription: String? {
        switch self {
        case .fileTooLarge(_, let maxBytes):
            let maxMB = max(1, maxBytes / (1024 * 1024))
            return "Backup file exceeds the \(maxMB) MB size limit."
        case .emptyFile:
            return "Backup file is empty."
        case .invalidUTF8:
            return "Backup file is not valid UTF-8 text."
        case .invalidJSON:
            return "Backup file is not valid MacTorn JSON."
        case .noSettingsSections:
            return "Backup file contains no settings to import."
        case .containsAPIKey:
            return "A setting, such as a quick link, contains your API key. Remove it before exporting."
        case .missingSchemaVersion:
            return "Backup file is missing a valid schemaVersion field."
        case .unsupportedSchemaVersion(let found, let maxSupported):
            return "Backup schema version \(found) is not supported by this version of MacTorn (max supported: v\(maxSupported))."
        case .fileReadFailed(let detail):
            return "Could not read backup file: \(detail)"
        case .fileWriteFailed(let detail):
            return "Could not save backup file: \(detail)"
        case .persistenceFailed(let step):
            return "Could not apply \(step). Your previous settings have been restored."
        case .rollbackFailed(let step, let failedRollbackSteps):
            let failedSummary = failedRollbackSteps.joined(separator: ", ")
            return "Could not apply \(step), and rollback could not restore \(failedSummary)."
        }
    }
}

/// Versioned snapshot of all non-secret MacTorn preferences and user-configured lists.
///
/// The Torn API key lives strictly in the macOS Keychain and is never represented here.
struct SettingsBackupSnapshot: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    static let maxImportFileBytes = 5 * 1024 * 1024

    var schemaVersion: Int
    var exportedAt: Date
    var appVersion: String
    var preferences: PreferencesBackup
    var notifications: NotificationsBackup
    var polling: PollingBackup
    var watchlist: [WatchlistItem]
    var foreignStockWatchRules: [ForeignStockWatchRule]
    var stakeouts: StakeoutsBackup
    var forumWatch: ForumWatchBackup
    var companion: CompanionBackup
    var quickLinks: [KeyboardShortcut]
    /// Sections the file actually holds. Restore leaves every other one as it is, so the
    /// defaults that stand in for an absent section never overwrite current settings.
    var includedSections = Set(SettingsBackupWriteStep.allCases)

    init(
        schemaVersion: Int = SettingsBackupSnapshot.currentSchemaVersion,
        exportedAt: Date = Date(),
        appVersion: String = BuildInfo.appVersion,
        preferences: PreferencesBackup = PreferencesBackup(),
        notifications: NotificationsBackup = NotificationsBackup(),
        polling: PollingBackup = PollingBackup(),
        watchlist: [WatchlistItem] = [],
        foreignStockWatchRules: [ForeignStockWatchRule] = [],
        stakeouts: StakeoutsBackup = StakeoutsBackup(),
        forumWatch: ForumWatchBackup = ForumWatchBackup(),
        companion: CompanionBackup = CompanionBackup(),
        quickLinks: [KeyboardShortcut] = KeyboardShortcut.defaults
    ) {
        self.schemaVersion = schemaVersion
        self.exportedAt = exportedAt
        self.appVersion = appVersion
        self.preferences = preferences
        self.notifications = notifications
        self.polling = polling
        self.watchlist = watchlist
        self.foreignStockWatchRules = foreignStockWatchRules
        self.stakeouts = stakeouts
        self.forumWatch = forumWatch
        self.companion = companion
        self.quickLinks = quickLinks
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case exportedAt
        case appVersion
        case preferences
        case notifications
        case polling
        case watchlist
        case foreignStockWatchRules
        case stakeouts
        case forumWatch
        case companion
        case quickLinks
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        exportedAt = try container.decodeIfPresent(Date.self, forKey: .exportedAt) ?? Date()
        appVersion = try container.decodeIfPresent(String.self, forKey: .appVersion) ?? "Unknown"
        preferences = try container.decodeIfPresent(PreferencesBackup.self, forKey: .preferences)
            ?? PreferencesBackup()
        notifications = try container.decodeIfPresent(NotificationsBackup.self, forKey: .notifications)
            ?? NotificationsBackup()
        polling = try container.decodeIfPresent(PollingBackup.self, forKey: .polling)
            ?? PollingBackup()
        watchlist = try container.decodeIfPresent([WatchlistItem].self, forKey: .watchlist) ?? []
        foreignStockWatchRules = try container.decodeIfPresent(
            [ForeignStockWatchRule].self,
            forKey: .foreignStockWatchRules
        ) ?? []
        stakeouts = try container.decodeIfPresent(StakeoutsBackup.self, forKey: .stakeouts)
            ?? StakeoutsBackup()
        forumWatch = try container.decodeIfPresent(ForumWatchBackup.self, forKey: .forumWatch)
            ?? ForumWatchBackup()
        companion = try container.decodeIfPresent(CompanionBackup.self, forKey: .companion)
            ?? CompanionBackup()
        quickLinks = try container.decodeIfPresent([KeyboardShortcut].self, forKey: .quickLinks)
            ?? KeyboardShortcut.defaults

        var present = Set<SettingsBackupWriteStep>()
        for step in SettingsBackupWriteStep.allCases {
            if let key = CodingKeys(stringValue: step.rawValue),
               container.contains(key),
               try !container.decodeNil(forKey: key) {
                present.insert(step)
            }
        }
        includedSections = present
    }

    /// Returns a copy with all per-field bounds clamped, enums validated, and lists deduplicated.
    func sanitized() -> SettingsBackupSnapshot {
        var copy = SettingsBackupSnapshot(
            schemaVersion: schemaVersion,
            exportedAt: exportedAt,
            appVersion: Self.sanitizedAppVersion(appVersion),
            preferences: preferences.sanitized(),
            notifications: notifications.sanitized(),
            polling: polling.sanitized(),
            watchlist: Self.sanitizedWatchlist(watchlist),
            foreignStockWatchRules: Self.sanitizedForeignStockWatchRules(foreignStockWatchRules),
            stakeouts: stakeouts.sanitized(),
            forumWatch: forumWatch.sanitized(),
            companion: companion.sanitized(),
            quickLinks: Self.sanitizedQuickLinks(quickLinks)
        )
        copy.includedSections = includedSections
        return copy
    }

    var summary: SettingsBackupSummary {
        func count(_ step: SettingsBackupWriteStep, _ value: Int) -> Int {
            includedSections.contains(step) ? value : 0
        }
        return SettingsBackupSummary(
            preferencesCount: count(.preferences, PreferencesBackup.preferenceCount),
            alertRulesCount: count(
                .notifications,
                notifications.notificationRules.count + notifications.travelNotificationSettings.count
            ),
            watchlistCount: count(.watchlist, watchlist.count),
            stakeoutCount: count(.stakeouts, stakeouts.targets.count),
            foreignStockRuleCount: count(.foreignStockWatchRules, foreignStockWatchRules.count),
            forumThreadCount: count(.forumWatch, forumWatch.threads.count),
            stockPriceAlertCount: count(.companion, companion.stockPriceAlerts.count),
            quickLinksCount: count(.quickLinks, quickLinks.count),
            categoriesCount: includedSections.count
        )
    }

    private static func sanitizedAppVersion(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Unknown" : String(trimmed.prefix(32))
    }

    private static func sanitizedWatchlist(_ items: [WatchlistItem]) -> [WatchlistItem] {
        var seen = Set<Int>()
        var result: [WatchlistItem] = []
        result.reserveCapacity(items.count)
        for item in items {
            guard item.id > 0, item.id < MarketWatchService.maximumItemID else { continue }
            guard seen.insert(item.id).inserted else { continue }
            let cleanedName = String(
                item.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    .prefix(WatchlistItem.maximumNameLength)
            )
            let safeName = cleanedName.isEmpty ? "Item #\(item.id)" : cleanedName
            let safeThreshold: Int?
            if let threshold = item.priceThreshold, threshold > 0 {
                safeThreshold = threshold
            } else {
                safeThreshold = nil
            }
            var sanitized = item.renamed(to: safeName)
            sanitized.lowestPrice = max(0, sanitized.lowestPrice)
            sanitized.lowestPriceQuantity = max(0, sanitized.lowestPriceQuantity)
            sanitized.secondLowestPrice = max(0, sanitized.secondLowestPrice)
            sanitized.priceThreshold = safeThreshold
            result.append(sanitized)
        }
        return result
    }

    private static func sanitizedForeignStockWatchRules(
        _ rules: [ForeignStockWatchRule]
    ) -> [ForeignStockWatchRule] {
        let cleaned = rules.compactMap { rule -> ForeignStockWatchRule? in
            guard rule.itemId > 0 else { return nil }
            let trimmedName = rule.itemName.trimmingCharacters(in: .whitespacesAndNewlines)
            return ForeignStockWatchRule(
                country: rule.country,
                itemId: rule.itemId,
                itemName: trimmedName.isEmpty ? "Item #\(rule.itemId)" : String(trimmedName.prefix(WatchlistItem.maximumNameLength)),
                minimumQuantity: ForeignStockLimits.clampedWatchQuantity(rule.minimumQuantity),
                enabled: rule.enabled
            )
        }
        return ForeignStockWatchRule.deduplicated(cleaned)
    }

    private static func sanitizedQuickLinks(_ shortcuts: [KeyboardShortcut]) -> [KeyboardShortcut] {
        var seen = Set<String>()
        var result: [KeyboardShortcut] = []
        result.reserveCapacity(shortcuts.count)
        for shortcut in shortcuts {
            let trimmedID = shortcut.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty, seen.insert(trimmedID).inserted else { continue }
            guard case .success(let normalizedURL) = QuickLinks.normalizedURL(from: shortcut.url) else {
                continue
            }
            let trimmedName = shortcut.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let safeName = trimmedName.isEmpty ? trimmedID : String(trimmedName.prefix(64))
            result.append(
                KeyboardShortcut(
                    id: trimmedID,
                    name: safeName,
                    url: normalizedURL.absoluteString,
                    keyEquivalent: shortcut.keyEquivalent,
                    modifiers: shortcut.modifiers
                )
            )
        }
        return result
    }
}

/// All 15 non-secret display, menu bar, travel, privacy, UI filter, and module toggles from `PreferencesStore`.
struct PreferencesBackup: Codable, Equatable, Sendable {
    static let preferenceCount = 15

    var appearanceMode: String
    var reduceTransparency: Bool
    var preferredBrowser: String
    var boosterCooldownTarget: String
    var menuBarActiveChain: Bool
    var menuBarNextEvent: Bool
    var menuBarStyle: String
    var travelFlightMethod: String
    var sentryEnabled: Bool
    var liveForeignStocksEnabled: Bool
    var npcLootTimersEnabled: Bool
    var travelItemCapacity: Int
    var hiddenStatusIconCategories: [String]?
    var hiddenNextActionCategories: [String]?
    var foreignStockFilters: ForeignStockFilterPreferences?

    init(
        appearanceMode: String = AppearanceMode.system.rawValue,
        reduceTransparency: Bool = false,
        preferredBrowser: String = PreferredBrowser.system.rawValue,
        boosterCooldownTarget: String = BoosterCooldownTarget.boosters.rawValue,
        menuBarActiveChain: Bool = true,
        menuBarNextEvent: Bool = false,
        menuBarStyle: String = MenuBarStyle.compact.rawValue,
        travelFlightMethod: String = TornDestination.FlightMethod.standard.rawValue,
        sentryEnabled: Bool = false,
        liveForeignStocksEnabled: Bool = false,
        npcLootTimersEnabled: Bool = false,
        travelItemCapacity: Int = ForeignStockLimits.defaultCapacity,
        hiddenStatusIconCategories: [String]? = [],
        hiddenNextActionCategories: [String]? = [],
        foreignStockFilters: ForeignStockFilterPreferences? = ForeignStockFilterPreferences()
    ) {
        self.appearanceMode = appearanceMode
        self.reduceTransparency = reduceTransparency
        self.preferredBrowser = preferredBrowser
        self.boosterCooldownTarget = boosterCooldownTarget
        self.menuBarActiveChain = menuBarActiveChain
        self.menuBarNextEvent = menuBarNextEvent
        self.menuBarStyle = menuBarStyle
        self.travelFlightMethod = travelFlightMethod
        self.sentryEnabled = sentryEnabled
        self.liveForeignStocksEnabled = liveForeignStocksEnabled
        self.npcLootTimersEnabled = npcLootTimersEnabled
        self.travelItemCapacity = travelItemCapacity
        self.hiddenStatusIconCategories = hiddenStatusIconCategories
        self.hiddenNextActionCategories = hiddenNextActionCategories
        self.foreignStockFilters = foreignStockFilters
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        appearanceMode = try container.decodeIfPresent(String.self, forKey: .appearanceMode)
            ?? AppearanceMode.system.rawValue
        reduceTransparency = try container.decodeIfPresent(Bool.self, forKey: .reduceTransparency) ?? false
        preferredBrowser = try container.decodeIfPresent(String.self, forKey: .preferredBrowser)
            ?? PreferredBrowser.system.rawValue
        boosterCooldownTarget = try container.decodeIfPresent(String.self, forKey: .boosterCooldownTarget)
            ?? BoosterCooldownTarget.boosters.rawValue
        menuBarActiveChain = try container.decodeIfPresent(Bool.self, forKey: .menuBarActiveChain) ?? true
        menuBarNextEvent = try container.decodeIfPresent(Bool.self, forKey: .menuBarNextEvent) ?? false
        menuBarStyle = try container.decodeIfPresent(String.self, forKey: .menuBarStyle)
            ?? MenuBarStyle.compact.rawValue
        travelFlightMethod = try container.decodeIfPresent(String.self, forKey: .travelFlightMethod)
            ?? TornDestination.FlightMethod.standard.rawValue
        sentryEnabled = try container.decodeIfPresent(Bool.self, forKey: .sentryEnabled) ?? false
        liveForeignStocksEnabled = try container.decodeIfPresent(Bool.self, forKey: .liveForeignStocksEnabled) ?? false
        npcLootTimersEnabled = try container.decodeIfPresent(Bool.self, forKey: .npcLootTimersEnabled) ?? false
        travelItemCapacity = try container.decodeIfPresent(Int.self, forKey: .travelItemCapacity)
            ?? ForeignStockLimits.defaultCapacity
        // Omitted in older v1 backups: leave nil so restore preserves existing local values.
        hiddenStatusIconCategories = try container.decodeIfPresent(
            [String].self,
            forKey: .hiddenStatusIconCategories
        )
        hiddenNextActionCategories = try container.decodeIfPresent(
            [String].self,
            forKey: .hiddenNextActionCategories
        )
        foreignStockFilters = try container.decodeIfPresent(
            ForeignStockFilterPreferences.self,
            forKey: .foreignStockFilters
        )
    }

    func sanitized() -> PreferencesBackup {
        let validAppearance = AppearanceMode(rawValue: appearanceMode) ?? .system
        let validBrowser = PreferredBrowser(storedValue: preferredBrowser)
        let validBooster = BoosterCooldownTarget(rawValue: boosterCooldownTarget) ?? .boosters
        let validMenuBarStyle = MenuBarStyle(rawValue: menuBarStyle) ?? .compact
        let validFlightMethod = TornDestination.FlightMethod(rawValue: travelFlightMethod) ?? .standard
        let validHiddenStatusIcons = hiddenStatusIconCategories.map { rawCategories in
            Array(Set(rawCategories.compactMap { StatusIconCategory(rawValue: $0)?.rawValue })).sorted()
        }
        let validHiddenNextActions = hiddenNextActionCategories.map { rawCategories in
            Array(Set(rawCategories.compactMap { NextActionCategory(rawValue: $0)?.rawValue })).sorted()
        }
        return PreferencesBackup(
            appearanceMode: validAppearance.rawValue,
            reduceTransparency: reduceTransparency,
            preferredBrowser: validBrowser.rawValue,
            boosterCooldownTarget: validBooster.rawValue,
            menuBarActiveChain: menuBarActiveChain,
            menuBarNextEvent: menuBarNextEvent,
            menuBarStyle: validMenuBarStyle.rawValue,
            travelFlightMethod: validFlightMethod.rawValue,
            sentryEnabled: sentryEnabled,
            liveForeignStocksEnabled: liveForeignStocksEnabled,
            npcLootTimersEnabled: npcLootTimersEnabled,
            travelItemCapacity: ForeignStockLimits.clampedCapacity(travelItemCapacity),
            hiddenStatusIconCategories: validHiddenStatusIcons,
            hiddenNextActionCategories: validHiddenNextActions,
            foreignStockFilters: foreignStockFilters
        )
    }
}

/// Snapshot of `NotificationSettingsStore` rules, travel alerts, and global alert preferences.
struct NotificationsBackup: Codable, Equatable, Sendable {
    var notificationRules: [NotificationRule]
    var travelNotificationSettings: [TravelNotificationSetting]
    var alertPreferences: AlertPreferences

    init(
        notificationRules: [NotificationRule] = NotificationRule.defaults,
        travelNotificationSettings: [TravelNotificationSetting] = TravelNotificationSetting.defaults,
        alertPreferences: AlertPreferences = AlertPreferences()
    ) {
        self.notificationRules = notificationRules
        self.travelNotificationSettings = travelNotificationSettings
        self.alertPreferences = alertPreferences
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        notificationRules = try container.decodeIfPresent(
            [NotificationRule].self,
            forKey: .notificationRules
        ) ?? NotificationRule.defaults
        travelNotificationSettings = try container.decodeIfPresent(
            [TravelNotificationSetting].self,
            forKey: .travelNotificationSettings
        ) ?? TravelNotificationSetting.defaults
        alertPreferences = try container.decodeIfPresent(
            AlertPreferences.self,
            forKey: .alertPreferences
        ) ?? AlertPreferences()
    }

    func sanitized() -> NotificationsBackup {
        var seenRuleIDs = Set<String>()
        let cleanedRules: [NotificationRule] = notificationRules.compactMap { rule in
            guard !rule.id.isEmpty, seenRuleIDs.insert(rule.id).inserted else { return nil }
            var copy = rule
            copy.threshold = min(100, max(1, copy.threshold))
            return copy
        }

        var seenTravelIDs = Set<String>()
        let cleanedTravel: [TravelNotificationSetting] = travelNotificationSettings.compactMap { setting in
            guard !setting.id.isEmpty, setting.secondsBefore > 0,
                  seenTravelIDs.insert(setting.id).inserted else { return nil }
            return setting
        }

        var cleanedAlerts = alertPreferences
        cleanedAlerts.npcLootLeadMinutes = NPCLootLimits.validatedLeadMinutes(cleanedAlerts.npcLootLeadMinutes)
        cleanedAlerts.refillReminderHourTCT = AlertPreferences.clampRefillReminderHourTCT(cleanedAlerts.refillReminderHourTCT)
        cleanedAlerts.propertyRentLeadDays = AlertPreferences.validatedPropertyRentLeadDays(cleanedAlerts.propertyRentLeadDays)

        return NotificationsBackup(
            notificationRules: cleanedRules.isEmpty ? NotificationRule.defaults : cleanedRules,
            travelNotificationSettings: cleanedTravel.isEmpty ? TravelNotificationSetting.defaults : cleanedTravel,
            alertPreferences: cleanedAlerts
        )
    }
}

/// Snapshot of `PollingSessionCoordinator` settings.
struct PollingBackup: Codable, Equatable, Sendable {
    var refreshInterval: Int

    init(refreshInterval: Int = 30) {
        self.refreshInterval = refreshInterval
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        refreshInterval = try container.decodeIfPresent(Int.self, forKey: .refreshInterval) ?? 30
    }

    func sanitized() -> PollingBackup {
        let valid = PollingSessionCoordinator.refreshIntervals.contains(refreshInterval)
            ? refreshInterval
            : 30
        return PollingBackup(refreshInterval: valid)
    }
}

/// Snapshot of `StakeoutService` targets and polling config.
struct StakeoutsBackup: Codable, Equatable, Sendable {
    var targets: [StakeoutTarget]
    var config: StakeoutConfig

    init(targets: [StakeoutTarget] = [], config: StakeoutConfig = StakeoutConfig()) {
        self.targets = targets
        self.config = config
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        targets = try container.decodeIfPresent([StakeoutTarget].self, forKey: .targets) ?? []
        config = try container.decodeIfPresent(StakeoutConfig.self, forKey: .config) ?? StakeoutConfig()
    }

    func sanitized() -> StakeoutsBackup {
        var seen = Set<Int>()
        var cleanedTargets: [StakeoutTarget] = []
        for target in targets {
            guard target.id > 0, seen.insert(target.id).inserted else { continue }
            var copy = target
            let trimmedName = copy.name.trimmingCharacters(in: .whitespacesAndNewlines)
            copy.name = trimmedName.isEmpty
                ? "Player #\(target.id)"
                : String(trimmedName.prefix(WatchlistItem.maximumNameLength))
            cleanedTargets.append(copy)
            if cleanedTargets.count >= StakeoutConfig.maxTargets {
                break
            }
        }
        var cleanedConfig = config
        if !StakeoutConfig.pollingIntervals.contains(cleanedConfig.pollingIntervalSeconds) {
            cleanedConfig.pollingIntervalSeconds = StakeoutConfig.defaultPollingInterval
        }
        return StakeoutsBackup(targets: cleanedTargets, config: cleanedConfig)
    }
}

/// Snapshot of `ForumWatchService` watched threads and category monitoring config.
struct ForumWatchBackup: Codable, Equatable, Sendable {
    var threads: [WatchedThread]
    var config: ForumWatchConfig

    init(threads: [WatchedThread] = [], config: ForumWatchConfig = ForumWatchConfig()) {
        self.threads = threads
        self.config = config
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        threads = try container.decodeIfPresent([WatchedThread].self, forKey: .threads) ?? []
        config = try container.decodeIfPresent(ForumWatchConfig.self, forKey: .config) ?? ForumWatchConfig()
    }

    func sanitized() -> ForumWatchBackup {
        var seen = Set<Int>()
        var cleanedThreads: [WatchedThread] = []
        for thread in threads {
            guard thread.id > 0, seen.insert(thread.id).inserted else { continue }
            var copy = thread
            let trimmedTitle = copy.title.trimmingCharacters(in: .whitespacesAndNewlines)
            copy.title = trimmedTitle.isEmpty
                ? "Thread #\(thread.id)"
                : String(trimmedTitle.prefix(WatchlistItem.maximumNameLength))
            copy.lastKnownPostCount = max(0, copy.lastKnownPostCount)
            cleanedThreads.append(copy)
        }

        var cleanedConfig = config
        if !ForumWatchConfig.pollingIntervals.contains(cleanedConfig.pollingIntervalSeconds) {
            cleanedConfig.pollingIntervalSeconds = ForumWatchConfig.defaultPollingInterval
        }
        if let categoryId = cleanedConfig.factionForumCategoryId, categoryId <= 0 {
            cleanedConfig.factionForumCategoryId = nil
            cleanedConfig.forgetSeenThreads()
        }
        cleanedConfig.seenFactionThreadIds = Array(
            cleanedConfig.seenFactionThreadIds.filter { $0 > 0 }.prefix(ForumWatchConfig.maximumSeenThreadIds)
        )
        return ForumWatchBackup(threads: cleanedThreads, config: cleanedConfig)
    }
}

/// Account-agnostic snapshot of `CompanionStore` module toggles, CPR filter, and stock price alerts.
/// On restore, `stockPriceAlerts` are remapped to the active player account's scoped storage key.
struct CompanionBackup: Codable, Equatable, Sendable {
    var enabledFeatures: [String]
    var alertFeatures: [String]
    var minimumCPR: Int
    var stockPriceAlerts: [StockPriceAlertRule]

    init(
        enabledFeatures: [String] = [],
        alertFeatures: [String] = [],
        minimumCPR: Int = 0,
        stockPriceAlerts: [StockPriceAlertRule] = []
    ) {
        self.enabledFeatures = enabledFeatures
        self.alertFeatures = alertFeatures
        self.minimumCPR = minimumCPR
        self.stockPriceAlerts = stockPriceAlerts
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabledFeatures = try container.decodeIfPresent([String].self, forKey: .enabledFeatures) ?? []
        alertFeatures = try container.decodeIfPresent([String].self, forKey: .alertFeatures) ?? []
        minimumCPR = try container.decodeIfPresent(Int.self, forKey: .minimumCPR) ?? 0
        stockPriceAlerts = try container.decodeIfPresent(
            [StockPriceAlertRule].self,
            forKey: .stockPriceAlerts
        ) ?? []
    }

    func sanitized() -> CompanionBackup {
        let isKnownFeature: (String) -> Bool = { CompanionStore.Feature(rawValue: $0) != nil }
        let cleanedEnabled = Array(Set(enabledFeatures.filter(isKnownFeature))).sorted()
        let cleanedAlerts = Array(Set(alertFeatures.filter(isKnownFeature))).sorted()
        let clampedCPR = min(100, max(0, minimumCPR))

        var alertsByID: [Int: StockPriceAlertRule] = [:]
        for rule in stockPriceAlerts {
            guard rule.stockId > 0, rule.hasAnyTarget || rule.isWatched else { continue }
            alertsByID[rule.stockId] = rule
        }
        let cleanedStockAlerts = alertsByID.values.sorted { $0.stockId < $1.stockId }

        return CompanionBackup(
            enabledFeatures: cleanedEnabled,
            alertFeatures: cleanedAlerts,
            minimumCPR: clampedCPR,
            stockPriceAlerts: cleanedStockAlerts
        )
    }
}

/// Category counts shown in the pre-apply import confirmation preview.
struct SettingsBackupSummary: Equatable, Sendable {
    let preferencesCount: Int
    let alertRulesCount: Int
    let watchlistCount: Int
    let stakeoutCount: Int
    let foreignStockRuleCount: Int
    let forumThreadCount: Int
    let stockPriceAlertCount: Int
    let quickLinksCount: Int
    let categoriesCount: Int
}

/// Validated backup awaiting user confirmation in Settings.
struct SettingsBackupImportPreview: Equatable, Sendable {
    let fileName: String
    let fileSizeBytes: Int
    let snapshot: SettingsBackupSnapshot
    let summary: SettingsBackupSummary
    /// Opt-in features that are off now and that this file would turn on.
    var optInFeaturesSwitchedOn: [String] = []

    var keptSectionNames: [String] {
        SettingsBackupWriteStep.allCases
            .filter { !snapshot.includedSections.contains($0) }
            .map(\.displayName)
    }

    var formattedFileSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(fileSizeBytes), countStyle: .file)
    }

    var formattedExportedAt: String {
        snapshot.exportedAt.formatted(date: .abbreviated, time: .shortened)
    }
}
