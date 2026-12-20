import AppKit
import SwiftUI

enum SettingsSection: String, CaseIterable, Identifiable {
    case account
    case refresh
    case notifications
    case modules
    case privacy
    case general
    case quickLinks
    case diagnostics

    var id: String { rawValue }

    var title: String {
        switch self {
        case .account: return "Account"
        case .refresh: return "Refresh"
        case .notifications: return "Notifications"
        case .modules: return "Modules"
        case .privacy: return "Privacy"
        case .general: return "General"
        case .quickLinks: return "Quick Links"
        case .diagnostics: return "Diagnostics & About"
        }
    }

    var icon: String {
        switch self {
        case .account: return "person.crop.circle"
        case .refresh: return "arrow.clockwise"
        case .notifications: return "bell"
        case .modules: return "square.grid.2x2"
        case .privacy: return "lock.shield"
        case .general: return "gearshape"
        case .quickLinks: return "link"
        case .diagnostics: return "stethoscope"
        }
    }

    var anchorID: String {
        "settings.section.\(rawValue)"
    }

    var compactTitle: String {
        switch self {
        case .account: return "Account"
        case .refresh: return "Refresh"
        case .notifications: return "Alerts"
        case .modules: return "Modules"
        case .privacy: return "Privacy"
        case .general: return "General"
        case .quickLinks: return "Links"
        case .diagnostics: return "About"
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
        Group {
            if showCredits {
                CreditsView(showCredits: $showCredits)
            } else {
                settingsContent
            }
        }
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
            // First run: explain what the key is for instead of eight chips and a bare field.
            if isFirstRun {
                welcomeIntro
            } else {
                sectionPicker
            }

            BoardPage(showsBanner: visibleSection == .quickLinks && quickLinksUndo.pending != nil) {
                sectionBody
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
        .onAppear {
            coordinator.syncInputKey()
            // First run: put the cursor in the key field so setup needs no pointer.
            // Deferred one runloop turn, because focus set during onAppear is otherwise dropped.
            if isFirstRun && navigation.settingsSection == .account {
                DispatchQueue.main.async { settingsFocus = .apiKey }
            }
        }
        .sheet(isPresented: $showDiagnostics) {
            DiagnosticsView(appState: appState)
                .onExitCommand {
                    showDiagnostics = false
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
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4),
            spacing: 6
        ) {
            ForEach(SettingsSection.allCases) { section in
                let isSelected = navigation.settingsSection == section
                Button {
                    navigation.settingsSection = section
                } label: {
                    Text(section.compactTitle)
                        .font(.boardCaption.weight(isSelected ? .semibold : .regular))
                        .lineLimit(1)
                        .foregroundStyle(isSelected ? Board.onAccent : Board.inkSecondary)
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
        case .quickLinks:
            QuickLinksEditorView(
                undo: quickLinksUndo,
                isInterceptingEscape: $isQuickLinksInterceptingEscape,
                escapeRequestToken: quickLinksEscapeRequestToken,
                onExitCommandUnhandled: handleEscape
            )
        default:
            BoardSection(visibleSection.title) {
                selectedSectionContent
            }
        }
    }

    @ViewBuilder
    private var selectedSectionContent: some View {
        switch visibleSection {
        case .account:
            AccountSettingsSection(coordinator: coordinator, settingsFocus: $settingsFocus)
        case .refresh:
            RefreshSettingsSection(coordinator: coordinator)
        case .notifications:
            NotificationsSettingsSection(coordinator: coordinator)
        case .modules:
            ModulesSettingsSection(coordinator: coordinator)
        case .privacy:
            PrivacySettingsSection(coordinator: coordinator)
        case .general:
            GeneralSettingsSection(coordinator: coordinator)
        case .quickLinks:
            QuickLinksEditorView(
                undo: quickLinksUndo,
                isInterceptingEscape: $isQuickLinksInterceptingEscape,
                escapeRequestToken: quickLinksEscapeRequestToken,
                onExitCommandUnhandled: handleEscape
            )
        case .diagnostics:
            DiagnosticsSettingsSection(showDiagnostics: $showDiagnostics, showCredits: $showCredits)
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
