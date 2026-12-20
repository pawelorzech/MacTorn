import Foundation
import Observation
import os.log

/// Read-only snapshot of a coordinator-owned `RepeatingTimer`, exposed for `@testable` assertions
/// without leaking mutable timer controls outside `PollingSessionCoordinator`.
struct PollingTimerState: Equatable {
    let isRunning: Bool
    let interval: TimeInterval?
    let startedAt: Date?

    @MainActor
    init(_ timer: RepeatingTimer) {
        self.isRunning = timer.isRunning
        self.interval = timer.interval
        self.startedAt = timer.startedAt
    }
}

/// Owns all five polling timers (`pollTimer`, `forumTimer`, `priceAlertTimer`,
/// `foreignStockTimer`, `stakeoutTimer`), key-capability handshake state, key validation
/// state, manual refresh debouncing, and account-wide error handling.
@MainActor
@Observable
final class PollingSessionCoordinator: AccountResettable {
    private static let logger = Logger(subsystem: TornConstants.logSubsystem, category: "PollingSession")

    static let refreshIntervals = [15, 30, 60, 120]
    static let manualRefreshMinInterval: TimeInterval = 3
    static let keyInfoMaxAge: TimeInterval = 3_600
    static let priceAlertPollInterval: TimeInterval = 300
    static let foreignStockPollInterval: TimeInterval = 300

    var refreshInterval: Int = 30 {
        didSet {
            guard refreshInterval != oldValue else { return }
            guard Self.refreshIntervals.contains(refreshInterval) else {
                refreshInterval = 30
                return
            }
            defaults.set(refreshInterval, forKey: "refreshInterval")
            onRefreshIntervalChanged?(refreshInterval)
            if pollTimer.isRunning { installPollingTimer() }
        }
    }

    var errorMsg: String?
    var isLoading: Bool = false

    var keyValidation: KeyValidationState = .idle {
        didSet {
            if keyValidation == .idle { keyValidationGeneration &+= 1 }
        }
    }

    @ObservationIgnored var keyValidationGeneration: UInt = 0
    @ObservationIgnored private let pollTimer = RepeatingTimer()
    @ObservationIgnored private let forumTimer = RepeatingTimer()
    @ObservationIgnored private let priceAlertTimer = RepeatingTimer()
    /// Runs only while polling does, live foreign stocks are enabled, and at least one watch rule is enabled.
    @ObservationIgnored private let foreignStockTimer = RepeatingTimer()
    /// Runs only while authenticated, unpaused, and at least one player is staked out.
    @ObservationIgnored private let stakeoutTimer = RepeatingTimer()
    @ObservationIgnored var lastForumFetchAt: Date?
    @ObservationIgnored var lastStakeoutFetchAt: Date?
    @ObservationIgnored var pollSequence: UInt = 0
    @ObservationIgnored var lastManualRefreshAt: Date?
    @ObservationIgnored var lastManualRefreshGeneration: UInt?
    @ObservationIgnored var keyInfoTask: Task<Void, Never>?
    @ObservationIgnored var firstFetchTask: Task<Void, Never>?
    @ObservationIgnored var firstFetchGeneration: UInt = 0
    @ObservationIgnored var awaitingFirstKeyInfo = false
    @ObservationIgnored var keyResumeTask: Task<Void, Never>?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let time: TimeSource
    @ObservationIgnored private let connectivity: NetworkConnectivity
    @ObservationIgnored private let accountSession: AccountSessionStore
    @ObservationIgnored private let requester: TornRequester
    @ObservationIgnored private let watchlist: MarketWatchService
    @ObservationIgnored private let forumWatch: ForumWatchService
    @ObservationIgnored private let foreignStocks: ForeignStockStore
    @ObservationIgnored private let notifications: NotificationSettingsStore
    @ObservationIgnored private let stakeouts: StakeoutService

