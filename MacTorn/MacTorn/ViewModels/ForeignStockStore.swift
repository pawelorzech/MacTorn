import Foundation
import Observation

/// Manages the opt-in live foreign stock feed, persisted travel capacity, and 60-second
/// refresh cooldown. Strictly off by default so MacTorn sends zero third-party requests
/// until the user opts in via Settings › Modules.
@MainActor @Observable
final class ForeignStockStore {
    static let minimumRefreshCooldown: TimeInterval = 60

    @ObservationIgnored private let service: ForeignStockService
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let time: TimeSource
    @ObservationIgnored private var generation: UInt = 0
    @ObservationIgnored private(set) var fetchTask: Task<Void, Never>?

    private(set) var isEnabled: Bool
    var travelCapacity: Int {
        didSet {
            let clamped = ForeignStockLimits.clampedCapacity(travelCapacity)
            if travelCapacity != clamped {
                travelCapacity = clamped
                return
            }
            defaults.set(clamped, forKey: StoredPreference.travelItemCapacity)
        }
    }

    private(set) var snapshot: ForeignStockSnapshot?
    private(set) var isLoading = false
    private(set) var statusNotice: String?
    private(set) var lastAttemptAt: Date?

    init(
        session: NetworkSession = URLSession.shared,
        defaults: UserDefaults = .standard,
        time: TimeSource = SystemTimeSource(),
        providers: [ForeignStockProvider] = ForeignStockProvider.fallbackOrder
    ) {
        self.service = ForeignStockService(session: session, providers: providers)
        self.defaults = defaults
        self.time = time
        self.isEnabled = defaults.bool(forKey: StoredPreference.liveForeignStocksEnabled)

        if let storedCapacity = defaults.object(forKey: StoredPreference.travelItemCapacity) as? Int {
            self.travelCapacity = ForeignStockLimits.clampedCapacity(storedCapacity)
        } else {
            self.travelCapacity = ForeignStockLimits.defaultCapacity
        }
    }

    /// Enables or disables live foreign stock fetching. Disabling immediately cancels any
    /// in-flight request and suppresses further third-party calls.
    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        defaults.set(enabled, forKey: StoredPreference.liveForeignStocksEnabled)
        if !enabled {
            cancel()
            statusNotice = nil
        }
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

    /// Refreshes live foreign stocks if enabled, connected, idle, and past the cooldown.
    func refreshIfDue(isConnected: Bool) async {
        guard isEnabled, isConnected, !isLoading, canRefreshNow else { return }
        await startAndAwaitFetch()
    }

    /// Triggered by the user's manual refresh button; respects the minimum cooldown.
    func refreshManually(isConnected: Bool) {
        guard isEnabled, !isLoading else { return }
        guard isConnected else {
            statusNotice = snapshot == nil
                ? "No internet connection. Reconnect to load live foreign stocks."
                : "No internet connection. Showing the last valid stock snapshot."
            return
        }
        guard canRefreshNow else { return }
        startFetchTask()
    }

    func cancel() {
        generation &+= 1
        fetchTask?.cancel()
        fetchTask = nil
        isLoading = false
    }

    private func startAndAwaitFetch() async {
        let task = startFetchTask()
        await task?.value
    }

    @discardableResult
    private func startFetchTask() -> Task<Void, Never>? {
        guard isEnabled, !isLoading else { return nil }
        generation &+= 1
        let token = generation
        isLoading = true
        lastAttemptAt = time.now

        let task = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.service.fetchLatest(now: self.time.now)
            guard self.generation == token, self.isEnabled, !Task.isCancelled else { return }

            switch outcome {
            case .loaded(let newSnapshot, let fallbackNotice):
                self.snapshot = newSnapshot
                self.statusNotice = fallbackNotice
            case .failed(let message):
                if self.snapshot != nil {
                    self.statusNotice = "\(message) Showing the last valid snapshot."
                } else {
                    self.statusNotice = message
                }
            }
            self.isLoading = false
            self.fetchTask = nil
        }
        fetchTask = task
        return task
    }
}
