import AppKit
import SwiftUI

enum SettingsSection: String, CaseIterable, Identifiable {
    case account
    case notifications
    case display
    case modules
    case quickLinks

    var id: String { rawValue }

    var title: String {
        switch self {
        case .account: return "Account"
        case .notifications: return "Alerts"
        case .display: return "Display"
        case .modules: return "Polling & Modules"
        case .quickLinks: return "Links & About"
        }
    }

    var icon: String {
        switch self {
        case .account: return "person.crop.circle"
        case .notifications: return "bell"
        case .display: return "display"
        case .modules: return "square.grid.2x2"
        case .quickLinks: return "link"
        }
    }

    var anchorID: String {
        "settings.section.\(rawValue)"
    }

    var compactTitle: String {
        switch self {
        case .account: return "Account"
        case .notifications: return "Alerts"
        case .display: return "Display"
        case .modules: return "Modules"
        case .quickLinks: return "Links"
        }
    }
}

enum SettingsFocus: Hashable {
    case apiKey
}

struct SettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(PreferencesStore.self) private var preferences

    private let onDismiss: () -> Void

    init(onDismiss: @escaping () -> Void = {}) {
        self.onDismiss = onDismiss
    }

    var body: some View {
        SettingsShellView(
            appState: appState,
            preferences: preferences,
            onDismiss: onDismiss
        )
    }
}

private struct SettingsShellView: View {
    @Environment(AppNavigationState.self) private var navigation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let appState: AppState
    @State private var coordinator: SettingsCoordinator
    @State private var quickLinksUndo = UndoController<PendingQuickLinkUndo>()
    @State private var showCredits = false
    @State private var showDiagnostics = false
    @State private var isQuickLinksInterceptingEscape = false
    @State private var quickLinksEscapeRequestToken = 0
    @FocusState private var settingsFocus: SettingsFocus?

    private let onDismiss: () -> Void

    init(
        appState: AppState,
        preferences: PreferencesStore,
        onDismiss: @escaping () -> Void
    ) {
        self.appState = appState
        self._coordinator = State(
            initialValue: SettingsCoordinator(appState: appState, preferences: preferences)
        )
        self.onDismiss = onDismiss
    }

    var body: some View {
        ZStack {
            if showCredits {
                CreditsView(showCredits: $showCredits)
                    .transition(.opacity)
            } else if showDiagnostics {
                DiagnosticsView(appState: appState, showDiagnostics: $showDiagnostics)
                    .transition(.opacity)
            } else {
                settingsContent
                    .transition(.opacity)
            }
        }
        .animation(
            Board.Motion.animation(Board.Motion.snappy, reduceMotion: reduceMotion),
            value: showCredits
        )
        .animation(
            Board.Motion.animation(Board.Motion.snappy, reduceMotion: reduceMotion),
            value: showDiagnostics
        )
        .onExitCommand(perform: handleEscape)
    }

    private var isFirstRun: Bool { appState.apiKey.isEmpty }

    /// Without a key only the Account section is reachable; the chips are hidden.
    private var visibleSection: SettingsSection {
        isFirstRun ? .account : navigation.settingsSection
    }

    private var settingsContent: some View {
        @Bindable var coordinator = coordinator
        return VStack(alignment: .leading, spacing: 0) {
            settingsHeader
            // First run: explain what the key is for instead of five tabs and a bare field.
            if isFirstRun {
                welcomeIntro
            } else {
                sectionPicker
            }

            BoardPage(showsBanner: visibleSection == .quickLinks && quickLinksUndo.pending != nil) {
                VStack(alignment: .leading, spacing: 18) {
                    sectionBody
                }
                .accessibilityElement(children: .contain)
                .id(visibleSection.anchorID)
                .uiTestID("uitest.settingsContent.\(visibleSection.rawValue)")
            } banner: {
                if visibleSection == .quickLinks {
                    PendingUndoBanner(controller: quickLinksUndo, message: \.message) {
                        undoQuickLinksPending()
                    }
                }
            }
            .id(visibleSection)
            .transition(.opacity)
            .scrollIndicators(.automatic)

            if isFirstRun {
                // No rail on first run, so this is the only way to quit.
                Button("Quit MacTorn") {
                    NSApplication.shared.terminate(nil)
                }
                .buttonStyle(.boardInline)
                .padding(.horizontal, Board.gutter)
                .padding(.vertical, Board.Space.m)
            }
        }
        // Fill whatever width and height the host gives, rather than a number tuned against
        // an older one.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Board.surface)
        .animation(
            Board.Motion.animation(Board.Motion.snappy, reduceMotion: reduceMotion),
            value: visibleSection
        )
        .onAppear {
            coordinator.syncInputKey()
            // First run: put the cursor in the key field so setup needs no pointer.
            // Deferred one runloop turn, because focus set during onAppear is otherwise dropped.
            if isFirstRun && navigation.settingsSection == .account {
                DispatchQueue.main.async { settingsFocus = .apiKey }
            }
        }
        .alert("Launch at login error", isPresented: $coordinator.isShowingLaunchAtLoginError) {
            Button("OK") {
                coordinator.dismissLaunchAtLoginError()
            }
        } message: {
            Text(coordinator.launchAtLoginErrorMessage)
        }
    }