    @ObservationIgnored var onRefreshIntervalChanged: ((Int) -> Void)?
    @ObservationIgnored var onFetchData: ((Bool) -> Bool)?
    @ObservationIgnored var onTriggerReferenceData: (() -> Void)?
    @ObservationIgnored var onResetAccountScopedState: (() -> Void)?
    @ObservationIgnored var onCancelUpdateCheck: (() -> Void)?
    @ObservationIgnored var lastFetchTimeProvider: () -> Date

    init(
        defaults: UserDefaults,
        time: TimeSource,
        connectivity: NetworkConnectivity,
        accountSession: AccountSessionStore,
        requester: TornRequester,
        watchlist: MarketWatchService,
        forumWatch: ForumWatchService,
        foreignStocks: ForeignStockStore,
        notifications: NotificationSettingsStore,
        stakeouts: StakeoutService,
        lastFetchTimeProvider: @escaping () -> Date = { .distantPast }
    ) {
        self.defaults = defaults
        self.time = time
        self.connectivity = connectivity
        self.accountSession = accountSession
        self.requester = requester
        self.watchlist = watchlist
        self.forumWatch = forumWatch
        self.foreignStocks = foreignStocks
        self.notifications = notifications
        self.stakeouts = stakeouts
        self.lastFetchTimeProvider = lastFetchTimeProvider

        if let stored = defaults.object(forKey: "refreshInterval") as? Int,
           Self.refreshIntervals.contains(stored) {
            self.refreshInterval = stored
        }
    }

    // MARK: - Read-only timer inspection (for `@testable` assertions)

    var pollTimerState: PollingTimerState { PollingTimerState(pollTimer) }
    var forumTimerState: PollingTimerState { PollingTimerState(forumTimer) }
    var priceAlertTimerState: PollingTimerState { PollingTimerState(priceAlertTimer) }
    var foreignStockTimerState: PollingTimerState { PollingTimerState(foreignStockTimer) }
    var stakeoutTimerState: PollingTimerState { PollingTimerState(stakeoutTimer) }

    var isConnected: Bool { connectivity.isConnected }

    private var canTalkToTorn: Bool {
        !accountSession.apiKey.isEmpty && !accountSession.isHalted && connectivity.isConnected
    }

    var hasPriceThresholds: Bool {
        watchlist.hasPriceThresholds
    }

    var isForeignStockBackgroundPollingEligible: Bool {
        foreignStocks.isEnabled
            && foreignStocks.hasActiveWatchRules
            && notifications.alertPreferences.masterEnabled
            && notifications.alertPreferences.foreignStockRestockEnabled
    }

    /// Stakeout polling runs only when authenticated, not halted on a permanent key error,
    /// not paused by the user, and at least one player is being watched.
    var isStakeoutPollingEligible: Bool {
        !accountSession.isHalted
            && !accountSession.apiKey.isEmpty
            && !stakeouts.targets.isEmpty
            && !stakeouts.config.isPaused
    }

    func resetForAccountChange() {
        keyValidationGeneration &+= 1
        errorMsg = nil
        isLoading = false
        keyInfoTask?.cancel()
        keyInfoTask = nil
        firstFetchTask?.cancel()
        firstFetchTask = nil
        awaitingFirstKeyInfo = false
        pollTimer.stop()
        stopPriceAlertPolling()
        stopForeignStockPolling(cancelInFlight: true)
        stopStakeoutPolling()
        keyResumeTask?.cancel()
        keyResumeTask = nil
    }

    // MARK: - Polling lifecycle

    func startPolling() {
        guard !accountSession.isHalted else {
            Self.logger.warning("startPolling skipped: polling halted on a permanent key error")
            return
        }
        if pollTimer.isRunning,
           time.now.timeIntervalSince(lastFetchTimeProvider()) < Double(refreshInterval) / 2 {
            return
        }
        installPollingTimer()
        let needsCapabilities = requester.keyInfo == nil && !accountSession.apiKey.isEmpty && connectivity.isConnected
        startFirstFetch()
        if !needsCapabilities { onTriggerReferenceData?() }
    }

