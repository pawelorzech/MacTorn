import SwiftUI

struct GeneralSettingsSection: View {
    @Environment(AppState.self) private var appState
    @Environment(PreferencesStore.self) private var preferences
    @Bindable var coordinator: SettingsCoordinator

    var body: some View {
        @Bindable var appState = appState
        @Bindable var preferences = preferences
        VStack(alignment: .leading, spacing: 0) {
            displayGroupHeading("Menu bar & Status")

            BoardRow {
                HStack(spacing: Board.Space.s) {
                    Text("Menu bar live bar")
                        .font(.boardBody)
                        .foregroundStyle(Board.ink)
                    Spacer(minLength: Board.Space.s)
                    Picker("Menu bar live bar", selection: $preferences.menuBarLiveBar) {
                        ForEach(MenuBarLiveBar.allCases, id: \.self) { bar in
                            Text(bar.title).tag(bar)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                }
            }

            if preferences.menuBarLiveBar != .off {
                SettingChoiceRow(title: "Live bar priority") {
                    Picker("Live bar priority", selection: $preferences.menuBarLiveBarPriority) {
                        ForEach(MenuBarLiveBarPriority.allCases, id: \.self) { priority in
                            Text(priority.title).tag(priority)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: .infinity)
                }
            }

            if preferences.menuBarLiveBar != .off || preferences.menuBarActiveChain || preferences.menuBarNextEvent {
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
                title: "Active chain in the menu bar",
                detail: "Show active faction chain countdown above cooldowns.",
                isOn: $preferences.menuBarActiveChain
            )

            SwitchRow(
                title: "Next event in the menu bar",
                detail: "When no travel, hospital, jail, chain or cooldown timer is running, the menu bar shows the soonest Next up event. Off by default.",
                isOn: $preferences.menuBarNextEvent
            )

            SwitchRow(
                title: "Menu bar unread badge",
                detail: "Show unread indicator beside the menu bar timer.",
                isOn: $appState.alertPreferences.menuBarUnreadBadgeEnabled
            )
            .uiTestID("uitest.alerts.menuBarUnreadBadge")

            nextActionConfigSection

            statusIconsConfigSection

            displayGroupHeading("Appearance & behavior")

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

            SwitchRow(
                title: "Always reduce transparency",
                detail: "MacTorn already follows the Reduce transparency setting in System Settings, under Accessibility and Display. Turn this on to use solid backgrounds even when that setting is off.",
                isOn: $preferences.reduceTransparency
            )
            .help("MacTorn already follows System Settings, Accessibility, Display, Reduce transparency. "
                  + "Turn this on to use solid backgrounds even when that system setting is off.")
            .accessibilityHint("Forces solid backgrounds regardless of the system "
                               + "Reduce transparency setting")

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

            SwitchRow(title: "Launch at login", isOn: $coordinator.isLaunchAtLoginEnabled)
        }
        .task {
            await coordinator.loadGeneralSystemStateIfNeeded()
        }
    }

    private func displayGroupHeading(_ title: String) -> some View {
        Text(title)
            .font(.boardCaption.weight(.semibold))
            .foregroundStyle(Board.inkSecondary)
            .padding(.top, Board.Space.m)
            .padding(.bottom, Board.Space.xs)
            .accessibilityAddTraits(.isHeader)
    }

    private var nextActionConfigSection: some View {
        BoardRow {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Choose which countdowns appear under Next up on Status and in the widgets. A hidden one is not counted down anywhere on Status; Drug, Medical and Booster still show under Ready now once they are over.")
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)

                    ForEach(NextActionCategory.allCases, id: \.self) { category in
                        Toggle(isOn: Binding(
                            get: { !appState.hiddenNextActionCategories.contains(category) },
                            set: { show in
                                if show {
                                    appState.hiddenNextActionCategories.remove(category)
                                } else {
                                    appState.hiddenNextActionCategories.insert(category)
                                }
                            }
                        )) {
                            Label(category.label, systemImage: category.systemImage)
                                .font(.boardBody)
                                .foregroundStyle(Board.ink)
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                .padding(.top, Board.Space.s)
            } label: {
                Text("Status & widget countdowns")
                    .font(.boardStrong)
                    .foregroundStyle(Board.ink)
            }
        }
    }

    private var statusIconsConfigSection: some View {
        BoardRow {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Choose which status icon categories appear below the bars on Status. Hidden icons are omitted from the strip without changing what Torn polls.")
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)

                    ForEach(StatusIconCategory.allCases) { category in
                        Toggle(isOn: Binding(
                            get: { !preferences.hiddenStatusIconCategories.contains(category) },
                            set: { show in
                                if show {
                                    preferences.hiddenStatusIconCategories.remove(category)
                                } else {
                                    preferences.hiddenStatusIconCategories.insert(category)
                                }
                            }
                        )) {
                            Label(category.label, systemImage: category.systemImage)
                                .font(.boardBody)
                                .foregroundStyle(Board.ink)
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                .padding(.top, Board.Space.s)
            } label: {
                Text("Status icons")
                    .font(.boardStrong)
                    .foregroundStyle(Board.ink)
            }
        }
    }
}
