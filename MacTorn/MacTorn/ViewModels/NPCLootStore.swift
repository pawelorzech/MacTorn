import Foundation
import Observation

/// Manages the opt-in community NPC loot feed (Loot Rangers with YATA fallback),
/// enforces a 60-second refresh cooldown with exponential backoff and 429/Retry-After
/// handling, and preserves the last valid snapshot on transient errors. Strictly off by
/// default so MacTorn sends zero third-party requests until the user opts in via Settings › Modules.
@MainActor @Observable
final class NPCLootStore {
    enum FetchOrigin: Equatable, Sendable {
        case foreground
        case backgroundPolling
    }

    static let minimumRefreshCooldown: TimeInterval = 60
    /// Exponential backoff steps after consecutive failed refreshes: 2m, 5m, 10m, 30m.
    static let failureBackoffLadder: [TimeInterval] = [120, 300, 600, 1_800]

    @ObservationIgnored private let service: NPCLootService
    @ObservationIgnored private let preferences: PreferencesStore
    @ObservationIgnored private let time: TimeSource
    @ObservationIgnored private var generation: UInt = 0
    @ObservationIgnored private(set) var fetchTask: Task<Void, Never>?
    @ObservationIgnored private(set) var activeFetchOrigin: FetchOrigin?
    @ObservationIgnored private var providerRetryAfter: [NPCLootProvider: Date] = [:]
    @ObservationIgnored var onSnapshotUpdated: ((NPCLootSnapshot) -> Void)?
    @ObservationIgnored var onEnabledChanged: (() -> Void)?

    var isEnabled: Bool {
        preferences.npcLootTimersEnabled
    }

    private(set) var snapshot: NPCLootSnapshot? {
        didSet {
            snapshotVersion &+= 1
        }
    }
    /// Monotonic version bumped whenever `snapshot` updates, enabling O(1) cache invalidation.
    private(set) var snapshotVersion: UInt = 0
    private(set) var isLoading = false
    private(set) var statusNotice: String?
    private(set) var lastAttemptAt: Date?
    private(set) var nextAllowedAttemptAt: Date?
    private(set) var consecutiveFailures = 0

    init(
        session: NetworkSession = URLSession.shared,
        preferences: PreferencesStore,
        time: TimeSource = SystemTimeSource(),
        providers: [NPCLootProvider] = NPCLootProvider.fallbackOrder
    ) {
        self.service = NPCLootService(session: session, providers: providers)
        self.preferences = preferences
        self.time = time
    }

    convenience init(
        session: NetworkSession = URLSession.shared,
        defaults: UserDefaults = .standard,
        time: TimeSource = SystemTimeSource(),
        providers: [NPCLootProvider] = NPCLootProvider.fallbackOrder
    ) {
        self.init(
            session: session,
            preferences: PreferencesStore(defaults: defaults),
            time: time,
            providers: providers
        )
    }

    /// Enables or disables community NPC loot feed fetching. Disabling immediately cancels
    /// any in-flight request and suppresses further third-party calls.
    func setEnabled(_ enabled: Bool) {
        guard preferences.npcLootTimersEnabled != enabled else { return }
        preferences.npcLootTimersEnabled = enabled
        if !enabled {
            cancel()
            statusNotice = nil
        }
        onEnabledChanged?()
    }

    /// Absolute date at which manual or automatic refresh becomes allowed again,
    /// derived from observable attempt timestamps without reading `@ObservationIgnored` `time`.
    var refreshGateDate: Date? {
        if let nextAllowedAttemptAt {
            return nextAllowedAttemptAt
        }
        if let lastAttemptAt {
            return lastAttemptAt.addingTimeInterval(Self.minimumRefreshCooldown)
        }
        return nil
    }

    var canRefreshNow: Bool {
        secondsUntilNextRefresh() == 0
    }

    func canRefresh(at now: Date) -> Bool {
        secondsUntilNextRefresh(at: now) == 0
    }

    func secondsUntilNextRefresh(at now: Date? = nil) -> Int {
        let reference = now ?? time.now
        guard let gateDate = refreshGateDate else { return 0 }
        let remaining = gateDate.timeIntervalSince(reference)
        guard remaining > 0 else { return 0 }
        return Int(ceil(remaining))
    }