    private var settingsHeader: some View {
        HStack(alignment: .center, spacing: Board.Space.s) {
            Text(isFirstRun ? "Welcome to MacTorn" : "Settings")
                .font(.boardTitle)
                .foregroundStyle(Board.ink)
                .accessibilityAddTraits(.isHeader)

            Spacer(minLength: Board.Space.s)

            if !isFirstRun {
                Button("Done", action: onDismiss)
                    .buttonStyle(.board)
            }
        }
        .padding(.horizontal, Board.gutter)
        .padding(.top, Board.Space.m)
        .padding(.bottom, Board.Space.m)
        .accessibilityElement(children: .contain)
    }

    private var sectionPicker: some View {
        HStack(spacing: 4) {
            ForEach(SettingsSection.allCases) { section in
                let isSelected = navigation.settingsSection == section
                Button {
                    Board.Motion.perform(Board.Motion.snappy, reduceMotion: reduceMotion) {
                        navigation.settingsSection = section
                    }
                } label: {
                    Text(section.compactTitle)
                        .font(.boardDetail.weight(isSelected ? .semibold : .regular))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .foregroundStyle(isSelected ? Board.onAccent : Board.inkSecondary)
                        .padding(.horizontal, 2)
                        .frame(maxWidth: .infinity, minHeight: 30)
                        .background(
                            isSelected ? Board.accent : Color.clear,
                            in: RoundedRectangle(cornerRadius: Board.Radius.control)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: Board.Radius.control)
                                .strokeBorder(isSelected ? Board.accent : Board.outline, lineWidth: 1)
                        }
                        .contentShape(RoundedRectangle(cornerRadius: Board.Radius.control))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(section.title)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .uiTestID(section.anchorID)
            }
        }
        .padding(.horizontal, Board.gutter)
        .padding(.bottom, Board.Space.m)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Settings sections")
    }

    private var welcomeIntro: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Your Torn bars, cooldowns, travel and faction in the menu bar, refreshed in the background.")
                .font(.boardCaption)
                .foregroundStyle(Board.ink)
                .fixedSize(horizontal: false, vertical: true)
            SettingsDisclosureLine(
                "key.fill",
                "Paste a Torn API key with **\(TornEndpointRegistry.requiredAccessLevel.label)** or higher for every feature."
            )
            SettingsDisclosureLine(
                "lock.fill",
                "The key is stored in the macOS **Keychain** and Torn data stays **on this Mac**. MacTorn never acts on your account."
            )
        }
        .padding(.horizontal, Board.gutter)
        .padding(.bottom, Board.Space.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .uiTestID("uitest.welcomeIntro")
    }

    @ViewBuilder
    private var sectionBody: some View {
        switch visibleSection {
        case .account:
            BoardSection("Account") {
                AccountSettingsSection(coordinator: coordinator, settingsFocus: $settingsFocus)
            }
            if !isFirstRun {
                BoardSection("Privacy") {
                    PrivacySettingsSection(coordinator: coordinator)
                }
            }
        case .notifications:
            BoardSection("Alerts") {
                NotificationsSettingsSection(coordinator: coordinator)
            }
        case .display:
            BoardSection("Display") {
                GeneralSettingsSection(coordinator: coordinator)
            }
        case .modules:
            BoardSection("Polling") {
                RefreshSettingsSection(coordinator: coordinator)
            }
            BoardSection("Modules") {
                ModulesSettingsSection(coordinator: coordinator)
            }
        case .quickLinks:
            QuickLinksEditorView(
                undo: quickLinksUndo,
                isInterceptingEscape: $isQuickLinksInterceptingEscape,
                escapeRequestToken: quickLinksEscapeRequestToken,
                onExitCommandUnhandled: handleEscape
            )
            BoardSection("Diagnostics & About") {
                DiagnosticsSettingsSection(showDiagnostics: $showDiagnostics, showCredits: $showCredits)
            }
        }
    }

    private func undoQuickLinksPending() {
        quickLinksUndo.undo(reduceMotion: reduceMotion, announcement: { $0.restoreAnnouncement }) { pending in
            switch pending {
            case .linkRemoved(let link, let index):
                appState.restoreQuickLink(link, at: index)
            case .resetToDefaults(let previous):
                appState.restoreQuickLinks(previous)
            }
        }
    }

    private func handleEscape() {
        if isQuickLinksInterceptingEscape {
            quickLinksEscapeRequestToken += 1
        } else if settingsFocus != nil {
            settingsFocus = nil
        } else if showDiagnostics {
            showDiagnostics = false
        } else if showCredits {
            showCredits = false
        } else if !appState.apiKey.isEmpty {
            onDismiss()
        }
    }
}
