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

            SwitchRow(
                title: "Alert on new threads in a forum category",
                isOn: $coordinator.forumCategoryMonitoring
            )

            if appState.forumWatch.config.factionForumAutoMonitor {
                BoardRow {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: Board.Space.s) {
                            Text("Category ID")
                                .font(.boardBody)
                                .foregroundStyle(Board.ink)
                            Spacer(minLength: Board.Space.s)
                            TextField("e.g. 4", text: $coordinator.forumCategoryIDText)
                                .textFieldStyle(.board)
                                .accessibilityLabel("Forum category ID")
                                .frame(width: 80)
                        }
                        // Without a category id the watch fetches nothing and reports nothing,
                        // so the switch reads as armed while being permanently inert. Say so.
                        if appState.forumWatch.config.factionForumCategoryId == nil {
                            BoardNotice(
                                tone: .counting,
                                message: "Enter a category ID, nothing is being watched yet."
                            )
                        }
                        Text("Find the ID in the forum URL: torn.com/forums.php#/p=forums&f=4 is category 4. The first check only learns which threads are already there, so alerts start from the next one.")
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}
