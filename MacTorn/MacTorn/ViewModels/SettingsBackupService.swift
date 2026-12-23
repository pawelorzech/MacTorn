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
    func selectExportURL(suggestedFileName: String) -> URL? {
        let panel = NSSavePanel()
        panel.title = "Export MacTorn Settings"
        panel.prompt = "Export"
        panel.nameFieldStringValue = suggestedFileName
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        NSApp.activate(ignoringOtherApps: true)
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
        NSApp.activate(ignoringOtherApps: true)
        return panel.runModal() == .OK ? panel.url : nil
    }
}

/// Captures, encodes, validates, decodes, and atomically applies versioned MacTorn settings backups.
///
/// Security invariants:
/// - Never reads or writes the Torn API key stored in the macOS Keychain.
/// - Never logs secret values.
/// - Rejects files > 5 MB, malformed JSON, or unsupported schema versions before mutating any store.
/// - Rolls back all stores to a pre-import in-memory snapshot if any write step fails.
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

    /// Captures a complete non-secret snapshot across all nine local preference domains.
    static func captureSnapshot(
        from appState: AppState,
        now: Date = Date(),
        appVersion: String = BuildInfo.appVersion
    ) -> SettingsBackupSnapshot {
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
            travelItemCapacity: prefs.travelItemCapacity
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
        return SettingsBackupImportPreview(
            fileName: fileName,
            fileSizeBytes: data.count,
            snapshot: sanitized,
            summary: sanitized.summary
        )
    }

    /// Applies a validated snapshot atomically across all stores on `@MainActor`, re-syncing
    /// live timers and notifications. Rolls back to a pre-import snapshot if any step fails.
    static func apply(
        _ snapshot: SettingsBackupSnapshot,
        to appState: AppState,
        writeStepHook: ((SettingsBackupWriteStep) throws -> Void)? = nil
    ) throws {
        let sanitized = snapshot.sanitized()
        let rollbackSnapshot = captureSnapshot(from: appState)

        do {
            try applyUnchecked(sanitized, to: appState, writeStepHook: writeStepHook)
            resyncRuntimeState(for: appState)
            Self.logger.info("Applied settings backup (schema v\(sanitized.schemaVersion))")
        } catch {
            Self.logger.error("Settings backup apply failed; rolling back to pre-import snapshot")
            // Best-effort rollback to the exact pre-import snapshot without re-invoking the hook.
            try? applyUnchecked(rollbackSnapshot, to: appState, writeStepHook: nil)
            resyncRuntimeState(for: appState)
            throw error
        }
    }

    private static func applyUnchecked(
        _ snapshot: SettingsBackupSnapshot,
        to appState: AppState,
        writeStepHook: ((SettingsBackupWriteStep) throws -> Void)?
    ) throws {
        // 1. PreferencesStore
        try writeStepHook?(.preferences)
        let p = snapshot.preferences
        appState.preferences.appearanceMode = AppearanceMode(rawValue: p.appearanceMode) ?? .system
        appState.preferences.reduceTransparency = p.reduceTransparency
        appState.preferences.preferredBrowser = PreferredBrowser(storedValue: p.preferredBrowser)
        appState.preferences.boosterCooldownTarget = BoosterCooldownTarget(rawValue: p.boosterCooldownTarget) ?? .boosters
        appState.preferences.menuBarActiveChain = p.menuBarActiveChain
        appState.preferences.menuBarNextEvent = p.menuBarNextEvent
        appState.preferences.menuBarStyle = MenuBarStyle(rawValue: p.menuBarStyle) ?? .compact
        appState.preferences.travelFlightMethod = TornDestination.FlightMethod(rawValue: p.travelFlightMethod) ?? .standard
        appState.preferences.sentryEnabled = p.sentryEnabled
        appState.foreignStocks.setEnabled(p.liveForeignStocksEnabled)
        appState.npcLoot.setEnabled(p.npcLootTimersEnabled)
        appState.preferences.travelItemCapacity = ForeignStockLimits.clampedCapacity(p.travelItemCapacity)

        // 2. NotificationSettingsStore
        try writeStepHook?(.notifications)
        let notificationsSaved = appState.notifications.replaceSettings(
            rules: snapshot.notifications.notificationRules,
            travelSettings: snapshot.notifications.travelNotificationSettings,
            alertPreferences: snapshot.notifications.alertPreferences
        )
        guard notificationsSaved else {
            throw SettingsBackupError.persistenceFailed("notification settings")
        }

        // 3. PollingSessionCoordinator
        try writeStepHook?(.polling)
        appState.polling.refreshInterval = snapshot.polling.refreshInterval

        // 4. MarketWatchService
        try writeStepHook?(.watchlist)
        guard appState.watchlist.replaceItems(snapshot.watchlist) else {
            throw SettingsBackupError.persistenceFailed("market watchlist")
        }

        // 5. ForeignStockStore
        try writeStepHook?(.foreignStockWatchRules)
        guard appState.foreignStocks.replaceWatchRules(snapshot.foreignStockWatchRules) else {
            throw SettingsBackupError.persistenceFailed("foreign stock watch rules")
        }

        // 6. StakeoutService
        try writeStepHook?(.stakeouts)
        guard appState.stakeouts.replaceAll(
            targets: snapshot.stakeouts.targets,
            config: snapshot.stakeouts.config
        ) else {
            throw SettingsBackupError.persistenceFailed("stakeout targets")
        }

        // 7. ForumWatchService
        try writeStepHook?(.forumWatch)
        guard appState.forumWatch.replaceAll(
            threads: snapshot.forumWatch.threads,
            config: snapshot.forumWatch.config
        ) else {
            throw SettingsBackupError.persistenceFailed("forum watch settings")
        }

        // 8. CompanionStore (stock price alerts remapped to the active account)
        try writeStepHook?(.companion)
        let enabledFeatures = Set(snapshot.companion.enabledFeatures.compactMap(CompanionStore.Feature.init))
        let alertFeatures = Set(snapshot.companion.alertFeatures.compactMap(CompanionStore.Feature.init))
        guard appState.companion.replaceBackupSettings(
            enabled: enabledFeatures,
            alerts: alertFeatures,
            minimumCPR: snapshot.companion.minimumCPR,
            stockPriceAlerts: snapshot.companion.stockPriceAlerts
        ) else {
            throw SettingsBackupError.persistenceFailed("companion module settings")
        }

        // 9. Quick Links
        try writeStepHook?(.quickLinks)
        appState.restoreQuickLinks(snapshot.quickLinks)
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
        appState.syncScheduledTravelNotifications()
        appState.syncScheduledNPCLootNotifications()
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
