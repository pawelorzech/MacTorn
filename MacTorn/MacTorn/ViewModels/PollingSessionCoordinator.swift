import Foundation
import Observation
import os.log

/// Owns polling timers (`pollTimer`, `forumTimer`, `priceAlertTimer`, `foreignStockTimer`,
/// `stakeoutTimer`), key-capability handshake state, key validation state, manual refresh
/// debouncing, and account-wide error handling.
@MainActor
@Observable
final class PollingSessionCoordinator: AccountResettable {
    private static let logger = Logger(subsystem: TornConstants.logSubsystem, category: "PollingSession")

    nonisolated static let refreshIntervals = [30, 60, 120]
    static let manualRefreshMinInterval: TimeInterval = 3
    static let keyInfoMaxAge: TimeInterval = 3_600
    static let priceAlertPollInterval: TimeInterval = 300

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
    @ObservationIgnored let pollTimer = RepeatingTimer()
    @ObservationIgnored let forumTimer = RepeatingTimer()
    @ObservationIgnored let priceAlertTimer = RepeatingTimer()
    /// Runs only while polling does, live foreign stocks are enabled, and at least one watch rule is enabled.
    @ObservationIgnored let foreignStockTimer = RepeatingTimer()
    /// Runs only while polling does and at least one NPC loot or Loot Rangers alert is enabled.
    @ObservationIgnored let npcLootTimer = RepeatingTimer()
    /// Runs only while authenticated, unpaused, and at least one player is staked out.
    @ObservationIgnored let stakeoutTimer = RepeatingTimer()
    /// Runs only while the Ranked War enemy roster is expanded with an opt-in poll cadence.
    @ObservationIgnored let enemyRosterTimer = RepeatingTimer()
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
    @ObservationIgnored private var resumeForumPollingAfterKeyCoolOff = false
    @ObservationIgnored var keyResumeSleep: @Sendable (TimeInterval) async throws -> Void = {
        try await Task.sleep(for: .seconds($0))
    }
    @ObservationIgnored var updateCheckTask: Task<Void, Never>?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let time: TimeSource
    @ObservationIgnored private let connectivity: NetworkConnectivity
    @ObservationIgnored private let accountSession: AccountSessionStore
    @ObservationIgnored private let requester: TornRequester
    @ObservationIgnored private let watchlist: MarketWatchService
    @ObservationIgnored private let forumWatch: ForumWatchService
    @ObservationIgnored private let stakeouts: StakeoutService

    @ObservationIgnored var onRefreshIntervalChanged: ((Int) -> Void)?
    @ObservationIgnored var onFetchData: ((Bool) -> Bool)?
    @ObservationIgnored var onTriggerReferenceData: (() -> Void)?
    @ObservationIgnored var onResetAccountScopedState: (() -> Void)?
    @ObservationIgnored var onRefreshForumWatch: (() -> Void)?
    @ObservationIgnored var onRefreshPriceAlerts: (() -> Void)?
    @ObservationIgnored var onRefreshStakeouts: (() -> Void)?
    @ObservationIgnored var onSyncForeignStockPolling: (() -> Void)?
    @ObservationIgnored var onStopForeignStockPolling: ((Bool) -> Void)?
    @ObservationIgnored var onSyncNPCLootPolling: (() -> Void)?
    @ObservationIgnored var onStopNPCLootPolling: ((Bool) -> Void)?
    @ObservationIgnored var lastFetchTimeProvider: () -> Date

    init(
        defaults: UserDefaults,
        time: TimeSource,
        connectivity: NetworkConnectivity,
        accountSession: AccountSessionStore,
        requester: TornRequester,
        watchlist: MarketWatchService,
        forumWatch: ForumWatchService,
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
        self.stakeouts = stakeouts
        self.lastFetchTimeProvider = lastFetchTimeProvider

        if let rawStored = defaults.object(forKey: "refreshInterval") {
            if let stored = rawStored as? Int, Self.refreshIntervals.contains(stored) {
                self.refreshInterval = stored
            } else {
                self.refreshInterval = 30
                defaults.set(30, forKey: "refreshInterval")
            }
        }
    }

    struct BackupState {
        let refreshInterval: Int
        let rawEntry: UserDefaultsBackupEntry
    }

    func captureBackupState() -> BackupState {
        BackupState(
            refreshInterval: refreshInterval,
            rawEntry: defaults.captureBackupEntry(forKey: "refreshInterval")
        )
    }

