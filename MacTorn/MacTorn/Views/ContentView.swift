import AppKit
import SwiftUI

/// Single source of truth for which top-level modal overlay currently owns keyboard,
/// pointer, and accessibility interaction in `ContentView`.
/// Priority order: `sentryOptIn` > `feedbackPrompt` > `commandPalette`.
enum ActiveModalOverlay: Equatable, Hashable, Sendable {
    case sentryOptIn
    case feedbackPrompt
    case commandPalette
}

private struct ActiveModalOverlayKey: EnvironmentKey {
    static let defaultValue: ActiveModalOverlay? = nil
}

extension EnvironmentValues {
    var activeModalOverlay: ActiveModalOverlay? {
        get { self[ActiveModalOverlayKey.self] }
        set { self[ActiveModalOverlayKey.self] = newValue }
    }
}

/// The whole panel: the module rail on the left, and beside it either a module under its
/// header or Settings. The menu bar and the window a widget opens both show exactly this.
struct ContentView: View {
    @Environment(AppState.self) private var appState
    @Environment(AppNavigationState.self) private var navigation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showSentryOptIn = false

    #if DEBUG
    private let onBodyEvaluation: (@MainActor () -> Void)?
    private let onActiveModalChange: (@MainActor (ActiveModalOverlay?) -> Void)?
    private let sentryOptInOverride: Binding<Bool>?

    init(
        onBodyEvaluation: (@MainActor () -> Void)? = nil,
        onActiveModalChange: (@MainActor (ActiveModalOverlay?) -> Void)? = nil,
        sentryOptInOverride: Binding<Bool>? = nil
    ) {
        self.onBodyEvaluation = onBodyEvaluation
        self.onActiveModalChange = onActiveModalChange
        self.sentryOptInOverride = sentryOptInOverride
    }
    #endif

    @MainActor
    private func recordBodyEvaluation() {
        #if DEBUG
        onBodyEvaluation?()
        #endif
    }

    /// The very first fetch, before any data has ever arrived. Only during this window
    /// is the module content made inert; every later refresh keeps the UI live because
    /// the previous snapshot is still on screen.
    private var isBlockingInitialLoad: Bool {
        Self.isBlockingInitialLoad(for: appState)
    }

    /// Evaluates the latched `hasLoadedSnapshot` flag before `isLoading` so steady-state
    /// background polls never register an observation dependency on `isLoading` or
    /// `player.lastUpdated` at the root.
    @MainActor
    static func isBlockingInitialLoad(for appState: AppState) -> Bool {
        !appState.player.hasLoadedSnapshot && appState.isLoading
    }

    /// Resolves the single active modal overlay according to priority order:
    /// Sentry opt-in > Feedback prompt > Command Palette.
    static func activeModalOverlay(
        showSentryOptIn: Bool,
        showFeedbackPrompt: Bool,
        isShowingCommandPalette: Bool
    ) -> ActiveModalOverlay? {
        if showSentryOptIn {
            return .sentryOptIn
        }
        if showFeedbackPrompt {
            return .feedbackPrompt
        }
        if isShowingCommandPalette {
            return .commandPalette
        }
        return nil
    }

    private var isShowingSentryOptIn: Bool {
        #if DEBUG
        sentryOptInOverride?.wrappedValue ?? showSentryOptIn
        #else
        showSentryOptIn
        #endif
    }

    private var sentryOptInPresentationBinding: Binding<Bool> {
        #if DEBUG
        if let sentryOptInOverride {
            return sentryOptInOverride
        }
        #endif
        return $showSentryOptIn
    }

    private var activeModal: ActiveModalOverlay? {
        Self.activeModalOverlay(
            showSentryOptIn: isShowingSentryOptIn,
            showFeedbackPrompt: appState.showFeedbackPrompt,
            isShowingCommandPalette: navigation.isShowingCommandPalette
        )
    }

    private var isShowingModalPrompt: Bool {
        activeModal != nil
    }

    private var currentTab: AppTab {
        navigation.selectedTab
    }

