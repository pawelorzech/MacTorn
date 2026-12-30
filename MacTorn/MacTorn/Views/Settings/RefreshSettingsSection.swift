import SwiftUI

struct RefreshSettingsSection: View {
    @Bindable var coordinator: SettingsCoordinator

    private static func intervalLabel(_ seconds: Int) -> String {
        seconds < 120 ? "\(seconds)s" : "\(seconds / 60)m"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingChoiceRow(title: "Main refresh") {
                Picker("Main refresh", selection: $coordinator.refreshInterval) {
                    ForEach(AppState.refreshIntervals, id: \.self) { seconds in
                        Text(Self.intervalLabel(seconds)).tag(seconds)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: .infinity)
            }
        }
    }
}