    @discardableResult
    func restoreBackupState(_ state: BackupState) -> Bool {
        refreshInterval = state.refreshInterval
        return defaults.restoreBackupEntry(state.rawEntry)
    }

    private var canTalkToTorn: Bool {
        accountSession.canTalkToTorn(using: connectivity)
    }

    var hasPriceThresholds: Bool {
        watchlist.items.contains { $0.priceThreshold != nil }
    }

    /// Stakeout polling runs only when authenticated, not halted on a permanent key error,
    /// not paused by the user, and at least one player is being watched.
    var isStakeoutPollingEligible: Bool {
        !accountSession.isHydratingCredentials
            && !accountSession.isHalted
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
        stopForumPolling()
        lastForumFetchAt = nil
        stopPriceAlertPolling()
        stopForeignStockPollingForCoordinator()
        stopNPCLootPollingForCoordinator()
        stopStakeoutPolling()
        lastStakeoutFetchAt = nil
        enemyRosterTimer.stop()
        keyResumeTask?.cancel()
        keyResumeTask = nil
        resumeForumPollingAfterKeyCoolOff = false
    }

    // MARK: - Polling lifecycle

    func startPolling() {
        guard !accountSession.isHydratingCredentials else {
            Self.logger.debug("startPolling skipped: credentials are still hydrating")
            return
        }
        guard !accountSession.isHalted else {
            Self.logger.warning("startPolling skipped: polling halted on a permanent key error")
            return
        }
        if pollTimer.isRunning,
           time.now.timeIntervalSince(lastFetchTimeProvider()) < Double(refreshInterval) / 2 {
            return
        }
        installPollingTimer()
        let hasCapabilities = requester.keyInfo != nil && !accountSession.apiKey.isEmpty && connectivity.isConnected
        if hasCapabilities {
            refreshKeyInfoIfNeeded()
        }
        let started = startFirstFetch()
        if hasCapabilities && !started {
            onTriggerReferenceData?()
        }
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
        onSyncForeignStockPolling?()
        onSyncNPCLootPolling?()
        syncStakeoutPolling()
    }

    func stopPolling() {
        pollTimer.stop()
        stopForumPolling()
        stopPriceAlertPolling()
        stopForeignStockPollingForCoordinator()
        stopNPCLootPollingForCoordinator()
        stopStakeoutPolling()
        enemyRosterTimer.stop()
        updateCheckTask?.cancel()
    }

    private func stopForeignStockPollingForCoordinator() {
        if let onStopForeignStockPolling {
            onStopForeignStockPolling(true)
        } else {
            foreignStockTimer.stop()
        }
    }

    private func stopNPCLootPollingForCoordinator() {
        if let onStopNPCLootPolling {
            onStopNPCLootPolling(true)
        } else {
            npcLootTimer.stop()
        }
    }

    func refreshNow() {
        guard !accountSession.isHydratingCredentials else {
            Self.logger.debug("refreshNow skipped: credentials are still hydrating")
            return
        }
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

        if !accountSession.apiKey.isEmpty, connectivity.isConnected {
            refreshKeyInfoIfNeeded()
        }

        guard onFetchData?(false) == true else { return }
        lastManualRefreshAt = time.now
        lastManualRefreshGeneration = identity.generation
        if !pollTimer.isRunning {
            installPollingTimer()
        }
    }

    // MARK: - Forum, Stakeout & Price Alert Timers

    private func startPollingWithHalfIntervalGuard(
        timer: RepeatingTimer,
        lastFetchAt: Date?,
        interval: TimeInterval,
        refresh: (() -> Void)?,
        installTimer: () -> Void
    ) {
        if timer.isRunning,
           let lastFetchAt,
           time.now.timeIntervalSince(lastFetchAt) < interval / 2 {
            return
        }
        timer.stop()
        refresh?()
        installTimer()
    }

    func startForumPolling() {
        guard !accountSession.isHydratingCredentials else { return }
        guard !accountSession.isHalted else { return }
        guard !accountSession.apiKey.isEmpty else {
            stopForumPolling()
            return
        }
        startPollingWithHalfIntervalGuard(
            timer: forumTimer,
            lastFetchAt: lastForumFetchAt,
            interval: Double(forumWatch.config.pollingIntervalSeconds),
            refresh: onRefreshForumWatch,
            installTimer: installForumTimer
        )
    }

    func installForumTimer() {
        forumTimer.start(every: Double(forumWatch.config.pollingIntervalSeconds)) { [weak self] in
            self?.onRefreshForumWatch?()
        }
    }

