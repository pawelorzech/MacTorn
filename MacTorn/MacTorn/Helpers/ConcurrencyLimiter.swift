import Foundation

/// Shared 4-request concurrency limiter used by both polling batch helpers (watchlist,
/// forum watch) and independent companion feature tasks so parallel refreshes never
/// burst Torn API rate limits.
@MainActor
final class ConcurrencyLimiter {
    /// Default maximum number of concurrent requests allowed in flight.
    nonisolated static let defaultLimit = 4

    private let limit: Int
    private var active = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(limit: Int = ConcurrencyLimiter.defaultLimit) {
        precondition(limit > 0)
        self.limit = limit
    }

    /// Acquires a concurrency permit, runs `operation`, and releases the permit on exit.
    /// Returns `nil` without executing `operation` if the task is cancelled before or while
    /// waiting for a permit.
    func withPermit<T>(_ operation: @MainActor () async -> T) async -> T? {
        guard await acquire() else { return nil }
        defer { release() }
        guard !Task.isCancelled else { return nil }
        return await operation()
    }

    /// Runs an async operation over a snapshot of inputs without ever having more than
    /// `limit` child tasks in flight. Cancellation prevents queued inputs from starting and
    /// is also propagated to the currently-running children.
    nonisolated static func run<Element: Sendable>(
        _ elements: [Element],
        limit: Int = defaultLimit,
        operation: @escaping @Sendable (Element) async -> Void
    ) async {
        precondition(limit > 0)
        guard !elements.isEmpty, !Task.isCancelled else { return }

        await withTaskGroup(of: Void.self) { group in
            var iterator = elements.makeIterator()

            for _ in 0..<min(limit, elements.count) {
                guard !Task.isCancelled, let element = iterator.next() else { break }
                group.addTask {
                    guard !Task.isCancelled else { return }
                    await operation(element)
                }
            }

            while await group.next() != nil {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    break
                }
                guard let element = iterator.next() else { continue }
                group.addTask {
                    guard !Task.isCancelled else { return }
                    await operation(element)
                }
            }
        }
    }

    private func acquire() async -> Bool {
        guard !Task.isCancelled else { return false }
        if active < limit {
            active += 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else if active < limit {
                    active += 1
                    continuation.resume(returning: true)
                } else {
                    waiters.append((id, continuation))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaiter(id: id)
            }
        }
    }

    private func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume(returning: true)
            return
        }
        active = max(0, active - 1)
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: false)
    }
}
