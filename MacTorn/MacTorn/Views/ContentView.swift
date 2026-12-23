import SwiftUI

/// The whole panel: the module rail on the left, and beside it either a module under its
/// header or Settings. The menu bar and the window a widget opens both show exactly this.
struct ContentView: View {
    @Environment(AppState.self) private var appState
    @Environment(AppNavigationState.self) private var navigation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showSentryOptIn = false

    #if DEBUG
    private let onBodyEvaluation: (@MainActor () -> Void)?

    init(onBodyEvaluation: (@MainActor () -> Void)? = nil) {
        self.onBodyEvaluation = onBodyEvaluation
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

    private var isShowingModalPrompt: Bool {
        appState.showFeedbackPrompt || showSentryOptIn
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
            if appState.showFeedbackPrompt && !showSentryOptIn {
                BoardScrim()
                    .transition(.opacity)
                    .zIndex(1)

                FeedbackPromptView()
                    .accessibilityAddTraits(.isModal)
                    .transition(Board.Motion.overlayTransition(reduceMotion: reduceMotion))
                    .zIndex(2)
            }

            if showSentryOptIn {
                BoardScrim()
                    .transition(.opacity)
                    .zIndex(1)

                SentryOptInPromptView(isPresented: $showSentryOptIn)
                    .accessibilityAddTraits(.isModal)
                    .transition(Board.Motion.overlayTransition(reduceMotion: reduceMotion))
                    .zIndex(2)
            }
        }
        .animation(
            Board.Motion.animation(Board.Motion.overlay, reduceMotion: reduceMotion),
            value: isShowingModalPrompt
        )
        .animation(
            Board.Motion.animation(Board.Motion.overlay, reduceMotion: reduceMotion),
            value: showSentryOptIn
        )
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

                VStack(spacing: 0) {
                    if navigation.isShowingSettings {
                        SettingsView {
                            Board.Motion.perform(Board.Motion.snappy, reduceMotion: reduceMotion) {
                                _ = navigation.dismissSettings(hasConfiguredAccount: true)
                            }
                        }
                        .transition(.opacity)
                    } else {
                        ContentHeaderView(currentTab: currentTab)

                        if isBlockingInitialLoad {
                            loadingState
                        } else {
                            // `.top`, not the default centre, so a module shorter than
                            // the panel starts under the header instead of floating.
                            tabContent
                                .frame(maxHeight: .infinity, alignment: .top)
                                .transition(.opacity)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .animation(
                    Board.Motion.animation(Board.Motion.snappy, reduceMotion: reduceMotion),
                    value: navigation.selectedTab
                )
                .animation(
                    Board.Motion.animation(Board.Motion.snappy, reduceMotion: reduceMotion),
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

    @ViewBuilder
    private var tabContent: some View {
        tabContentBody
            // A single element whose identifier tracks the active tab, so a UI test can
            // assert navigation actually switched content.
            .uiTestID("uitest.tabContent.\(currentTab.rawValue)")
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
        case .properties:
            PropertiesView()
        case .stocks:
            StocksView()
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
        if showSentryOptIn {
            SentryManager.recordPromptDecision(in: appState.defaults)
            showSentryOptIn = false
            return
        }
        if appState.showFeedbackPrompt {
            appState.feedbackDismissed()
            return
        }
        _ = navigation.dismissSettings(hasConfiguredAccount: !appState.apiKey.isEmpty)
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
        HStack(alignment: .top, spacing: Board.Space.s) {
            VStack(alignment: .leading, spacing: 2) {
                Text(headerTitle)
                    .font(.boardTitle)
                    .foregroundStyle(Board.ink)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                if currentTab == .status {
                    PlayerStateLine()
                }
            }

            Spacer(minLength: Board.Space.s)

            if let lastUpdated = appState.player.lastUpdated {
                Text(lastUpdated, formatter: Self.timeFormatter)
                    .font(.boardCaption)
                    .foregroundStyle(Board.inkSecondary)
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
