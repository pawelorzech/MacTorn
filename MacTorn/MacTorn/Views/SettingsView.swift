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
    @State private var visitedSections: Set<SettingsSection> = []
    @State private var backupPreviewScrollRequest: BoardScrollRequest?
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

    private enum ActiveSubscreen: Equatable {
        case main
        case credits
        case diagnostics
    }

    private var activeSubscreen: ActiveSubscreen {
        if showCredits { return .credits }
        if showDiagnostics { return .diagnostics }
        return .main
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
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
        .animation(Board.Motion.panel(reduceMotion: reduceMotion), value: activeSubscreen)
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

            ZStack(alignment: .topLeading) {
                ForEach(SettingsSection.allCases) { section in
                    if section == visibleSection || visitedSections.contains(section) {
                        let isActive = section == visibleSection
                        sectionPage(for: section)
                            .opacity(isActive ? 1 : 0)
                            .allowsHitTesting(isActive)
                            .disabled(!isActive)
                            .accessibilityHidden(!isActive)
                            .zIndex(isActive ? 1 : 0)
                    }
                }
            }
            .animation(Board.Motion.panel(reduceMotion: reduceMotion), value: visibleSection)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .onChange(of: visibleSection) { _, newSection in
                visitedSections.insert(newSection)
                if newSection != .account && settingsFocus == .apiKey {
                    settingsFocus = nil
                }
            }
            .onChange(of: isFirstRun) { _, nowFirstRun in
                if nowFirstRun {
                    visitedSections = [.account]
                }
            }
            .onChange(of: coordinator.pendingBackupImport) { _, newPreview in
                if newPreview != nil {
                    backupPreviewScrollRequest = BoardScrollRequest(
                        id: BackupRestoreSettingsSection.importPreviewAnchorID,
                        anchor: .bottom
                    )
                }
            }

            Button("Quit MacTorn") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.boardInline)
            .padding(.horizontal, Board.gutter)
            .padding(.vertical, Board.Space.m)
            .uiTestID("uitest.quitApp")
        }
        // Fill whatever width and height the host gives, rather than a number tuned against
        // an older one.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Board.surface)
        .onAppear {
            visitedSections.insert(visibleSection)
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
                    navigation.settingsSection = section
                } label: {
                    Text(section.compactTitle)
                        .font(.boardDetail.weight(isSelected ? .semibold : .regular))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .foregroundStyle(isSelected ? Board.onAccent : Board.inkSecondary)
                        .padding(.horizontal, 2)
                        .frame(maxWidth: .infinity, minHeight: 30)
                }
                .buttonStyle(.plain)
                .boardInteractiveChrome(
                    cornerRadius: Board.Radius.control,
                    baseFill: isSelected ? Board.accent : Color.clear,
                    hoverFill: isSelected ? Board.accent : Board.well,
                    borderColor: isSelected ? Board.accent : Board.outline,
                    focusRingOutset: isSelected ? 2 : 0
                )
                .animation(Board.Motion.panel(reduceMotion: reduceMotion), value: isSelected)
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

    private func sectionPage(for section: SettingsSection) -> some View {
        BoardPage(
            showsBanner: section == .quickLinks && quickLinksUndo.pending != nil,
            scrollRequest: section == .account ? backupPreviewScrollRequest : nil
        ) {
            VStack(alignment: .leading, spacing: 18) {
                sectionBody(for: section)
            }
            .accessibilityElement(children: .contain)
            .id(section.anchorID)
            .uiTestID("uitest.settingsContent.\(section.rawValue)")
        } banner: {
            if section == .quickLinks {
                PendingUndoBanner(controller: quickLinksUndo, message: \.message) {
                    undoQuickLinksPending()
                }
            }
        }
        .scrollIndicators(.automatic)
    }

    @ViewBuilder
    private func sectionBody(for section: SettingsSection) -> some View {
        switch section {
        case .account:
            BoardSection("Account") {
                AccountSettingsSection(coordinator: coordinator, settingsFocus: $settingsFocus)
            }
            BoardSection("Backup & Restore") {
                BackupRestoreSettingsSection(coordinator: coordinator, isFirstRun: isFirstRun)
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
        if visibleSection == .quickLinks && isQuickLinksInterceptingEscape {
            quickLinksEscapeRequestToken += 1
        } else if settingsFocus != nil {
            settingsFocus = nil
        } else if showDiagnostics {
            showDiagnostics = false
        } else if showCredits {
            showCredits = false
        } else if visibleSection == .account && coordinator.pendingBackupImport != nil {
            coordinator.cancelPendingBackupImport()
        } else if !appState.apiKey.isEmpty {
            onDismiss()
        }
    }
}