    func stopForumPolling() {
        forumTimer.stop()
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
        startPollingWithHalfIntervalGuard(
            timer: stakeoutTimer,
            lastFetchAt: lastStakeoutFetchAt,
            interval: Double(stakeouts.config.pollingIntervalSeconds),
            refresh: onRefreshStakeouts,
            installTimer: installStakeoutTimer
        )
    }

    func installStakeoutTimer() {
        stakeoutTimer.start(every: Double(stakeouts.config.pollingIntervalSeconds)) { [weak self] in
            self?.onRefreshStakeouts?()
        }
    }

    func stopStakeoutPolling() {
        stakeoutTimer.stop()
    }

    func syncPriceAlertPolling() {
        guard pollTimer.isRunning, !accountSession.isHalted, !accountSession.apiKey.isEmpty, hasPriceThresholds else {
            stopPriceAlertPolling()
            return
        }
        guard !priceAlertTimer.isRunning else { return }
        priceAlertTimer.start(every: Self.priceAlertPollInterval) { [weak self] in
            self?.onRefreshPriceAlerts?()
        }
    }

    func stopPriceAlertPolling() {
        priceAlertTimer.stop()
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
        requester.forgetKeyInfo()
        onResetAccountScopedState?()
        accountSession.isHalted = true
        keyValidation = .failure(error.userMessage)
        errorMsg = error.userMessage
        stopPolling()
        Self.logger.error("Polling halted on permanent key error (code \(error.tornCode ?? -1))")
    }

    func handleRecoverableKeyError(_ error: TornAPIError) {
        let pause = error.pauseDuration ?? 600
        let shouldResumeForumPolling = resumeForumPollingAfterKeyCoolOff || forumTimer.isRunning
        requester.gate.noteAccountWideFailure(error)
        errorMsg = error.userMessage
        stopPolling()
        resumeForumPollingAfterKeyCoolOff = shouldResumeForumPolling
        Self.logger.warning(
            "Polling paused \(Int(pause))s on recoverable key error (code \(error.tornCode ?? -1))"
        )
        keyResumeTask?.cancel()
        let sleep = keyResumeSleep
        keyResumeTask = Task { [weak self] in
            try? await sleep(pause)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                let shouldResumeForum = self.resumeForumPollingAfterKeyCoolOff
                self.resumeForumPollingAfterKeyCoolOff = false
                guard !self.accountSession.isHalted, !self.accountSession.apiKey.isEmpty else { return }
                Self.logger.info("Resuming polling after recoverable key error cool-off")
                self.startPolling()
                if shouldResumeForum {
                    self.startForumPolling()
                }
            }
        }
    }

    // MARK: - Key capabilities & validation

    func refreshKeyInfoIfNeeded() {
        guard keyInfoTask == nil, !keyInfoIsFresh else { return }
        Task { [weak self] in await self?.loadKeyInfoIfNeeded() }
    }

    private var keyInfoIsFresh: Bool {
        guard requester.keyInfo != nil,
              !requester.isKeyInfoFromCache,
              let loadedAt = requester.keyInfoLoadedAt else { return false }
        let age = time.now.timeIntervalSince(loadedAt)
        return age >= 0 && age < Self.keyInfoMaxAge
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
            let expanded = self.requester.adopt(info, at: self.time.now)
            Self.logger.info("Key capabilities loaded: access level \(info.access.level)")
            if expanded,
               !Task.isCancelled,
               self.accountSession.isCurrent(request.identity),
               !self.accountSession.isHalted {
                Self.logger.info("Key capabilities expanded; triggering follow-up refresh")
                if !self.awaitingFirstKeyInfo {
                    _ = self.onFetchData?(false)
                }
                self.onTriggerReferenceData?()
            }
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
            keyValidation = .failure(requester.denial("key.info", key: trimmed)?.userExplanation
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
                let expanded = requester.adopt(info, at: time.now)
                let clearedPermissionPauses: Set<String> = expanded ? [] : requester.gate.clearPermissionPauses()
                if !clearedPermissionPauses.isEmpty {
                    requester.makeDue(Array(clearedPermissionPauses))
                }
                if (expanded || !clearedPermissionPauses.isEmpty), !accountSession.isHalted {
                    Self.logger.info("Validated key expanded capabilities or cleared permission pauses; triggering follow-up refresh")
                    _ = onFetchData?(false)
                    onTriggerReferenceData?()
                }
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
