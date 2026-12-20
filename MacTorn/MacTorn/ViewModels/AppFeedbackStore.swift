import Foundation
import Observation

/// Owns app update checks and the periodic in-app feedback prompt state.
@MainActor
@Observable
final class AppFeedbackStore {
    static let feedbackThresholds: [TimeInterval] = [3600, 7 * 86400, 30 * 86400]
    private static var feedbackStateKey: String { "appFeedbackState" }

    var updateAvailable: GitHubRelease?
    var feedbackState: AppFeedbackState?
    var showFeedbackPrompt: Bool = false

    @ObservationIgnored var updateCheckTask: Task<Void, Never>?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let time: TimeSource
    @ObservationIgnored private let updateManager: UpdateManager

    init(
        defaults: UserDefaults = .standard,
        time: TimeSource = SystemTimeSource(),
        updateManager: UpdateManager
    ) {
        self.defaults = defaults
        self.time = time
        self.updateManager = updateManager
        loadFeedbackState()
    }

    func checkForAppUpdates() {
        updateCheckTask = Task {
            if let release = await updateManager.checkForUpdates(currentVersion: BuildInfo.appVersion) {
                await MainActor.run {
                    self.updateAvailable = release
                }
            }
        }
    }

    func cancelUpdateCheck() {
        updateCheckTask?.cancel()
    }

    // MARK: - Feedback Prompt

    func loadFeedbackState() {
        if let state = defaults.decoded(AppFeedbackState.self, forKey: Self.feedbackStateKey) {
            feedbackState = state
        } else {
            feedbackState = AppFeedbackState(
                firstLaunchDate: time.now,
                hasResponded: false,
                dismissCount: 0,
                lastDismissedDate: nil
            )
            saveFeedbackState()
        }
    }

    func saveFeedbackState() {
        guard let state = feedbackState else { return }
        defaults.setEncoded(state, forKey: Self.feedbackStateKey)
    }

    func checkFeedbackPrompt() {
        guard let state = feedbackState else { return }
        guard !state.hasResponded else { return }
        guard state.dismissCount < Self.feedbackThresholds.count else { return }

        // 5-minute cooldown after last dismissal
        if let lastDismissed = state.lastDismissedDate,
           time.now.timeIntervalSince(lastDismissed) < 300 {
            return
        }

        let elapsed = time.now.timeIntervalSince(state.firstLaunchDate)
        let requiredTime = Self.feedbackThresholds[state.dismissCount]

        if elapsed >= requiredTime {
            showFeedbackPrompt = true
        }
    }

    func feedbackResponded() {
        feedbackState?.hasResponded = true
        showFeedbackPrompt = false
        saveFeedbackState()
    }

    func feedbackDismissed() {
        feedbackState?.dismissCount += 1
        feedbackState?.lastDismissedDate = time.now
        showFeedbackPrompt = false
        saveFeedbackState()
    }
}
