import AppKit
import Foundation
import UniformTypeIdentifiers
import os.log

/// Discrete store-write steps used during atomic backup restore and rollback testing.
enum SettingsBackupWriteStep: String, CaseIterable, Sendable {
    case preferences
    case notifications
    case polling
    case watchlist
    case foreignStockWatchRules
    case stakeouts
    case forumWatch
    case companion
    case quickLinks

    var displayName: String {
        switch self {
        case .preferences: return "preferences"
        case .notifications: return "notification settings"
        case .polling: return "polling interval"
        case .watchlist: return "market watchlist"
        case .foreignStockWatchRules: return "foreign stock watch rules"
        case .stakeouts: return "stakeout targets"
        case .forumWatch: return "forum watch settings"
        case .companion: return "companion module settings"
        case .quickLinks: return "quick links"
        }
    }
}

/// File-panel abstraction so `SettingsCoordinator` can drive native `NSSavePanel`/`NSOpenPanel`
/// in production and remain fully unit-testable without modal AppKit dialogs.
@MainActor
protocol SettingsBackupFilePanelHandling {
    func selectExportURL(suggestedFileName: String) -> URL?
    func selectImportURL() -> URL?
}

@MainActor
struct NativeSettingsBackupFilePanel: SettingsBackupFilePanelHandling {
    /// Stateless, so it can be a default argument outside the main actor.
    nonisolated init() {}

    func selectExportURL(suggestedFileName: String) -> URL? {
        let panel = NSSavePanel()
        panel.title = "Export MacTorn Settings"
        panel.prompt = "Export"
        panel.nameFieldStringValue = suggestedFileName
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        NSApp.activate()
        return panel.runModal() == .OK ? panel.url : nil
    }

    func selectImportURL() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Import MacTorn Settings"
        panel.prompt = "Choose"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        NSApp.activate()
        return panel.runModal() == .OK ? panel.url : nil
    }
}

/// Captures, encodes, validates, decodes, and atomically applies versioned MacTorn settings backups.
///
/// Security invariants:
/// - Never reads or writes the Torn API key stored in the macOS Keychain.
/// - Never logs secret values.
/// - Rejects files > 5 MB, malformed JSON, or unsupported schema versions before mutating any store.
/// - Awaits startup persisted-state and credential hydration before capturing or mutating stores.
/// - Pre-encodes all payloads before mutation and rolls back only touched domains using exact
///   pre-import persisted values and lock/unreadable flags if any write step fails.
@MainActor
enum SettingsBackupService {
    private static let logger = Logger(subsystem: TornConstants.logSubsystem, category: "SettingsBackup")

    static func defaultExportFilename(at date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd"
        return "mactorn-backup-\(formatter.string(from: date)).json"
    }

