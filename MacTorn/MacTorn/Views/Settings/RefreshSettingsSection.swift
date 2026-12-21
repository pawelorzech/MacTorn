import SwiftUI

struct RefreshSettingsSection: View {
    @Environment(AppState.self) private var appState
    @Bindable var coordinator: SettingsCoordinator

    private static func intervalLabel(_ seconds: Int) -> String {
        seconds < 120 ? "\(seconds)s" : "\(seconds / 60)m"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingChoiceRow(
                title: "Main refresh",
                detail: appState.refreshInterval == AppState.refreshIntervals.first
                    ? "Torn may cache data for about 30 seconds. A 15-second interval can spend API budget without returning fresher data; 30 seconds is recommended."
                    : nil
            ) {
                Picker("Main refresh", selection: $coordinator.refreshInterval) {
                    ForEach(AppState.refreshIntervals, id: \.self) { seconds in
                        if seconds == AppState.refreshIntervals.first {
                            Text(Self.intervalLabel(seconds))
                                .accessibilityLabel("\(seconds) seconds, fastest")
                                .tag(seconds)
                        } else {
                            Text(Self.intervalLabel(seconds)).tag(seconds)
                        }
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: .infinity)
            }

            SettingChoiceRow(title: "Forum check") {
                Picker("Forum check", selection: $coordinator.forumPollingInterval) {
                    ForEach(ForumWatchConfig.pollingIntervals, id: \.self) { seconds in
                        Text(Self.intervalLabel(seconds)).tag(seconds)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: .infinity)
            }

            SettingChoiceRow(
                title: "Stakeout check",
                detail: "Only polls while at least one player is staked out."
            ) {
                Picker("Stakeout check", selection: $coordinator.stakeoutPollingInterval) {
                    ForEach(StakeoutConfig.pollingIntervals, id: \.self) { seconds in
                        Text(Self.intervalLabel(seconds)).tag(seconds)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: .infinity)
            }

            SwitchRow(
                title: "Pause stakeout polling",
                detail: "Keep your watched players saved without sending stakeout requests.",
                isOn: $coordinator.stakeoutPollingPaused
            )
        }
    }
}
