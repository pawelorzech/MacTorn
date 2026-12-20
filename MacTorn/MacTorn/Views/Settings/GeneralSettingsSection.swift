import SwiftUI

struct GeneralSettingsSection: View {
    @Environment(PreferencesStore.self) private var preferences
    @Bindable var coordinator: SettingsCoordinator

    var body: some View {
        @Bindable var preferences = preferences
        VStack(alignment: .leading, spacing: 0) {
            SwitchRow(title: "Launch at login", isOn: $coordinator.isLaunchAtLoginEnabled)

            SettingChoiceRow(title: "Appearance") {
                Picker("Appearance", selection: $preferences.appearanceMode) {
                    ForEach(AppearanceMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: .infinity)
            }

            BoardRow {
                HStack(spacing: Board.Space.s) {
                    Text("Preferred browser")
                        .font(.boardBody)
                        .foregroundStyle(Board.ink)
                    Spacer(minLength: Board.Space.s)
                    Picker("Preferred browser", selection: $preferences.preferredBrowser) {
                        ForEach(coordinator.availableBrowsers) { browser in
                            Text(browser.rawValue).tag(browser)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                }
            }

            SettingChoiceRow(title: "Booster cooldown link") {
                Picker("Booster cooldown link", selection: $preferences.boosterCooldownTarget) {
                    ForEach(BoosterCooldownTarget.allCases, id: \.self) { target in
                        Text(target.title).tag(target)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: .infinity)
            }

            SwitchRow(
                title: "Next event in the menu bar",
                detail: "When no travel, hospital, jail or cooldown timer is running, the menu bar shows the soonest Next up event. Off by default.",
                isOn: $preferences.menuBarNextEvent
            )

            if preferences.menuBarNextEvent {
                SettingChoiceRow(title: "Menu bar detail") {
                    Picker("Menu bar detail", selection: $preferences.menuBarStyle) {
                        ForEach(MenuBarStyle.allCases, id: \.self) { style in
                            Text(style.title).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: .infinity)
                }
            }

            SwitchRow(
                title: "Private Island return icon",
                detail: "Shows the Private Island shortcut for the return trip. Quick Travel time is selected separately.",
                isOn: $preferences.privateIsland
            )

            SwitchRow(
                title: "Always reduce transparency",
                detail: "MacTorn already follows the Reduce transparency setting in System Settings, under Accessibility and Display. Turn this on to use solid backgrounds even when that setting is off.",
                isOn: $preferences.reduceTransparency
            )
            .help("MacTorn already follows System Settings, Accessibility, Display, Reduce transparency. "
                  + "Turn this on to use solid backgrounds even when that system setting is off.")
            .accessibilityHint("Forces solid backgrounds regardless of the system "
                               + "Reduce transparency setting")
        }
        .task {
            await coordinator.loadGeneralSystemStateIfNeeded()
        }
    }
}