    /// Refreshes NPC loot data if enabled, connected, idle, and past the cooldown/backoff window.
    func refreshIfDue(isConnected: Bool, origin: FetchOrigin = .foreground) async {
        guard isEnabled, isConnected, !isLoading, canRefreshNow else { return }
        await startAndAwaitFetch(origin: origin)
    }

    /// Triggered by the user's manual refresh button; respects opt-in and cooldown/backoff.
    func refreshManually(isConnected: Bool) {
        guard isEnabled, !isLoading else { return }
        guard isConnected else {
            statusNotice = snapshot == nil
                ? "No internet connection. Reconnect to load NPC loot timers."
                : "No internet connection. Showing the last valid loot timers."
            return
        }
        guard canRefreshNow else { return }
        startFetchTask(origin: .foreground)
    }

    /// Cancels an in-flight fetch only if it was started by background alert polling,
    /// leaving foreground Attacks-tab loads and manual refreshes untouched.
    func cancelBackgroundPollingFetch() {
        guard activeFetchOrigin == .backgroundPolling else { return }
        cancel()
    }

    func cancel() {
        generation &+= 1
        fetchTask?.cancel()
        fetchTask = nil
        activeFetchOrigin = nil
        isLoading = false
    }

    /// Injects a snapshot directly in unit tests without hitting the network.
    func adoptSnapshotForTesting(_ newSnapshot: NPCLootSnapshot?) {
        snapshot = newSnapshot
        if let newSnapshot {
            onSnapshotUpdated?(newSnapshot)
        }
    }

    private func activeSkippedProviders(at now: Date) -> Set<NPCLootProvider> {
        providerRetryAfter = providerRetryAfter.filter { $0.value > now }
        return Set(providerRetryAfter.keys)
    }

    private func recordProviderRetryAfter(_ delays: [NPCLootProvider: TimeInterval], at now: Date) {
        for (provider, delay) in delays where delay > 0 {
            let until = now.addingTimeInterval(delay)
            if let existing = providerRetryAfter[provider], existing > until {
                continue
            }
            providerRetryAfter[provider] = until
        }
    }

    private func startAndAwaitFetch(origin: FetchOrigin) async {
        let task = startFetchTask(origin: origin)
        await task?.value
    }

    @discardableResult
    private func startFetchTask(origin: FetchOrigin) -> Task<Void, Never>? {
        guard isEnabled, !isLoading else { return nil }
        generation &+= 1
        let token = generation
        isLoading = true
        activeFetchOrigin = origin
        let startedAt = time.now
        lastAttemptAt = startedAt
        nextAllowedAttemptAt = startedAt.addingTimeInterval(Self.minimumRefreshCooldown)
        let skipped = activeSkippedProviders(at: startedAt)

        let task = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.service.fetchLatest(now: self.time.now, skipping: skipped)
            guard self.generation == token, self.isEnabled, !Task.isCancelled else { return }

            let completedAt = self.time.now
            var loadedSnapshot: NPCLootSnapshot?
            switch outcome {
            case .loaded(let newSnapshot, let fallbackNotice, let providerDelays):
                self.recordProviderRetryAfter(providerDelays, at: completedAt)
                self.consecutiveFailures = 0
                self.nextAllowedAttemptAt = completedAt.addingTimeInterval(Self.minimumRefreshCooldown)
                self.snapshot = newSnapshot
                self.statusNotice = fallbackNotice
                loadedSnapshot = newSnapshot
            case .failed(let message, let retryAfter, let providerDelays):
                self.recordProviderRetryAfter(providerDelays, at: completedAt)
                self.consecutiveFailures += 1
                let ladderIndex = min(self.consecutiveFailures, Self.failureBackoffLadder.count) - 1
                let backoffDelay = Self.failureBackoffLadder[ladderIndex]
                let effectiveDelay = max(backoffDelay, retryAfter ?? 0)
                self.nextAllowedAttemptAt = completedAt.addingTimeInterval(effectiveDelay)
                if self.snapshot != nil {
                    self.statusNotice = "\(message) Showing the last valid timers."
                } else {
                    self.statusNotice = message
                }
            }
            self.isLoading = false
            self.fetchTask = nil
            self.activeFetchOrigin = nil
            if let loadedSnapshot {
                self.onSnapshotUpdated?(loadedSnapshot)
            }
        }
        fetchTask = task
        return task
    }
}