    @discardableResult
    func startFirstFetch() -> Bool {
        guard requester.keyInfo == nil, !accountSession.apiKey.isEmpty, connectivity.isConnected else {
            return onFetchData?(false) ?? false
        }
        guard !awaitingFirstKeyInfo else { return false }

        var reservedKeyInfo: TornPreparedRequest?
        if keyInfoTask == nil {
            guard let request = requester.prepare("key.info") else { return false }
            reservedKeyInfo = request
        }

        awaitingFirstKeyInfo = true
        pollSequence &+= 1
        let identity = accountSession.identity
        firstFetchGeneration &+= 1
        let generation = firstFetchGeneration
        firstFetchTask?.cancel()
        firstFetchTask = Task { [weak self] in
            await self?.loadKeyInfoIfNeeded(prepared: reservedKeyInfo, expectedIdentity: identity)
            guard let self else { return }
            guard self.firstFetchGeneration == generation else { return }
            self.awaitingFirstKeyInfo = false
            guard !Task.isCancelled,
                  self.accountSession.isCurrent(identity),
                  !self.accountSession.isHalted else { return }
            _ = self.onFetchData?(true)
        }
        return true
    }

    func installPollingTimer() {
        pollTimer.start(every: Double(refreshInterval)) { [weak self] in
            guard let self else { return }
            guard !self.awaitingFirstKeyInfo else { return }
            if self.requester.keyInfo == nil {
                self.startFirstFetch()
                return
            }
            self.refreshKeyInfoIfNeeded()
            _ = self.onFetchData?(false)
            self.onTriggerReferenceData?()
        }
        syncPriceAlertPolling()
        syncForeignStockPolling()
        syncStakeoutPolling()
    }

    func stopPolling() {
        pollTimer.stop()
        stopPriceAlertPolling()
        stopForeignStockPolling(cancelInFlight: true)
        stopStakeoutPolling()
        onCancelUpdateCheck?()
    }

    func stopAllPolling() {
        stopPolling()
        stopForumPolling()
        stopStakeoutPolling()
    }

    func refreshNow() {
        guard !accountSession.isHalted else {
            Self.logger.warning("refreshNow skipped: polling halted on a permanent key error")
            return
        }

        let identity = accountSession.identity
        if lastManualRefreshGeneration == identity.generation,
           let lastManualRefreshAt {
            let elapsed = time.now.timeIntervalSince(lastManualRefreshAt)
            if elapsed >= 0, elapsed < Self.manualRefreshMinInterval {
                return
            }
        }

        guard !awaitingFirstKeyInfo else { return }

        if requester.keyInfo == nil, !accountSession.apiKey.isEmpty, connectivity.isConnected {
            if !pollTimer.isRunning { installPollingTimer() }
            guard startFirstFetch() else { return }
            lastManualRefreshAt = time.now
            lastManualRefreshGeneration = identity.generation
            return
        }

        guard onFetchData?(false) == true else { return }
        lastManualRefreshAt = time.now
        lastManualRefreshGeneration = identity.generation
        if !pollTimer.isRunning {
            installPollingTimer()
        }
    }

    // MARK: - Forum, Price Alert, Foreign Stock, and Stakeout Timers

    func startForumPolling() {
        guard !accountSession.isHalted else { return }
        if forumTimer.isRunning,
           let last = lastForumFetchAt,
           time.now.timeIntervalSince(last) < Double(forumWatch.config.pollingIntervalSeconds) / 2 {
            return
        }
        forumTimer.stop()
        guard !accountSession.apiKey.isEmpty else { return }
        forumWatch.refreshForumWatch()
        installForumTimer()
    }

    func installForumTimer() {
        forumTimer.start(every: Double(forumWatch.config.pollingIntervalSeconds)) { [weak self] in
            self?.forumWatch.refreshForumWatch()
        }
    }

    func syncForumPollingInterval() {
        guard forumTimer.isRunning,
              forumTimer.interval != Double(forumWatch.config.pollingIntervalSeconds) else { return }
        installForumTimer()
    }

    func stopForumPolling() {
        forumTimer.stop()
    }