    /// Captures a complete non-secret snapshot across all nine local preference domains after
    /// awaiting any in-flight startup hydration.
    static func captureSnapshot(
        from appState: AppState,
        now: Date = Date(),
        appVersion: String = BuildInfo.appVersion
    ) async -> SettingsBackupSnapshot {
        await appState.waitForHydration()
        let prefs = appState.preferences
        let preferencesBackup = PreferencesBackup(
            appearanceMode: prefs.appearanceMode.rawValue,
            reduceTransparency: prefs.reduceTransparency,
            preferredBrowser: prefs.preferredBrowser.rawValue,
            boosterCooldownTarget: prefs.boosterCooldownTarget.rawValue,
            menuBarActiveChain: prefs.menuBarActiveChain,
            menuBarNextEvent: prefs.menuBarNextEvent,
            menuBarStyle: prefs.menuBarStyle.rawValue,
            travelFlightMethod: prefs.travelFlightMethod.rawValue,
            sentryEnabled: prefs.sentryEnabled,
            liveForeignStocksEnabled: prefs.liveForeignStocksEnabled,
            npcLootTimersEnabled: prefs.npcLootTimersEnabled,
            travelItemCapacity: prefs.travelItemCapacity,
            hiddenStatusIconCategories: prefs.hiddenStatusIconCategories.map(\.rawValue).sorted(),
            hiddenNextActionCategories: prefs.hiddenNextActionCategories.map(\.rawValue).sorted(),
            foreignStockFilters: prefs.foreignStockFilters
        )

        let notificationsBackup = NotificationsBackup(
            notificationRules: appState.notifications.notificationRules,
            travelNotificationSettings: appState.notifications.travelNotificationSettings,
            alertPreferences: appState.notifications.alertPreferences
        )

        let pollingBackup = PollingBackup(
            refreshInterval: appState.polling.refreshInterval
        )

        let stakeoutsBackup = StakeoutsBackup(
            targets: appState.stakeouts.targets,
            config: appState.stakeouts.config
        )

        let forumWatchBackup = ForumWatchBackup(
            threads: appState.forumWatch.threads,
            config: appState.forumWatch.config
        )

        let sortedStockAlerts = appState.companion.stockPriceAlerts.values.sorted { $0.stockId < $1.stockId }
        let companionBackup = CompanionBackup(
            enabledFeatures: appState.companion.enabled.map(\.rawValue).sorted(),
            alertFeatures: appState.companion.alerts.map(\.rawValue).sorted(),
            minimumCPR: appState.companion.minimumCPR,
            stockPriceAlerts: sortedStockAlerts
        )

        return SettingsBackupSnapshot(
            schemaVersion: SettingsBackupSnapshot.currentSchemaVersion,
            exportedAt: now,
            appVersion: appVersion,
            preferences: preferencesBackup,
            notifications: notificationsBackup,
            polling: pollingBackup,
            watchlist: appState.watchlist.items,
            foreignStockWatchRules: appState.foreignStocks.watchRules,
            stakeouts: stakeoutsBackup,
            forumWatch: forumWatchBackup,
            companion: companionBackup,
            quickLinks: appState.quickLinks
        )
    }

