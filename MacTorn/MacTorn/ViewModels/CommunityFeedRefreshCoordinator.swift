import Foundation
import Observation

/// Distinguishes user-initiated or tab-visible refreshes from background alert polling
/// so stopping background polling never cancels an in-flight foreground load.
enum CommunityFeedFetchOrigin: Equatable, Sendable {
    case foreground
    case backgroundPolling
}

/// Shared cooldown and failure backoff defaults for opt-in community feeds.
enum CommunityFeedRefreshPolicy {
    static let minimumRefreshCooldown: TimeInterval = 60
    /// Exponential backoff steps after consecutive failed refreshes: 2m, 5m, 10m, 30m.
    static let failureBackoffLadder: [TimeInterval] = [120, 300, 600, 1_800]
}

/// Feed-specific status notices used by `CommunityFeedRefreshCoordinator`.
struct CommunityFeedRefreshMessages: Sendable {
    let offlineWithoutSnapshot: String
    let offlineWithSnapshot: String
    let cachedSnapshotSuffix: String
}

/// Shared `@MainActor` refresh lifecycle coordinator for opt-in community feeds.
/// Owns generation-gated task cancellation, 60-second refresh cooldowns, `RetryBackoff`
/// state, and per-provider `Retry-After` skip windows while preserving `@Observable` reactivity.
@MainActor @Observable
final class CommunityFeedRefreshCoordinator<
    Provider: CommunityFeedProvider,
    Snapshot: Equatable & Sendable