    func syncPriceAlertPolling() {
        guard pollTimer.isRunning, !accountSession.isHalted, !accountSession.apiKey.isEmpty, hasPriceThresholds else {
            stopPriceAlertPolling()
            return
        }
        guard !priceAlertTimer.isRunning else { return }
        priceAlertTimer.start(every: Self.priceAlertPollInterval) { [weak self] in
            self?.watchlist.refreshPriceAlerts()
        }
    }

    func stopPriceAlertPolling() {
        priceAlertTimer.stop()
    }

    /// Background foreign stock polling runs only while app polling is active, live foreign
    /// stocks are opted in, at least one watch rule is enabled, and restock alerts are enabled.
    /// Turning any of these off stops the timer and cancels any in-flight polling-owned fetch
    /// without interrupting an open panel's initial load or manual refresh.
    func syncForeignStockPolling() {
        guard pollTimer.isRunning, isForeignStockBackgroundPollingEligible else {
            let shouldCancel = !isForeignStockBackgroundPollingEligible
            stopForeignStockPolling(cancelInFlight: shouldCancel)
            return
        }
        guard !foreignStockTimer.isRunning else { return }
        foreignStockTimer.start(every: Self.foreignStockPollInterval) { [weak self] in
            self?.refreshForeignStocksInBackground()
        }
    }

    func stopForeignStockPolling(cancelInFlight: Bool = false) {
        foreignStockTimer.stop()
        if cancelInFlight {
            foreignStocks.cancelBackgroundPollingFetch()
        }
    }

    func refreshForeignStocksInBackground() {
        guard isForeignStockBackgroundPollingEligible else {
            stopForeignStockPolling(cancelInFlight: true)
            return
        }
        Task { [weak self] in
            guard let self, self.isForeignStockBackgroundPollingEligible else { return }
            await self.foreignStocks.refreshIfDue(
                isConnected: self.connectivity.isConnected,
                origin: .backgroundPolling
            )
        }
    }

    func syncStakeoutPolling() {
        guard isStakeoutPollingEligible else {
            stopStakeoutPolling()
            return
        }
        let desiredInterval = Double(stakeouts.config.pollingIntervalSeconds)
        if !stakeoutTimer.isRunning || stakeoutTimer.interval != desiredInterval {
            installStakeoutTimer()
        }
    }

    func startStakeoutPolling() {
        guard isStakeoutPollingEligible else {
            stopStakeoutPolling()
            return
        }
        if stakeoutTimer.isRunning,
           let last = lastStakeoutFetchAt,
           time.now.timeIntervalSince(last) < Double(stakeouts.config.pollingIntervalSeconds) / 2 {
            return
        }
        stakeoutTimer.stop()
        stakeouts.refreshStakeouts()
        installStakeoutTimer()
    }

    func installStakeoutTimer() {
        stakeoutTimer.start(every: Double(stakeouts.config.pollingIntervalSeconds)) { [weak self] in
            self?.stakeouts.refreshStakeouts()
        }
    }

    func stopStakeoutPolling() {
        stakeoutTimer.stop()
    }

    // MARK: - Account-wide errors

    func handleAccountError(_ error: TornAPIError, for endpointID: String) {
        switch error.classification {
        case .permanentKey:
            handlePermanentKeyError(error)
        case .insufficientPermissions:
            errorMsg = error.userMessage
            guard requester.gate.beginPermissionRetry(for: endpointID) else {
                requester.gate.pause(endpointID, for: 3_600, reason: .insufficientPermissions)
                Self.logger.warning("Code 16 persisted after capability refresh for \(endpointID)")
                return
            }
            requester.forgetKeyInfo()
            Self.logger.warning("Refreshing capabilities after code 16 from \(endpointID)")
            if endpointID != "key.info" { startFirstFetch() }
        default:
            handleRecoverableKeyError(error)
        }
    }

    func handlePermanentKeyError(_ error: TornAPIError) {
        onResetAccountScopedState?()
        accountSession.isHalted = true
        keyValidation = .failure(error.userMessage)
        errorMsg = error.userMessage
        stopAllPolling()
        Self.logger.error("Polling halted on permanent key error (code \(error.tornCode ?? -1))")
    }

