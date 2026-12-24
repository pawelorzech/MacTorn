import Foundation
import Observation

enum CommunityFeedFetchOrigin: Equatable, Sendable {
    case foreground
    case backgroundPolling
}

/// Shared refresh lifecycle controller for opt-in community feed stores.
/// Manages cooldown checks, origin-filtered cancellation, and generation-gated fetch execution.
@MainActor @Observable
final class CommunityFeedRefreshController {
    static let defaultMinimumRefreshCooldown: TimeInterval = 60

    @ObservationIgnored let minimumRefreshCooldown: TimeInterval
    @ObservationIgnored private let time: TimeSource
    @ObservationIgnored private(set) var generation: UInt = 0
    @ObservationIgnored private(set) var fetchTask: Task<Void, Never>?
    @ObservationIgnored private(set) var activeFetchOrigin: CommunityFeedFetchOrigin?

    private(set) var isLoading = false
    private(set) var lastAttemptAt: Date?
    private(set) var nextAllowedAttemptAt: Date?

    init(
        time: TimeSource = SystemTimeSource(),
        minimumRefreshCooldown: TimeInterval = CommunityFeedRefreshController.defaultMinimumRefreshCooldown
    ) {
        self.time = time
        self.minimumRefreshCooldown = minimumRefreshCooldown
    }

    var canRefreshNow: Bool {
        secondsUntilNextRefresh() == 0
    }

    func secondsUntilNextRefresh(at now: Date? = nil) -> Int {
        let reference = now ?? time.now
        let remaining: TimeInterval
        if let nextAllowedAttemptAt {
            remaining = nextAllowedAttemptAt.timeIntervalSince(reference)
        } else if let lastAttemptAt {
            let elapsed = max(0, reference.timeIntervalSince(lastAttemptAt))
            remaining = minimumRefreshCooldown - elapsed
        } else {
            return 0
        }
        guard remaining > 0 else { return 0 }
        return Int(ceil(remaining))
    }

    func setNextAllowedAttemptAt(_ date: Date?) {
        nextAllowedAttemptAt = date
    }

    /// Cancels an in-flight fetch only if it was started by background polling,
    /// leaving foreground loads and manual refreshes untouched.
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

    func startAndAwaitFetch<Outcome>(
        origin: CommunityFeedFetchOrigin,
        isEnabled: @escaping @MainActor () -> Bool,
        prepare: (Date) -> (@MainActor () async -> Outcome),
        onComplete: @escaping @MainActor (Outcome, Date) -> (() -> Void)?
    ) async {
        let task = startFetch(
            origin: origin,
            isEnabled: isEnabled,
            prepare: prepare,
            onComplete: onComplete
        )
        await task?.value
    }

    func startAndAwaitFetch<Outcome>(
        origin: CommunityFeedFetchOrigin,
        isEnabled: @escaping @MainActor () -> Bool,
        operation: @escaping @MainActor () async -> Outcome,
        onComplete: @escaping @MainActor (Outcome, Date) -> (() -> Void)?
    ) async {
        let task = startFetch(
            origin: origin,
            isEnabled: isEnabled,
            operation: operation,
            onComplete: onComplete
        )
        await task?.value
    }

    @discardableResult
    func startFetch<Outcome>(
        origin: CommunityFeedFetchOrigin,
        isEnabled: @escaping @MainActor () -> Bool,
        operation: @escaping @MainActor () async -> Outcome,
        onComplete: @escaping @MainActor (Outcome, Date) -> (() -> Void)?
    ) -> Task<Void, Never>? {
        startFetch(
            origin: origin,
            isEnabled: isEnabled,
            prepare: { _ in operation },
            onComplete: onComplete
        )
    }

    @discardableResult
    func startFetch<Outcome>(
        origin: CommunityFeedFetchOrigin,
        isEnabled: @escaping @MainActor () -> Bool,
        prepare: (Date) -> (@MainActor () async -> Outcome),
        onComplete: @escaping @MainActor (Outcome, Date) -> (() -> Void)?
    ) -> Task<Void, Never>? {
        guard isEnabled(), !isLoading else { return nil }
        generation &+= 1
        let token = generation
        isLoading = true
        activeFetchOrigin = origin
        let startedAt = time.now
        lastAttemptAt = startedAt
        let operation = prepare(startedAt)

        let task = Task { [weak self] in
            guard let self else { return }
            let outcome = await operation()
            guard self.generation == token, isEnabled(), !Task.isCancelled else { return }

            let completedAt = self.time.now
            let postFinish = onComplete(outcome, completedAt)
            self.isLoading = false
            self.fetchTask = nil
            self.activeFetchOrigin = nil
            postFinish?()
        }
        fetchTask = task
        return task
    }
}