    /// Encodes a snapshot into pretty-printed, key-sorted UTF-8 JSON with ISO-8601 timestamps.
    static func encode(_ snapshot: SettingsBackupSnapshot) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(snapshot)
    }

    /// Encodes for export, refusing output in which free text (a quick link URL, a name)
    /// happens to carry the API key.
    static func encode(_ snapshot: SettingsBackupSnapshot, excluding apiKey: String) throws -> Data {
        let data = try encode(snapshot)
        let secret = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !secret.isEmpty, String(decoding: data, as: UTF8.self).contains(secret) {
            throw SettingsBackupError.containsAPIKey
        }
        return data
    }

    static func optInFeaturesSwitchedOn(
        by snapshot: SettingsBackupSnapshot,
        in appState: AppState
    ) -> [String] {
        guard snapshot.includedSections.contains(.preferences) else { return [] }
        let current = appState.preferences
        let incoming = snapshot.preferences
        var names: [String] = []
        if incoming.sentryEnabled && !current.sentryEnabled {
            names.append("Crash reporting")
        }
        if incoming.liveForeignStocksEnabled && !current.liveForeignStocksEnabled {
            names.append("Live foreign stocks")
        }
        if incoming.npcLootTimersEnabled && !current.npcLootTimersEnabled {
            names.append("NPC loot timers")
        }
        return names
    }

    /// Reads a user-selected backup file with a pre-read size guard so oversized files never
    /// allocate unbounded memory.
    static func readBackupData(from url: URL) throws -> Data {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }

        if let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
           let fileSize = values.fileSize,
           fileSize > SettingsBackupSnapshot.maxImportFileBytes {
            throw SettingsBackupError.fileTooLarge(
                bytes: fileSize,
                maxBytes: SettingsBackupSnapshot.maxImportFileBytes
            )
        }

        do {
            return try Data(contentsOf: url)
        } catch {
            throw SettingsBackupError.fileReadFailed(error.localizedDescription)
        }
    }

    /// Writes encoded backup JSON atomically to a user-selected file URL.
    static func writeBackupData(_ data: Data, to url: URL) throws {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw SettingsBackupError.fileWriteFailed(error.localizedDescription)
        }
    }

    /// Validates file size, UTF-8 encoding, JSON structure, schema version, and per-field bounds,
    /// returning a sanitized preview without modifying any store.
    static func validateAndDecode(
        data: Data,
        fileName: String = "backup.json"
    ) throws -> SettingsBackupImportPreview {
        guard !data.isEmpty else {
            throw SettingsBackupError.emptyFile
        }
        guard data.count <= SettingsBackupSnapshot.maxImportFileBytes else {
            throw SettingsBackupError.fileTooLarge(
                bytes: data.count,
                maxBytes: SettingsBackupSnapshot.maxImportFileBytes
            )
        }
        guard String(data: data, encoding: .utf8) != nil else {
            throw SettingsBackupError.invalidUTF8
        }

        // Inspect top-level JSON and schemaVersion before full decoding so a future schema
        // with incompatible field shapes still reports `.unsupportedSchemaVersion`.
        let rawJSON: Any
        do {
            rawJSON = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw SettingsBackupError.invalidJSON
        }
        guard let root = rawJSON as? [String: Any] else {
            throw SettingsBackupError.invalidJSON
        }
        guard let versionNumber = root["schemaVersion"] as? NSNumber,
              CFGetTypeID(versionNumber) != CFBooleanGetTypeID(),
              versionNumber.doubleValue == floor(versionNumber.doubleValue) else {
            throw SettingsBackupError.missingSchemaVersion
        }
        let version = versionNumber.intValue
        guard version >= 1, version <= SettingsBackupSnapshot.currentSchemaVersion else {
            throw SettingsBackupError.unsupportedSchemaVersion(
                found: version,
                maxSupported: SettingsBackupSnapshot.currentSchemaVersion
            )
        }

        let decoder = makeDecoder()
        let decoded: SettingsBackupSnapshot
        do {
            decoded = try decoder.decode(SettingsBackupSnapshot.self, from: data)
        } catch {
            throw SettingsBackupError.invalidJSON
        }

        let sanitized = decoded.sanitized()
        guard !sanitized.includedSections.isEmpty else {
            throw SettingsBackupError.noSettingsSections
        }
        return SettingsBackupImportPreview(
            fileName: fileName,
            fileSizeBytes: data.count,
            snapshot: sanitized,
            summary: sanitized.summary
        )
    }

    private struct PreparedBackupWrites {
        let appearanceMode: AppearanceMode
        let reduceTransparency: Bool
        let preferredBrowser: PreferredBrowser
        let boosterCooldownTarget: BoosterCooldownTarget
        let menuBarActiveChain: Bool
        let menuBarNextEvent: Bool
        let menuBarStyle: MenuBarStyle
        let travelFlightMethod: TornDestination.FlightMethod
        let sentryEnabled: Bool
        let liveForeignStocksEnabled: Bool
        let npcLootTimersEnabled: Bool
        let travelItemCapacity: Int
        let hiddenStatusIconCategories: Set<StatusIconCategory>?
        let hiddenNextActionCategories: Set<NextActionCategory>?
        let foreignStockFilters: ForeignStockFilterPreferences?

        let notificationRules: [NotificationRule]
        let notificationRulesData: Data
        let travelNotificationSettings: [TravelNotificationSetting]
        let travelNotificationSettingsData: Data
        let alertPreferences: AlertPreferences
        let alertPreferencesData: Data

        let refreshInterval: Int

        let watchlist: [WatchlistItem]
        let watchlistData: Data

        let foreignStockWatchRules: [ForeignStockWatchRule]
        let foreignStockWatchRulesData: Data

        let stakeoutTargets: [StakeoutTarget]
        let stakeoutTargetsData: Data
        let stakeoutConfig: StakeoutConfig
        let stakeoutConfigData: Data

        let forumThreads: [WatchedThread]
        let forumThreadsData: Data
        let forumConfig: ForumWatchConfig
        let forumConfigData: Data

        let companionEnabled: Set<CompanionStore.Feature>
        let companionAlerts: Set<CompanionStore.Feature>
        let companionMinimumCPR: Int
        let companionStockPriceAlerts: [Int: StockPriceAlertRule]
        let companionStockPriceAlertsData: Data?

        let quickLinks: [KeyboardShortcut]
        let quickLinksData: Data
    }

    private static func prepareWrites(for snapshot: SettingsBackupSnapshot) throws -> PreparedBackupWrites {
        let encoder = JSONEncoder()
        let p = snapshot.preferences

        guard let notificationRulesData = try? encoder.encode(snapshot.notifications.notificationRules),
              let travelNotificationSettingsData = try? encoder.encode(snapshot.notifications.travelNotificationSettings),
              let alertPreferencesData = try? encoder.encode(snapshot.notifications.alertPreferences) else {
            throw SettingsBackupError.persistenceFailed(SettingsBackupWriteStep.notifications.displayName)
        }

        guard let watchlistData = try? encoder.encode(snapshot.watchlist) else {
            throw SettingsBackupError.persistenceFailed(SettingsBackupWriteStep.watchlist.displayName)
        }

        let deduplicatedForeignRules = ForeignStockWatchRule.deduplicated(snapshot.foreignStockWatchRules)
        guard let foreignStockWatchRulesData = try? encoder.encode(deduplicatedForeignRules) else {
            throw SettingsBackupError.persistenceFailed(SettingsBackupWriteStep.foreignStockWatchRules.displayName)
        }

        let boundedStakeoutTargets = Array(snapshot.stakeouts.targets.prefix(StakeoutConfig.maxTargets))
        var validatedStakeoutConfig = snapshot.stakeouts.config
        if !StakeoutConfig.pollingIntervals.contains(validatedStakeoutConfig.pollingIntervalSeconds) {
            validatedStakeoutConfig.pollingIntervalSeconds = StakeoutConfig.defaultPollingInterval
        }
        guard let stakeoutTargetsData = try? encoder.encode(boundedStakeoutTargets),
              let stakeoutConfigData = try? encoder.encode(validatedStakeoutConfig) else {
            throw SettingsBackupError.persistenceFailed(SettingsBackupWriteStep.stakeouts.displayName)
        }

        var validatedForumConfig = snapshot.forumWatch.config
        if !ForumWatchConfig.pollingIntervals.contains(validatedForumConfig.pollingIntervalSeconds) {
            validatedForumConfig.pollingIntervalSeconds = ForumWatchConfig.defaultPollingInterval
        }
        guard let forumThreadsData = try? encoder.encode(snapshot.forumWatch.threads),
              let forumConfigData = try? encoder.encode(validatedForumConfig) else {
            throw SettingsBackupError.persistenceFailed(SettingsBackupWriteStep.forumWatch.displayName)
        }

        let companionEnabled = Set(snapshot.companion.enabledFeatures.compactMap(CompanionStore.Feature.init))
        let companionAlerts = Set(snapshot.companion.alertFeatures.compactMap(CompanionStore.Feature.init))
        let companionMinimumCPR = min(100, max(0, snapshot.companion.minimumCPR))
        var mappedStockAlerts: [Int: StockPriceAlertRule] = [:]
        for rule in snapshot.companion.stockPriceAlerts {
            guard rule.stockId > 0, rule.hasAnyTarget || rule.isWatched else { continue }
            mappedStockAlerts[rule.stockId] = rule
        }
        let sortedStockAlerts = mappedStockAlerts.values.sorted { $0.stockId < $1.stockId }
        let companionStockPriceAlertsData: Data?
        if sortedStockAlerts.isEmpty {
            companionStockPriceAlertsData = nil
        } else {
            guard let data = try? encoder.encode(sortedStockAlerts) else {
                throw SettingsBackupError.persistenceFailed(SettingsBackupWriteStep.companion.displayName)
            }
            companionStockPriceAlertsData = data
        }

        guard let quickLinksData = try? encoder.encode(snapshot.quickLinks) else {
            throw SettingsBackupError.persistenceFailed(SettingsBackupWriteStep.quickLinks.displayName)
        }

        let resolvedRefreshInterval = PollingSessionCoordinator.refreshIntervals.contains(snapshot.polling.refreshInterval)
            ? snapshot.polling.refreshInterval
            : 30

        return PreparedBackupWrites(
            appearanceMode: AppearanceMode(rawValue: p.appearanceMode) ?? .system,
            reduceTransparency: p.reduceTransparency,
            preferredBrowser: PreferredBrowser(storedValue: p.preferredBrowser),
            boosterCooldownTarget: BoosterCooldownTarget(rawValue: p.boosterCooldownTarget) ?? .boosters,
            menuBarActiveChain: p.menuBarActiveChain,
            menuBarNextEvent: p.menuBarNextEvent,
            menuBarStyle: MenuBarStyle(rawValue: p.menuBarStyle) ?? .compact,
            travelFlightMethod: TornDestination.FlightMethod(rawValue: p.travelFlightMethod) ?? .standard,
            sentryEnabled: p.sentryEnabled,
            liveForeignStocksEnabled: p.liveForeignStocksEnabled,
            npcLootTimersEnabled: p.npcLootTimersEnabled,
            travelItemCapacity: ForeignStockLimits.clampedCapacity(p.travelItemCapacity),
            hiddenStatusIconCategories: p.hiddenStatusIconCategories.map { rawCategories in
                Set(rawCategories.compactMap(StatusIconCategory.init(rawValue:)))
            },
            hiddenNextActionCategories: p.hiddenNextActionCategories.map { rawCategories in
                Set(rawCategories.compactMap(NextActionCategory.init(rawValue:)))
            },
            foreignStockFilters: p.foreignStockFilters,
            notificationRules: snapshot.notifications.notificationRules,
            notificationRulesData: notificationRulesData,
            travelNotificationSettings: snapshot.notifications.travelNotificationSettings,
            travelNotificationSettingsData: travelNotificationSettingsData,
            alertPreferences: snapshot.notifications.alertPreferences,
            alertPreferencesData: alertPreferencesData,
            refreshInterval: resolvedRefreshInterval,
            watchlist: snapshot.watchlist,
            watchlistData: watchlistData,
            foreignStockWatchRules: deduplicatedForeignRules,
            foreignStockWatchRulesData: foreignStockWatchRulesData,
            stakeoutTargets: boundedStakeoutTargets,
            stakeoutTargetsData: stakeoutTargetsData,
            stakeoutConfig: validatedStakeoutConfig,
            stakeoutConfigData: stakeoutConfigData,
            forumThreads: snapshot.forumWatch.threads,
            forumThreadsData: forumThreadsData,
            forumConfig: validatedForumConfig,
            forumConfigData: forumConfigData,
            companionEnabled: companionEnabled,
            companionAlerts: companionAlerts,
            companionMinimumCPR: companionMinimumCPR,
            companionStockPriceAlerts: mappedStockAlerts,
            companionStockPriceAlertsData: companionStockPriceAlertsData,
            quickLinks: snapshot.quickLinks,
            quickLinksData: quickLinksData
        )
    }

    /// Applies a validated snapshot atomically across all stores on `@MainActor`, awaiting startup
    /// hydration, pre-encoding all payloads before mutating any store, and rolling back only
    /// touched domains using exact pre-import persisted values and lock/unreadable flags if any
    /// step fails.
    static func apply(
        _ snapshot: SettingsBackupSnapshot,
        to appState: AppState,
        writeStepHook: ((SettingsBackupWriteStep) throws -> Void)? = nil,
        rollbackStepHook: ((SettingsBackupWriteStep) throws -> Void)? = nil
    ) async throws {
        await appState.waitForHydration()
        guard !appState.isAPIKeySaveInFlight else {
            throw SettingsBackupError.persistenceFailed("API key save is in progress")
        }

        let sanitized = snapshot.sanitized()
        let prepared = try prepareWrites(for: sanitized)

        var rollbackEntries: [(step: SettingsBackupWriteStep, restore: @MainActor () -> Bool)] = []
        var failedStep: SettingsBackupWriteStep = .preferences
        var companionBeforeImport: CompanionStore.BackupState?

        do {
            // 1. PreferencesStore
            if sanitized.includedSections.contains(.preferences) {
                failedStep = .preferences
                try writeStepHook?(.preferences)
                let savedPreferences = appState.preferences.captureBackupState()
                rollbackEntries.append((.preferences, {
                    appState.foreignStocks.setEnabled(savedPreferences.liveForeignStocksEnabled)
                    appState.npcLoot.setEnabled(savedPreferences.npcLootTimersEnabled)
                    return appState.preferences.restoreBackupState(savedPreferences)
                }))
                appState.preferences.appearanceMode = prepared.appearanceMode
                appState.preferences.reduceTransparency = prepared.reduceTransparency
                appState.preferences.preferredBrowser = prepared.preferredBrowser
                appState.preferences.boosterCooldownTarget = prepared.boosterCooldownTarget
                appState.preferences.menuBarActiveChain = prepared.menuBarActiveChain
                appState.preferences.menuBarNextEvent = prepared.menuBarNextEvent
                appState.preferences.menuBarStyle = prepared.menuBarStyle
                appState.preferences.travelFlightMethod = prepared.travelFlightMethod
                appState.preferences.sentryEnabled = prepared.sentryEnabled
                appState.foreignStocks.setEnabled(prepared.liveForeignStocksEnabled)
                appState.npcLoot.setEnabled(prepared.npcLootTimersEnabled)
                appState.preferences.travelItemCapacity = prepared.travelItemCapacity
                if let hiddenStatusIconCategories = prepared.hiddenStatusIconCategories {
                    appState.preferences.hiddenStatusIconCategories = hiddenStatusIconCategories
                }
                if let hiddenNextActionCategories = prepared.hiddenNextActionCategories {
                    appState.preferences.hiddenNextActionCategories = hiddenNextActionCategories
                }
                if let foreignStockFilters = prepared.foreignStockFilters {
                    appState.preferences.foreignStockFilters = foreignStockFilters
                }
            }

            // 2. NotificationSettingsStore
            if sanitized.includedSections.contains(.notifications) {
                failedStep = .notifications
                try writeStepHook?(.notifications)
                let savedNotifications = appState.notifications.captureBackupState()
                rollbackEntries.append((.notifications, {
                    appState.notifications.restoreBackupState(savedNotifications)
                }))
                guard appState.notifications.applyPreEncodedSettings(
                    rules: prepared.notificationRules,
                    rulesData: prepared.notificationRulesData,
                    travelSettings: prepared.travelNotificationSettings,
                    travelData: prepared.travelNotificationSettingsData,
                    alertPreferences: prepared.alertPreferences,
                    alertPreferencesData: prepared.alertPreferencesData
                ) else {
                    throw SettingsBackupError.persistenceFailed(SettingsBackupWriteStep.notifications.displayName)
                }
            }

            // 3. PollingSessionCoordinator
            if sanitized.includedSections.contains(.polling) {
                failedStep = .polling
                try writeStepHook?(.polling)
                let savedPolling = appState.polling.captureBackupState()
                rollbackEntries.append((.polling, {
                    appState.polling.restoreBackupState(savedPolling)
                }))
                appState.polling.refreshInterval = prepared.refreshInterval
            }

            // 4. MarketWatchService
            if sanitized.includedSections.contains(.watchlist) {
                failedStep = .watchlist
                try writeStepHook?(.watchlist)
                let savedWatchlist = appState.watchlist.captureBackupState()
                rollbackEntries.append((.watchlist, {
                    appState.watchlist.restoreBackupState(savedWatchlist)
                }))
                guard appState.watchlist.applyPreEncodedItems(
                    prepared.watchlist,
                    encodedData: prepared.watchlistData
                ) else {
                    throw SettingsBackupError.persistenceFailed(SettingsBackupWriteStep.watchlist.displayName)
                }
            }

            // 5. ForeignStockStore
            if sanitized.includedSections.contains(.foreignStockWatchRules) {
                failedStep = .foreignStockWatchRules
                try writeStepHook?(.foreignStockWatchRules)
                let savedForeignRules = appState.foreignStocks.captureBackupState()
                rollbackEntries.append((.foreignStockWatchRules, {
                    appState.foreignStocks.restoreBackupState(savedForeignRules)
                }))
                guard appState.foreignStocks.applyPreEncodedWatchRules(
                    prepared.foreignStockWatchRules,
                    encodedData: prepared.foreignStockWatchRulesData
                ) else {
                    throw SettingsBackupError.persistenceFailed(SettingsBackupWriteStep.foreignStockWatchRules.displayName)
                }
            }

            // 6. StakeoutService
            if sanitized.includedSections.contains(.stakeouts) {
                failedStep = .stakeouts
                try writeStepHook?(.stakeouts)
                let savedStakeouts = appState.stakeouts.captureBackupState()
                rollbackEntries.append((.stakeouts, {
                    appState.stakeouts.restoreBackupState(savedStakeouts)
                }))
                guard appState.stakeouts.applyPreEncodedAll(
                    targets: prepared.stakeoutTargets,
                    targetsData: prepared.stakeoutTargetsData,
                    config: prepared.stakeoutConfig,
                    configData: prepared.stakeoutConfigData
                ) else {
                    throw SettingsBackupError.persistenceFailed(SettingsBackupWriteStep.stakeouts.displayName)
                }
            }

            // 7. ForumWatchService
            if sanitized.includedSections.contains(.forumWatch) {
                failedStep = .forumWatch
                try writeStepHook?(.forumWatch)
                let savedForumWatch = appState.forumWatch.captureBackupState()
                rollbackEntries.append((.forumWatch, {
                    appState.forumWatch.restoreBackupState(savedForumWatch)
                }))
                guard appState.forumWatch.applyPreEncodedAll(
                    threads: prepared.forumThreads,
                    threadsData: prepared.forumThreadsData,
                    config: prepared.forumConfig,
                    configData: prepared.forumConfigData
                ) else {
                    throw SettingsBackupError.persistenceFailed(SettingsBackupWriteStep.forumWatch.displayName)
                }
            }

            // 8. CompanionStore (stock price alerts remapped to the active account)
            // Defer notification baseline invalidation until all nine writes succeed so a failure
            // at step 9 (.quickLinks) never erases established NotificationCoordinator epochs.
            if sanitized.includedSections.contains(.companion) {
                failedStep = .companion
                try writeStepHook?(.companion)
                let savedCompanion = appState.companion.captureBackupState()
                companionBeforeImport = savedCompanion
                rollbackEntries.append((.companion, {
                    appState.companion.restoreBackupState(savedCompanion)
                }))
                guard appState.companion.applyPreEncodedBackupSettings(
                    enabled: prepared.companionEnabled,
                    alerts: prepared.companionAlerts,
                    minimumCPR: prepared.companionMinimumCPR,
                    stockPriceAlerts: prepared.companionStockPriceAlerts,
                    encodedStockAlertsData: prepared.companionStockPriceAlertsData,
                    deferInvalidation: true
                ) else {
                    throw SettingsBackupError.persistenceFailed(SettingsBackupWriteStep.companion.displayName)
                }
            }

            // 9. Quick Links
            if sanitized.includedSections.contains(.quickLinks) {
                failedStep = .quickLinks
                try writeStepHook?(.quickLinks)
                let savedQuickLinks = appState.captureQuickLinksBackupState()
                rollbackEntries.append((.quickLinks, {
                    appState.restoreQuickLinksBackupState(savedQuickLinks)
                }))
                guard appState.applyPreEncodedQuickLinks(
                    prepared.quickLinks,
                    encodedData: prepared.quickLinksData
                ) else {
                    throw SettingsBackupError.persistenceFailed(SettingsBackupWriteStep.quickLinks.displayName)
                }
            }

            if let companionBeforeImport {
                appState.companion.commitBackupInvalidation(
                    previousEnabled: companionBeforeImport.enabled,
                    previousAlerts: companionBeforeImport.alerts
                )
            }
            resyncRuntimeState(for: appState)
            Self.logger.info("Applied settings backup (schema v\(sanitized.schemaVersion))")
        } catch let applyError {
            Self.logger.error("Settings backup apply failed at \(failedStep.rawValue, privacy: .public); rolling back \(rollbackEntries.count) touched domain(s)")
            var failedRollbackSteps: [SettingsBackupWriteStep] = []
            for entry in rollbackEntries.reversed() {
                do {
                    try rollbackStepHook?(entry.step)
                    if !entry.restore() {
                        failedRollbackSteps.append(entry.step)
                    }
                } catch {
                    failedRollbackSteps.append(entry.step)
                }
            }
            if !rollbackEntries.isEmpty {
                resyncRuntimeState(for: appState)
            }
            if !failedRollbackSteps.isEmpty {
                let failedNames = failedRollbackSteps.map(\.displayName)
                Self.logger.error("Settings backup rollback failed for: \(failedNames.joined(separator: ", "), privacy: .public)")
                throw SettingsBackupError.rollbackFailed(
                    step: failedStep.displayName,
                    failedRollbackSteps: failedNames
                )
            }
            throw applyError
        }
    }

    private static func resyncRuntimeState(for appState: AppState) {
        if appState.preferences.sentryEnabled {
            SentryManager.recordPromptDecision(in: appState.defaults)
        }
        SentryManager.applyState(isEnabled: appState.preferences.sentryEnabled)

        appState.polling.syncPriceAlertPolling()
        appState.syncForeignStockPolling()
        appState.syncNPCLootPolling()
        appState.polling.syncStakeoutPolling()
        if appState.forumTimer.isRunning {
            appState.installForumTimer()
        }
        appState.companion.start()
        appState.syncScheduledTravelNotifications()
        appState.syncScheduledNPCLootNotifications()
        appState.syncScheduledRankedWarNotifications()
        appState.notifications.resyncAfterSettingsReplaced()
        appState.syncScheduledCooldownAndReleaseNotifications()
        appState.syncScheduledCalendarNotifications()
        appState.manageLiveTimer()
        appState.publishWidgets()
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        let fractionalFormatter = ISO8601DateFormatter()
        fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let standardFormatter = ISO8601DateFormatter()
        standardFormatter.formatOptions = [.withInternetDateTime]

        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let text = try? container.decode(String.self) {
                if let date = fractionalFormatter.date(from: text) ?? standardFormatter.date(from: text) {
                    return date
                }
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Invalid ISO-8601 date string"
                )
            }
            if let seconds = try? container.decode(Double.self), seconds.isFinite {
                return Date(timeIntervalSinceReferenceDate: seconds)
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Expected ISO-8601 date string"
            )
        }
        return decoder
    }
}