    var body: some View {
        let _ = recordBodyEvaluation()
        ZStack {
            panel
                // A prompt overlay is modal: hide what's underneath from VoiceOver and keep
                // the keyboard/pointer from reaching it until the prompt is answered.
                .accessibilityHidden(isShowingModalPrompt)
                .disabled(isShowingModalPrompt)

            // Feedback Prompt Overlay — the Sentry opt-in wins when both are due, so at
            // most one modal is on screen; feedback shows once the opt-in is dismissed.
            BoardOverlayContainer(isPresented: activeModal == .feedbackPrompt) {
                FeedbackPromptView()
            }

            BoardOverlayContainer(isPresented: activeModal == .sentryOptIn) {
                SentryOptInPromptView(isPresented: sentryOptInPresentationBinding)
            }

            // Command Palette — lowest modal priority so Sentry opt-in and Feedback prompts
            // are never blocked, and at most one modal overlay appears at a time.
            BoardOverlayContainer(
                isPresented: activeModal == .commandPalette,
                onScrimTap: {
                    guard activeModal == .commandPalette else { return }
                    navigation.dismissCommandPalette()
                }
            ) {
                CommandPaletteView()
            }
        }
        .environment(\.activeModalOverlay, activeModal)
        .onChange(of: activeModal, initial: true) { _, newModal in
            #if DEBUG
            onActiveModalChange?(newModal)
            #endif
        }
        .background {
            popoverShortcuts
        }
        .frame(width: Board.panelWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Board.surface)
        .tint(Board.accent)
        .onExitCommand(perform: handleEscape)
        .onAppear {
            if !appState.accountSession.isHydratingCredentials {
                if !appState.apiKey.isEmpty {
                    appState.startBackgroundServices()
                }
                checkSentryOptInPrompt()
            }
        }
        .onDisappear {
            if !appState.apiKey.isEmpty,
               appState.player.lastUpdated != nil,
               !navigation.isShowingSettings {
                appState.isDeferringSentryPromptForOnboarding = false
            }
        }
        .task {
            await appState.hydrateCredentialsIfNeeded()
            checkSentryOptInPrompt()
        }
    }

    // MARK: - Popover Keyboard Shortcuts

