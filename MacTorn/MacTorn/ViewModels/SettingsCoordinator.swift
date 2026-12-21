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
    @ObservationIgnored private var hasLoadedGeneralSystemState = false

    let launchAtLogin: LaunchAtLoginManager

    /// Text currently typed in the Account API key field. Editing invalidates any
    /// displayed validation result so a verified badge for key A cannot linger under key B.
    var inputKey: String {
        didSet {
            guard inputKey != oldValue else { return }
            if appState.keyValidation != .idle {
                appState.keyValidation = .idle
            }
        }
    }

    private(set) var availableBrowsers: [PreferredBrowser]
    private(set) var notificationAuthStatus: String?

    init(
        appState: AppState,
        preferences: PreferencesStore,
        launchAtLogin: LaunchAtLoginManager? = nil,
        availableBrowsersLoader: @escaping () async -> [PreferredBrowser] = {
            await PreferredBrowser.loadAvailableBrowsers()
        }
    ) {
        self.appState = appState
        self.preferences = preferences
        self.launchAtLogin = launchAtLogin ?? LaunchAtLoginManager()
        self.availableBrowsersLoader = availableBrowsersLoader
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
        !appState.accountSession.isSavingAPIKey
            && !appState.accountSession.isHydratingCredentials
            && !trimmedInputKey.isEmpty
            && !(appState.isLoading && trimmedInputKey == appState.apiKey)
    }

    var canTestConnection: Bool {
        appState.keyValidation != .validating
            && !appState.accountSession.isHydratingCredentials
            && !(trimmedInputKey.isEmpty && appState.apiKey.isEmpty)
    }

    func syncInputKey() {
        inputKey = appState.apiKey
    }

    func saveAndConnect() async {
        guard !appState.accountSession.isSavingAPIKey else { return }
        _ = await appState.updateAPIKey(trimmedInputKey)
        guard appState.accountSession.persistenceError == nil else { return }
        appState.refreshNow()
    }

    func testConnection() async {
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

    var forumCategoryMonitoring: Bool {
        get { appState.forumWatch.config.factionForumAutoMonitor }
        set { appState.forumWatch.setCategoryMonitoring(newValue) }
    }

    var forumCategoryIDText: String {
        get { appState.forumWatch.config.factionForumCategoryId.map(String.init) ?? "" }
        set { appState.forumWatch.setCategory(appState.forumWatch.parseCategoryInput(newValue)) }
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

    var sentryEnabled: Bool {
        get { preferences.sentryEnabled }
        set {
            preferences.sentryEnabled = newValue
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

    func refreshAvailableBrowsers() async {
        let browsers = await availableBrowsersLoader()
        guard !Task.isCancelled else { return }
        applyAvailableBrowsers(browsers)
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
}
