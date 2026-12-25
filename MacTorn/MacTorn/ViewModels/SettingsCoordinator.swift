import Foundation
import Observation

/// Coordinates stateful orchestration for Settings: API key editing/validation/saving,
/// polling interval restarts, installed browser validation, notification permission status,
/// and launch-at-login error handling.
@MainActor
@Observable
final class SettingsCoordinator {
    @ObservationIgnored let appState: AppState
    @ObservationIgnored let preferences: PreferencesStore
    @ObservationIgnored private let availableBrowsersLoader: () async -> [PreferredBrowser]
    @ObservationIgnored private let backupFilePanel: any SettingsBackupFilePanelHandling
    @ObservationIgnored private let backupExportWriter: @Sendable (SettingsBackupSnapshot, String, URL) throws -> Void
    @ObservationIgnored private let backupImportReader: @Sendable (URL) throws -> SettingsBackupImportPreview
    @ObservationIgnored private var hasLoadedGeneralSystemState = false

    enum BackupOperation: Equatable, Sendable {
        case exporting
        case importing
        case restoring
    }

    struct BackupNotice: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case success
            case error
        }

        let kind: Kind
        let message: String
        let detail: String?
    }

    let launchAtLogin: LaunchAtLoginManager

    /// Text currently typed in the Account API key field. Editing invalidates any
    /// displayed validation result so a verified badge for key A cannot linger under key B.
    var inputKey: String {
        didSet {
            guard inputKey != oldValue else { return }
            pendingLimitedKey = nil
            if appState.keyValidation != .idle {
                appState.keyValidation = .idle
            }
        }
    }

    private(set) var isConnecting = false
    /// Holds a validated key that has missing module scopes until the user explicitly
    /// confirms connecting anyway or edits the input field.
    private(set) var pendingLimitedKey: String?
    private(set) var availableBrowsers: [PreferredBrowser]
    private(set) var notificationAuthStatus: String?
    private(set) var pendingBackupImport: SettingsBackupImportPreview?
    private(set) var backupNotice: BackupNotice?
    private(set) var activeBackupOperation: BackupOperation?

    var isBackupOperationInFlight: Bool {
        activeBackupOperation != nil
    }

    var isBackupControlsDisabled: Bool {
        appState.isHydratingPersistedState
            || appState.accountSession.isHydratingCredentials
            || isConnecting
            || appState.isAPIKeySaveInFlight
            || isBackupOperationInFlight
    }

    var isAwaitingLimitedKeyConfirmation: Bool {
        guard let pendingLimitedKey else { return false }
        return pendingLimitedKey == trimmedInputKey
    }

    init(
        appState: AppState,
        preferences: PreferencesStore,
        launchAtLogin: LaunchAtLoginManager? = nil,
        availableBrowsersLoader: @escaping () async -> [PreferredBrowser] = {
            await PreferredBrowser.loadAvailableBrowsers()
        },
        backupFilePanel: any SettingsBackupFilePanelHandling = NativeSettingsBackupFilePanel(),
        backupExportWriter: @escaping @Sendable (SettingsBackupSnapshot, String, URL) throws -> Void = { snapshot, apiKey, destinationURL in
            let data = try SettingsBackupService.encode(snapshot, excluding: apiKey)
            try SettingsBackupService.writeBackupData(data, to: destinationURL)
        },
        backupImportReader: @escaping @Sendable (URL) throws -> SettingsBackupImportPreview = { sourceURL in
            let data = try SettingsBackupService.readBackupData(from: sourceURL)
            return try SettingsBackupService.validateAndDecode(
                data: data,
                fileName: sourceURL.lastPathComponent
            )
        }
    ) {
        self.appState = appState
        self.preferences = preferences
        self.launchAtLogin = launchAtLogin ?? LaunchAtLoginManager()
        self.availableBrowsersLoader = availableBrowsersLoader
        self.backupFilePanel = backupFilePanel
        self.backupExportWriter = backupExportWriter
        self.backupImportReader = backupImportReader
        self.inputKey = appState.apiKey
        self.availableBrowsers = PreferredBrowser.initialBrowsers(
            storedValue: preferences.preferredBrowser.rawValue
        )
    }

    // MARK: - Account & API Key

    var trimmedInputKey: String {
        inputKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Block repeated refreshes for the current key, but still allow an account switch
    /// while its old request is in flight. Updating the key advances the account
    /// generation and cancels those stale tasks.
    var canSaveKey: Bool {
        !isConnecting
            && appState.keyValidation != .validating
            && !appState.isAPIKeySaveInFlight
            && !appState.accountSession.isHydratingCredentials
            && !isBackupOperationInFlight
            && !trimmedInputKey.isEmpty
            && !(appState.isLoading && trimmedInputKey == appState.apiKey)
    }

    var canTestConnection: Bool {
        !isConnecting
            && appState.keyValidation != .validating
            && !appState.accountSession.isHydratingCredentials
            && !(trimmedInputKey.isEmpty && appState.apiKey.isEmpty)
    }

    func syncInputKey() {
        inputKey = appState.apiKey
    }

    func saveAndConnect() async {
        guard !isConnecting,
              !appState.isAPIKeySaveInFlight,
              !isBackupOperationInFlight,
              appState.keyValidation != .validating else { return }
        let candidate = trimmedInputKey
        guard !candidate.isEmpty else { return }

        isConnecting = true
        pendingLimitedKey = nil
        defer { isConnecting = false }

        // The key that is already stored needs no pre-check. Re-saving it is also how a halted
        // account recovers, and a halted account refuses the validation request.
        if candidate != appState.apiKey {
            await appState.validateKey(candidate)
            guard !Task.isCancelled, trimmedInputKey == candidate else { return }

            guard case .success(let result) = appState.keyValidation else { return }
            if Self.hasKeyScopeLimits(result) {
                pendingLimitedKey = candidate
                return
            }
        }

        await persistAndConnect(candidate)
    }

    /// True when the key itself withholds features. Endpoints that need a faction or company
    /// (or director company API permission) are skipped when the player does not have them:
    /// no key can unlock those for an unemployed or non-director player, so they must not gate Connect.
    private static func hasKeyScopeLimits(_ result: KeyValidationResult) -> Bool {
        !result.keyLimitedEndpoints.isEmpty
    }

    func confirmLimitedKeyAndConnect() async {
        guard !isConnecting,
              !appState.isAPIKeySaveInFlight,
              !isBackupOperationInFlight else { return }
        guard let candidate = pendingLimitedKey, candidate == trimmedInputKey else { return }

        isConnecting = true
        pendingLimitedKey = nil
        defer { isConnecting = false }

        await persistAndConnect(candidate)
    }

    private func persistAndConnect(_ candidate: String) async {
        let wasFirstRun = appState.apiKey.isEmpty
        // `updateAPIKey` returns false for an unchanged key; that still deserves a refresh.
        _ = await appState.updateAPIKey(candidate)
        guard !Task.isCancelled,
              appState.accountSession.persistenceError == nil else { return }
        if wasFirstRun {
            appState.isDeferringSentryPromptForOnboarding = true
        }
        appState.startBackgroundServices()
        appState.refreshNow()
    }

    func testConnection() async {
        pendingLimitedKey = nil
        let typed = trimmedInputKey
        await appState.validateKey(typed.isEmpty ? nil : typed)
    }

    // MARK: - Refresh & Forum Polling

    var refreshInterval: Int {
        get { appState.refreshInterval }
        set {
            appState.refreshInterval = newValue
            appState.startPolling()
        }
    }

    var forumPollingInterval: Int {
        get { appState.forumWatch.config.pollingIntervalSeconds }
        set { appState.forumWatch.setPollingInterval(newValue) }
    }

    var stakeoutPollingInterval: Int {
        get { appState.stakeouts.config.pollingIntervalSeconds }
        set { appState.stakeouts.setPollingInterval(newValue) }
    }

    var stakeoutPollingPaused: Bool {
        get { appState.stakeouts.config.isPaused }
        set { appState.stakeouts.setPaused(newValue) }
    }

    // MARK: - Modules & Privacy

    var liveForeignStocksEnabled: Bool {
        get { appState.foreignStocks.isEnabled }
        set { appState.foreignStocks.setEnabled(newValue) }
    }

    var npcLootTimersEnabled: Bool {
        get { appState.npcLoot.isEnabled }
        set { appState.npcLoot.setEnabled(newValue) }
    }

    var sentryEnabled: Bool {
        get { preferences.sentryEnabled }
        set {
            preferences.sentryEnabled = newValue
            SentryManager.recordPromptDecision(in: preferences.defaults)
            SentryManager.applyState(isEnabled: newValue)
        }
    }

    // MARK: - Browsers & General System State

    func loadGeneralSystemStateIfNeeded() async {
        guard !hasLoadedGeneralSystemState else { return }
        async let loginRefresh: Void = launchAtLogin.refreshStatus()
        async let scannedBrowsers = availableBrowsersLoader()
        _ = await loginRefresh
        let browsers = await scannedBrowsers
        guard !Task.isCancelled else { return }
        applyAvailableBrowsers(browsers)
        hasLoadedGeneralSystemState = true
    }

    private func applyAvailableBrowsers(_ browsers: [PreferredBrowser]) {
        availableBrowsers = browsers
        let resolved = PreferredBrowser.resolvedStoredPreference(
            preferences.preferredBrowser.rawValue,
            availableBrowsers: browsers
        )
        preferences.preferredBrowser = PreferredBrowser(storedValue: resolved)
    }

    // MARK: - Notifications

    func refreshNotificationAuthStatus() async {
        notificationAuthStatus = await appState.notifier.authorizationStatusDescription()
    }

    func requestNotificationPermission() async {
        await appState.notifier.requestPermission()
        await refreshNotificationAuthStatus()
    }

    // MARK: - Launch at Login

    var isLaunchAtLoginEnabled: Bool {
        get { launchAtLogin.isEnabled }
        set {
            if newValue != launchAtLogin.isEnabled {
                launchAtLogin.toggle()
            }
        }
    }

    var isShowingLaunchAtLoginError: Bool {
        get { launchAtLogin.errorMessage != nil }
        set {
            if !newValue {
                launchAtLogin.errorMessage = nil
            }
        }
    }

    var launchAtLoginErrorMessage: String {
        launchAtLogin.errorMessage ?? "An unknown error occurred."
    }

    func dismissLaunchAtLoginError() {
        launchAtLogin.errorMessage = nil
    }

    // MARK: - Backup & Restore

    func exportSettings(now: Date = Date()) async {
        guard !isBackupOperationInFlight, !isConnecting, !appState.isAPIKeySaveInFlight else { return }
        activeBackupOperation = .exporting
        defer { activeBackupOperation = nil }

        await appState.waitForHydration()
        guard !Task.isCancelled, !isConnecting, !appState.isAPIKeySaveInFlight else { return }

        let suggestedName = SettingsBackupService.defaultExportFilename(at: now)
        guard let destinationURL = backupFilePanel.selectExportURL(suggestedFileName: suggestedName) else {
            return
        }
        do {
            let snapshot = await SettingsBackupService.captureSnapshot(from: appState, now: now)
            guard !Task.isCancelled else { return }
            let apiKey = appState.apiKey
            let exportWriter = backupExportWriter
            try await Task.detached(priority: .userInitiated) {
                try exportWriter(snapshot, apiKey, destinationURL)
            }.value
            guard !Task.isCancelled else { return }
            backupNotice = BackupNotice(
                kind: .success,
                message: "Saved \(snapshot.summary.categoriesCount) settings categories to \(destinationURL.lastPathComponent).",
                detail: "Your Torn API key in Keychain was not exported."
            )
        } catch let error as SettingsBackupError {
            backupNotice = BackupNotice(
                kind: .error,
                message: error.localizedDescription,
                detail: nil
            )
        } catch is CancellationError {
            return
        } catch {
            backupNotice = BackupNotice(
                kind: .error,
                message: "Could not export settings.",
                detail: error.localizedDescription
            )
        }
    }

    func chooseBackupFileForImport() async {
        guard !isBackupControlsDisabled else { return }
        activeBackupOperation = .importing
        defer { activeBackupOperation = nil }

        guard let sourceURL = backupFilePanel.selectImportURL() else {
            return
        }
        let importReader = backupImportReader
        do {
            var preview = try await Task.detached(priority: .userInitiated) {
                try importReader(sourceURL)
            }.value
            guard !Task.isCancelled, !isConnecting, !appState.isAPIKeySaveInFlight else { return }
            preview.optInFeaturesSwitchedOn = SettingsBackupService.optInFeaturesSwitchedOn(
                by: preview.snapshot,
                in: appState
            )
            pendingBackupImport = preview
            backupNotice = nil
        } catch let error as SettingsBackupError {
            pendingBackupImport = nil
            backupNotice = BackupNotice(
                kind: .error,
                message: error.localizedDescription,
                detail: "Your current settings were not changed."
            )
        } catch is CancellationError {
            return
        } catch {
            pendingBackupImport = nil
            backupNotice = BackupNotice(
                kind: .error,
                message: "Could not read backup file.",
                detail: "Your current settings were not changed."
            )
        }
    }

    func prepareImport(from data: Data, fileName: String) {
        do {
            var preview = try SettingsBackupService.validateAndDecode(data: data, fileName: fileName)
            preview.optInFeaturesSwitchedOn = SettingsBackupService.optInFeaturesSwitchedOn(
                by: preview.snapshot,
                in: appState
            )
            pendingBackupImport = preview
            backupNotice = nil
        } catch let error as SettingsBackupError {
            pendingBackupImport = nil
            backupNotice = BackupNotice(
                kind: .error,
                message: error.localizedDescription,
                detail: "Your current settings were not changed."
            )
        } catch {
            pendingBackupImport = nil
            backupNotice = BackupNotice(
                kind: .error,
                message: "Could not validate backup file.",
                detail: "Your current settings were not changed."
            )
        }
    }

    func cancelPendingBackupImport() {
        guard !isBackupOperationInFlight else { return }
        pendingBackupImport = nil
    }

    func confirmPendingBackupImport(
        writeStepHook: ((SettingsBackupWriteStep) throws -> Void)? = nil,
        rollbackStepHook: ((SettingsBackupWriteStep) throws -> Void)? = nil,
        prepareWritesHook: (@Sendable () -> Void)? = nil
    ) async {
        guard !isBackupOperationInFlight,
              !isConnecting,
              !appState.isAPIKeySaveInFlight,
              let preview = pendingBackupImport else { return }
        activeBackupOperation = .restoring
        defer { activeBackupOperation = nil }

        await appState.waitForHydration()
        guard !Task.isCancelled, !isConnecting, !appState.isAPIKeySaveInFlight else { return }

        do {
            try await SettingsBackupService.apply(
                preview.snapshot,
                to: appState,
                writeStepHook: writeStepHook,
                rollbackStepHook: rollbackStepHook,
                prepareWritesHook: prepareWritesHook
            )
            pendingBackupImport = nil
            let deferredStockAlertCount = appState.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? appState.companion.pendingBackupStockPriceAlerts.count
                : 0
            let detail: String
            if deferredStockAlertCount > 0 {
                let ruleWord = deferredStockAlertCount == 1 ? "rule" : "rules"
                detail = "Your Torn API key in Keychain was preserved. \(deferredStockAlertCount) stock price alert \(ruleWord) will apply after you save your API key."
            } else {
                detail = "Your Torn API key in Keychain was preserved."
            }
            backupNotice = BackupNotice(
                kind: .success,
                message: "Restored \(preview.summary.categoriesCount) settings categories from \(preview.fileName).",
                detail: detail
            )
        } catch let error as SettingsBackupError {
            pendingBackupImport = nil
            let detail: String
            if case .rollbackFailed = error {
                detail = "Some settings may be partially updated. Please review your settings."
            } else {
                detail = "Your previous settings remain intact."
            }
            backupNotice = BackupNotice(
                kind: .error,
                message: error.localizedDescription,
                detail: detail
            )
        } catch is CancellationError {
            return
        } catch {
            pendingBackupImport = nil
            backupNotice = BackupNotice(
                kind: .error,
                message: "Could not restore settings.",
                detail: "Your previous settings remain intact."
            )
        }
    }
}