    /// Registers popover keyboard shortcuts (⌘K, ⌘R, ⌘,, ⌘1–⌘9, and ⌘Q) without visible
    /// rail chrome. Keeps ⌘K active while the Command Palette is open so it can toggle closed,
    /// while gating navigation, refresh, and Settings behind `!isShowingModalPrompt`.
    private var popoverShortcuts: some View {
        ZStack {
            Button(MacTornCommand.commandPalette.title) {
                navigation.toggleCommandPalette()
            }
            .optionalCommandShortcut(MacTornCommand.commandPalette.keyEquivalent)
            .disabled(activeModal == .sentryOptIn || activeModal == .feedbackPrompt)

            Button(MacTornCommand.refresh.title) {
                appState.refreshNow()
            }
            .optionalCommandShortcut(MacTornCommand.refresh.keyEquivalent)
            .disabled(appState.apiKey.isEmpty || isShowingModalPrompt)

            Button(MacTornCommand.settings.title) {
                navigation.showSettings()
            }
            .optionalCommandShortcut(MacTornCommand.settings.keyEquivalent)
            .disabled(isShowingModalPrompt)

            ForEach(MacTornCommand.navigation) { command in
                Button(command.title) {
                    if let tab = command.tab {
                        navigation.select(tab)
                    }
                }
                .optionalCommandShortcut(command.keyEquivalent)
                .disabled(appState.apiKey.isEmpty || isShowingModalPrompt)
            }

            Button("Quit MacTorn") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q", modifiers: .command)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    // MARK: - Panel

    @ViewBuilder
    private var panel: some View {
        if appState.accountSession.isHydratingCredentials {
            credentialHydrationState
        } else if appState.apiKey.isEmpty {
            // First run: there is nothing to navigate to yet, so no rail.
            SettingsView()
        } else {
            HStack(spacing: 0) {
                ModuleRail()

                ZStack(alignment: .top) {
                    if navigation.isShowingSettings {
                        SettingsView {
                            _ = navigation.dismissSettings(hasConfiguredAccount: true)
                        }
                        .transition(.opacity)
                    } else {
                        VStack(spacing: 0) {
                            ContentHeaderView(currentTab: currentTab)

                            if isBlockingInitialLoad {
                                loadingState
                            } else {
                                // `.top`, not the default centre, so a module shorter than
                                // the panel starts under the header instead of floating.
                                tabContent
                                    .frame(maxHeight: .infinity, alignment: .top)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .transition(.opacity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .animation(
                    Board.Motion.panel(reduceMotion: reduceMotion),
                    value: navigation.isShowingSettings
                )
            }
        }
    }

    private var credentialHydrationState: some View {
        VStack(spacing: Board.Space.m) {
            ProgressView()
                .controlSize(.regular)
            Text("Loading account")
                .font(.boardCaption)
                .foregroundStyle(Board.inkSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .uiTestID("uitest.credentialHydrationLoading")
    }

    private var loadingState: some View {
        VStack(spacing: Board.Space.m) {
            ProgressView()
                .controlSize(.regular)
            Text("Loading Torn data")
                .font(.boardCaption)
                .foregroundStyle(Board.inkSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Tab Content

    private var tabContent: some View {
        ZStack(alignment: .top) {
            tabContentBody
                // A single element whose identifier tracks the active tab, so a UI test can
                // assert navigation actually switched content.
                .uiTestID("uitest.tabContent.\(currentTab.rawValue)")
                .id(currentTab)
                .transition(.opacity)
        }
        .animation(Board.Motion.panel(reduceMotion: reduceMotion), value: currentTab)
    }

    @ViewBuilder
    private var tabContentBody: some View {
        switch currentTab {
        case .status:
            StatusView()
        case .travel:
            TravelView()
        case .money:
            MoneyView()
        case .stocks:
            StocksView()
        case .company:
            CompanyView()
        case .attacks:
            AttacksView()
        case .faction:
            FactionView()
        case .watchlist:
            WatchlistView()
        case .forums:
            ForumWatchView()
        }
    }

    // MARK: - Events

    private func handleEscape() {
        switch activeModal {
        case .sentryOptIn:
            SentryManager.recordPromptDecision(in: appState.defaults)
            sentryOptInPresentationBinding.wrappedValue = false
        case .feedbackPrompt:
            appState.feedbackDismissed()
        case .commandPalette:
            _ = navigation.dismissCommandPalette()
        case nil:
            _ = navigation.dismissSettings(hasConfiguredAccount: !appState.apiKey.isEmpty)
        }
    }

    private func checkSentryOptInPrompt() {
        guard !appState.apiKey.isEmpty else { return }
        if SentryManager.isPromptDue(
            in: appState.defaults,
            hasLoadedLiveData: appState.player.lastUpdated != nil,
            isDeferringForOnboarding: appState.isDeferringSentryPromptForOnboarding
        ) {
            showSentryOptIn = true
        }
    }
}

/// What you are looking at, how fresh it is, and the one way to make it fresher.
/// Kept as a dedicated child view so poll-lifecycle reads (`isLoading`, `player.lastUpdated`,
/// and `player.data?.name`) only invalidate the header rather than the entire `ContentView` tree.
private struct ContentHeaderView: View {
    @Environment(AppState.self) private var appState
    let currentTab: AppTab

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: Board.Space.xs) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(headerTitle)
                        .font(.boardTitle)
                        .foregroundStyle(Board.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .accessibilityAddTraits(.isHeader)
                    if currentTab == .status {
                        PlayerStateLine()
                    }
                }

                Spacer(minLength: Board.Space.xs)

                AlertMuteHeaderControls()

                if let lastUpdated = appState.player.lastUpdated {
                    Text(lastUpdated, formatter: Self.timeFormatter)
                        .font(.boardCaption)
                        .foregroundStyle(Board.inkSecondary)
                        .fixedSize()
                        .padding(.top, 6)
                        .accessibilityLabel("Updated \(Self.timeFormatter.string(from: lastUpdated))")
                }

                if appState.isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 28, height: 28)
                } else {
                    IconButton(systemImage: "arrow.clockwise", label: "Refresh Torn data") {
                        appState.refreshNow()
                    }
                }
            }
            .padding(.leading, Board.gutter)
            .padding(.trailing, Board.Space.m)
            .padding(.top, Board.Space.m)
            .padding(.bottom, Board.Space.m)

            AlertSuppressionHeaderStrip()
        }
    }

    /// Status is "you", so it is headed by the player's name; every other module by its own.
    private var headerTitle: String {
        if currentTab == .status, let name = appState.player.data?.name {
            return name
        }
        return currentTab.rawValue
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        return formatter
    }()
}

/// Compact full-width suppression strip rendered below the header row while alerts are
/// temporarily muted or inside daily quiet hours.
/// Kept in its own view with an `AlertSuppressionSchedule` so quiet-hours transitions and
/// timed mute expirations refresh automatically without idle polling or invalidating the rest of the header.
private struct AlertSuppressionHeaderStrip: View {
    @Environment(AppState.self) private var appState
    @Environment(AppNavigationState.self) private var navigation
    @State private var clockRevision: UInt = 0

    var body: some View {
        TimelineView(
            AlertSuppressionSchedule(
                preferences: appState.notifications.alertPreferences,
                calendar: appState.notifications.calendar,
                clockRevision: clockRevision
            )
        ) { context in
            let state = appState.notifications.suppressionState(at: context.date)
            let statusText = state.statusText()

            BoardDisclosure(isPresented: statusText != nil) {
                if let statusText {
                    stripContent(state: state, statusText: statusText)
                }
            }
        }
        .refreshAlertSuppressionScheduleOnClockChanges($clockRevision)
    }

    private func stripContent(state: AlertSuppressionState, statusText: String) -> some View {
        HStack(alignment: .center, spacing: Board.Space.s) {
            Image(systemName: "bell.slash")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Board.Tone.counting.ink)
                .accessibilityHidden(true)

            Text(statusText)
                .font(.boardDetail.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(Board.Tone.counting.ink)
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityLabel(state.accessibilityStatusLabel())
                .uiTestID("uitest.header.alertPausedBadge")

            Spacer(minLength: Board.Space.xs)

            switch state {
            case .temporaryMute:
                Button("Resume") {
                    appState.resumeAlerts()
                }
                .buttonStyle(.boardInline)
                .accessibilityLabel("Resume alerts")
                .accessibilityHint("End temporary mute immediately")
            case .quietHours:
                Button("Settings") {
                    navigation.showSettings(.notifications)
                }
                .buttonStyle(.boardInline)
                .accessibilityLabel("Alert settings")
                .accessibilityHint("Open Alerts settings to adjust quiet hours")
            case .active, .masterDisabled:
                EmptyView()
            }
        }
        .padding(.horizontal, Board.gutter)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Board.Tone.counting.wash)
        .overlay(alignment: .top) {
            Board.Tone.counting.outline.frame(height: 1)
        }
        .overlay(alignment: .bottom) {
            Board.Tone.counting.outline.frame(height: 1)
        }
        .padding(.bottom, Board.Space.s)
    }
}

/// Compact bell menu in `ContentHeaderView`.
/// Kept in its own view with an `AlertSuppressionSchedule` so quiet-hours transitions and
/// timed mute expirations refresh automatically without idle polling or invalidating the rest of the header.
private struct AlertMuteHeaderControls: View {
    @Environment(AppState.self) private var appState
    @Environment(AppNavigationState.self) private var navigation
    @State private var clockRevision: UInt = 0

    var body: some View {
        TimelineView(
            AlertSuppressionSchedule(
                preferences: appState.notifications.alertPreferences,
                calendar: appState.notifications.calendar,
                clockRevision: clockRevision
            )
        ) { context in
            let state = appState.notifications.suppressionState(at: context.date)
            let isPaused = isTemporarilyPaused(state)
            let isMuted = isTemporarilyMuted(state)

            Menu {
                if !appState.alertPreferences.masterEnabled {
                    Text("Alerts disabled in Settings")
                    Divider()
                    Button("Enable alerts") {
                        appState.alertPreferences.masterEnabled = true
                    }
                    Divider()
                    Button("Alert Settings…") {
                        navigation.showSettings(.notifications)
                    }
                } else {
                    if let statusLine = state.menuStatusText() {
                        Text(statusLine)
                        Divider()
                    }
                    ForEach(QuickMutePreset.allCases) { preset in
                        Button(preset.menuTitle) {
                            appState.muteAlerts(for: preset)
                        }
                    }
                    Divider()
                    if isMuted {
                        Button("Resume alerts") {
                            appState.resumeAlerts()
                        }
                    }
                    Button("Alert Settings…") {
                        navigation.showSettings(.notifications)
                    }
                }
            } label: {
                Image(systemName: state.isSuppressed ? "bell.slash" : "bell")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isPaused ? Board.Tone.counting.ink : Board.inkSecondary)
                    .frame(width: 28, height: 28)
                    .background(
                        isPaused ? Board.Tone.counting.wash : Color.clear,
                        in: RoundedRectangle(cornerRadius: Board.Radius.control)
                    )
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .frame(width: 28, height: 28)
            .help(tooltip(for: state))
            .accessibilityLabel("Alert notifications")
            .accessibilityValue(accessibilityValue(for: state))
            .accessibilityHint("Mute alerts temporarily or resume notifications")
            .uiTestID("uitest.header.alertMuteMenu")
        }
        .refreshAlertSuppressionScheduleOnClockChanges($clockRevision)
    }

    private func isTemporarilyPaused(_ state: AlertSuppressionState) -> Bool {
        switch state {
        case .temporaryMute, .quietHours: return true
        case .active, .masterDisabled: return false
        }
    }

    private func isTemporarilyMuted(_ state: AlertSuppressionState) -> Bool {
        if case .temporaryMute = state { return true }
        return false
    }

    private func accessibilityValue(for state: AlertSuppressionState) -> String {
        switch state {
        case .active:
            return "Active"
        case .masterDisabled:
            return "Disabled"
        case .temporaryMute, .quietHours:
            return state.menuStatusText() ?? "Active"
        }
    }

    private func tooltip(for state: AlertSuppressionState) -> String {
        switch state {
        case .active:
            return "Quick-mute alerts"
        case .masterDisabled:
            return "Alerts disabled in Settings"
        case .temporaryMute, .quietHours:
            return state.menuStatusText() ?? "Quick-mute alerts"
        }
    }
}