    func handleRecoverableKeyError(_ error: TornAPIError) {
        let pause = error.pauseDuration ?? 600
        requester.gate.noteAccountWideFailure(error)
        errorMsg = error.userMessage
        stopPolling()
        Self.logger.warning(
            "Polling paused \(Int(pause))s on recoverable key error (code \(error.tornCode ?? -1))"
        )
        keyResumeTask?.cancel()
        keyResumeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(pause))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, !self.accountSession.isHalted, !self.accountSession.apiKey.isEmpty else { return }
                Self.logger.info("Resuming polling after recoverable key error cool-off")
                self.startPolling()
            }
        }
    }

    // MARK: - Key capabilities & validation

    func refreshKeyInfoIfNeeded() {
        guard keyInfoTask == nil, !keyInfoIsFresh else { return }
        Task { [weak self] in await self?.loadKeyInfoIfNeeded() }
    }

    private var keyInfoIsFresh: Bool {
        guard requester.keyInfo != nil, let loadedAt = requester.keyInfoLoadedAt else { return false }
        return time.now.timeIntervalSince(loadedAt) < Self.keyInfoMaxAge
    }

    func loadKeyInfoIfNeeded(
        prepared: TornPreparedRequest? = nil,
        expectedIdentity: AccountIdentity? = nil
    ) async {
        guard canTalkToTorn else { return }
        if let expectedIdentity, !accountSession.isCurrent(expectedIdentity) { return }
        if let existing = keyInfoTask {
            await existing.value
            return
        }
        guard !keyInfoIsFresh, let request = prepared ?? requester.prepare("key.info") else { return }

        let task = Task { [weak self] in
            guard let self,
                  let info = await self.requester.sendDecodable(request, as: TornKeyInfo.Response.self).value?.info
            else { return }
            self.requester.adopt(info, at: self.time.now)
            Self.logger.info("Key capabilities loaded: access level \(info.access.level)")
        }
        keyInfoTask = task
        await task.value
        if keyInfoTask == task { keyInfoTask = nil }
    }

    func validateKey(_ keyOverride: String? = nil) async {
        keyValidationGeneration &+= 1
        let validationGeneration = keyValidationGeneration
        let trimmed = (keyOverride ?? accountSession.apiKey).trimmingCharacters(in: .whitespacesAndNewlines)
        let identity = accountSession.identity
        guard !trimmed.isEmpty else {
            keyValidation = .failure("Enter your Torn API key first.")
            return
        }
        guard connectivity.isConnected else {
            keyValidation = .failure(TornAPIError.offline.userMessage)
            return
        }
        guard requester.url("key.info", key: trimmed) != nil else {
            keyValidation = .failure("Could not build the key-info request.")
            return
        }
        keyValidation = .validating
        guard let request = requester.prepare("key.info", key: trimmed) else {
            keyValidation = .failure(requester.denial("key.info")?.userExplanation
                ?? "Request limit reached. Please try again shortly.")
            return
        }
        Self.logger.info("Validating key via key-info: \(tornRedactedURL(request.url))")

        let result = await requester.sendDecodable(request, as: TornKeyInfo.Response.self)
        guard keyValidationGeneration == validationGeneration,
              accountSession.isCurrent(identity) else { return }
        switch result {
        case .loaded(let response):
            let info = response.info
            if trimmed == accountSession.apiKey.trimmingCharacters(in: .whitespacesAndNewlines) {
                requester.adopt(info, at: time.now)
            }
            keyValidation = .success(KeyValidator.validate(info))
            Self.logger.info("Key validated: access level \(info.access.level)")
        case .failed(.api(let error)):
            keyValidation = .failure(error.userMessage)
        case .failed(.http(let status)):
            keyValidation = .failure("Torn returned HTTP \(status). Please try again.")
        case .failed(.transport(let error?)):
            keyValidation = .failure(error.userMessage)
        case .superseded:
            keyValidation = .idle
        case .failed, .nothingToServe, .skipped:
            keyValidation = .failure("Couldn't read Torn's response. Please try again.")
        }
    }
}
