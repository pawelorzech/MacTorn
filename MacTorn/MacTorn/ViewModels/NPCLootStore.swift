import Foundation
import Observation

/// Manages the key-free community NPC loot feed (Loot Rangers with YATA fallback)
/// and enforces a 60-second refresh cooldown while preserving the last valid snapshot.
@MainActor @Observable
final class NPCLootStore {
    enum FetchOrigin: Equatable, Sendable {
        case foreground
        case backgroundPolling
    }

    static let minimumRefreshCooldown: TimeInterval = 60

    @ObservationIgnored private let service: NPCLootService
    @ObservationIgnored private let time: TimeSource
    @ObservationIgnored private var generation: UInt = 0
    @ObservationIgnored private(set) var fetchTask: Task<Void, Never>?
    @ObservationIgnored private(set) var activeFetchOrigin: FetchOrigin?
    @ObservationIgnored var onSnapshotUpdated: ((NPCLootSnapshot) -> Void)?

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

    init(
        session: NetworkSession = URLSession.shared,
        time: TimeSource = SystemTimeSource(),
        providers: [NPCLootProvider] = NPCLootProvider.fallbackOrder
    ) {
        self.service = NPCLootService(session: session, providers: providers)
        self.time = time
    }

    var canRefreshNow: Bool {
        secondsUntilNextRefresh() == 0
    }

    func secondsUntilNextRefresh(at now: Date? = nil) -> Int {
        guard let lastAttemptAt else { return 0 }
        let reference = now ?? time.now
        let elapsed = max(0, reference.timeIntervalSince(lastAttemptAt))
        let remaining = Self.minimumRefreshCooldown - elapsed
        guard remaining > 0 else { return 0 }
        return Int(ceil(remaining))
    }

    /// Refreshes NPC loot data if connected, idle, and past the minimum cooldown.
    func refreshIfDue(isConnected: Bool, origin: FetchOrigin = .foreground) async {
        guard isConnected, !isLoading, canRefreshNow else { return }
        await startAndAwaitFetch(origin: origin)
    }

    /// Triggered by the user's manual refresh button; respects the minimum cooldown.
    func refreshManually(isConnected: Bool) {
        guard !isLoading else { return }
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

    private func startAndAwaitFetch(origin: FetchOrigin) async {
        let task = startFetchTask(origin: origin)
        await task?.value
    }

    @discardableResult
    private func startFetchTask(origin: FetchOrigin) -> Task<Void, Never>? {
        guard !isLoading else { return nil }
        generation &+= 1
        let token = generation
        isLoading = true
        activeFetchOrigin = origin
        lastAttemptAt = time.now

        let task = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.service.fetchLatest(now: self.time.now)
            guard self.generation == token, !Task.isCancelled else { return }

            var loadedSnapshot: NPCLootSnapshot?
            switch outcome {
            case .loaded(let newSnapshot, let fallbackNotice):
                self.snapshot = newSnapshot
                self.statusNotice = fallbackNotice
                loadedSnapshot = newSnapshot
            case .failed(let message):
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