> {
    typealias FetchOrigin = CommunityFeedFetchOrigin
    typealias FetchHandler = @Sendable (Date, Set<Provider>) async -> CommunityFeedFetchOutcome<Provider, Snapshot>

    static var minimumRefreshCooldown: TimeInterval { CommunityFeedRefreshPolicy.minimumRefreshCooldown }
    static var failureBackoffLadder: [TimeInterval] { CommunityFeedRefreshPolicy.failureBackoffLadder }

    @ObservationIgnored private let time: TimeSource
    @ObservationIgnored private let providers: [Provider]
    @ObservationIgnored private let messages: CommunityFeedRefreshMessages
    @ObservationIgnored private let isEnabledProvider: @MainActor () -> Bool
    @ObservationIgnored private let fetch: FetchHandler
    @ObservationIgnored private var generation: UInt = 0
    @ObservationIgnored private(set) var fetchTask: Task<Void, Never>?
    @ObservationIgnored private(set) var activeFetchOrigin: FetchOrigin?
    @ObservationIgnored private var providerRetryAfter: [Provider: Date] = [:]
    @ObservationIgnored var onSnapshotUpdated: ((Snapshot) -> Void)?

    private(set) var snapshot: Snapshot? {
        didSet {
            snapshotVersion &+= 1
        }
    }
    /// Monotonic version bumped whenever `snapshot` updates, enabling O(1) change detection.
    private(set) var snapshotVersion: UInt = 0
    private(set) var isLoading = false
    private(set) var statusNotice: String?
    private(set) var lastAttemptAt: Date?
    private(set) var nextAllowedAttemptAt: Date?
    private(set) var backoff: RetryBackoff

    var consecutiveFailures: Int {
        backoff.failures
    }

    init(
        time: TimeSource = SystemTimeSource(),
        providers: [Provider] = [],
        backoffLadder: [TimeInterval] = CommunityFeedRefreshPolicy.failureBackoffLadder,
        messages: CommunityFeedRefreshMessages,
        isEnabled: @escaping @MainActor () -> Bool,
        fetch: @escaping FetchHandler
    ) {
        self.time = time
        self.providers = providers
        self.backoff = RetryBackoff(ladder: backoffLadder)
        self.messages = messages
        self.isEnabledProvider = isEnabled
        self.fetch = fetch
    }

    var canRefreshNow: Bool {
        secondsUntilNextRefresh() == 0
    }

    func secondsUntilNextRefresh(at now: Date? = nil) -> Int {
        let reference = now ?? time.now
        let gateDate: Date?
        if let nextAllowedAttemptAt {
            gateDate = nextAllowedAttemptAt
        } else if let lastAttemptAt {
            gateDate = lastAttemptAt.addingTimeInterval(Self.minimumRefreshCooldown)
        } else {
            gateDate = nil
        }
        guard let gateDate else { return 0 }
        let remaining = gateDate.timeIntervalSince(reference)
        guard remaining > 0 else { return 0 }
        return Int(ceil(remaining))
    }

    /// Refreshes the feed if enabled, connected, idle, and past the cooldown/backoff window.
    func refreshIfDue(isConnected: Bool, origin: FetchOrigin = .foreground) async {
        guard isEnabledProvider(), isConnected, !isLoading, canRefreshNow else { return }
        await startAndAwaitFetch(origin: origin)
    }

    /// Triggered by a user's manual refresh action; respects opt-in and cooldown/backoff.
    func refreshManually(isConnected: Bool) {
        guard isEnabledProvider(), !isLoading else { return }
        guard isConnected else {
            statusNotice = snapshot == nil
                ? messages.offlineWithoutSnapshot
                : messages.offlineWithSnapshot
            return
        }
        guard canRefreshNow else { return }
        startFetchTask(origin: .foreground)
    }

    /// Cancels an in-flight fetch only if it was started by background polling,
    /// leaving foreground loads and manual refreshes untouched.
    func cancelBackgroundPollingFetch() {
        guard activeFetchOrigin == .backgroundPolling else { return }
        cancel()
    }

    func cancel(clearStatusNotice: Bool = false) {
        generation &+= 1
        fetchTask?.cancel()
        fetchTask = nil
        activeFetchOrigin = nil
        isLoading = false
        if clearStatusNotice {
            statusNotice = nil
        }
    }

    /// Injects a snapshot directly in unit tests without hitting the network.
    func adoptSnapshotForTesting(_ newSnapshot: Snapshot?) {
        snapshot = newSnapshot
        if let newSnapshot {
            onSnapshotUpdated?(newSnapshot)
        }
    }

    private func activeSkippedProviders(at now: Date) -> Set<Provider> {
        providerRetryAfter = providerRetryAfter.filter { $0.value > now }
        return Set(providerRetryAfter.keys)
    }

    private func recordProviderRetryAfter(_ delays: [Provider: TimeInterval], at now: Date) {
        for (provider, delay) in delays where delay > 0 {
            let until = now.addingTimeInterval(delay)
            if let existing = providerRetryAfter[provider], existing > until {
                continue
            }
            providerRetryAfter[provider] = until
        }
    }

    /// Returns a global `Retry-After` floor only when every configured provider is
    /// currently gated by an active cooldown (including previously skipped providers),
    /// using the earliest time any provider becomes eligible again. When at least one
    /// provider is ungated, returns `nil` so the normal failure ladder retries it.
    private func globalRetryAfterFloor(
        reportedRetryAfter: TimeInterval?,
        at now: Date
    ) -> TimeInterval? {
        providerRetryAfter = providerRetryAfter.filter { $0.value > now }
        guard !providers.isEmpty else { return reportedRetryAfter }

        var earliestEligibleAt: Date?
        for provider in providers {
            guard let gatedUntil = providerRetryAfter[provider], gatedUntil > now else {
                return nil
            }
            if let existing = earliestEligibleAt {
                earliestEligibleAt = min(existing, gatedUntil)
            } else {
                earliestEligibleAt = gatedUntil
            }
        }
        guard let earliestEligibleAt else { return nil }
        return earliestEligibleAt.timeIntervalSince(now)
    }

    private func startAndAwaitFetch(origin: FetchOrigin) async {
        let task = startFetchTask(origin: origin)
        await task?.value
    }

    @discardableResult
    private func startFetchTask(origin: FetchOrigin) -> Task<Void, Never>? {
        guard isEnabledProvider(), !isLoading else { return nil }
        generation &+= 1
        let token = generation
        isLoading = true
        activeFetchOrigin = origin
        let startedAt = time.now
        lastAttemptAt = startedAt
        nextAllowedAttemptAt = startedAt.addingTimeInterval(Self.minimumRefreshCooldown)
        let skipped = activeSkippedProviders(at: startedAt)
        let fetch = self.fetch

        let task = Task { [weak self] in
            guard let self else { return }
            let outcome = await fetch(self.time.now, skipped)
            guard self.generation == token, self.isEnabledProvider(), !Task.isCancelled else { return }

            let completedAt = self.time.now
            var loadedSnapshot: Snapshot?
            switch outcome {
            case .loaded(let newSnapshot, let fallbackNotice, let providerDelays):
                self.recordProviderRetryAfter(providerDelays, at: completedAt)
                self.backoff.succeed()
                self.nextAllowedAttemptAt = completedAt.addingTimeInterval(Self.minimumRefreshCooldown)
                self.snapshot = newSnapshot
                self.statusNotice = fallbackNotice
                loadedSnapshot = newSnapshot
            case .failed(let message, let retryAfter, let providerDelays):
                self.recordProviderRetryAfter(providerDelays, at: completedAt)
                let globalRetryAfter = self.globalRetryAfterFloor(
                    reportedRetryAfter: retryAfter,
                    at: completedAt
                )
                self.backoff.fail(at: completedAt, minimumDelay: globalRetryAfter)
                self.nextAllowedAttemptAt = self.backoff.retryAfter
                if self.snapshot != nil {
                    self.statusNotice = "\(message) \(self.messages.cachedSnapshotSuffix)"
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
