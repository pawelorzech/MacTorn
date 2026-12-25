import SwiftUI

@main
struct MacTornApp: App {
    @State private var appState: AppState
    @State private var navigation = AppNavigationState()

    #if DEBUG
    // Promotes the accessory app to a regular window when launched under `--uitesting`,
    // so the UI-test window actually appears. Inert on any normal launch.
    @NSApplicationDelegateAdaptor(UITestAppDelegate.self) private var uiTestDelegate
    #endif

    init() {
        #if DEBUG
        // Under the UI-test harness, build a hermetic AppState from fixtures/doubles and
        // skip Sentry (no crash reporter, no network) so runs are deterministic.
        if UITestConfiguration.isActive {
            _appState = State(initialValue: UITestConfiguration.makeAppState())
            return
        }
        if UITestConfiguration.isUnitTesting {
            _appState = State(initialValue: UITestConfiguration.makeUnitTestHostState())
            return
        }
        #endif
        let defaults = UserDefaults.standard
        let preferences = PreferencesStore(defaults: defaults)
        BrowserManager.shared.configure(defaults: defaults)
        SentryManager.startIfEnabled(in: defaults)
        let state = AppState(
            defaults: defaults,
            preferences: preferences,
            accountSession: AccountSessionStore(defaults: defaults, credentialStore: KeychainAPIKeyStore()),
            notifier: NotificationManager.shared
        )
        if WidgetSnapshotStore.groupID != nil { state.widgetStore = .shared }
        if !state.accountSession.isHydratingCredentials && state.apiKey.isEmpty { state.clearWidgets() }
        _appState = State(initialValue: state)
    }

    var body: some Scene {
        #if DEBUG
        uiTestWindow
        #endif
        WindowGroup("MacTorn", id: "widget") {
            // The window a widget opens is the panel itself: same width, and only as
            // resizable as the panel is (taller, never wider).
            ContentView()
                .frame(minHeight: 420)
                .macTornRoot(appState, navigation: navigation)
                .handlesExternalEvents(preferring: ["mactorn"], allowing: ["mactorn"])
                .onOpenURL { url in
                    guard url.scheme == "mactorn" else { return }
                    navigation.select(url.host.flatMap(AppTab.init(route:)) ?? .status)
                    NSApp.activate()
                }
        }
        .defaultSize(width: Board.panelWidth, height: Board.panelHeight)
        .windowResizability(.contentSize)
        .handlesExternalEvents(matching: ["mactorn"])
        MenuBarExtra {
            ContentView()
                .frame(height: Board.panelHeight)
                .macTornRoot(appState, navigation: navigation)
        } label: {
            MenuBarLabel(appState: appState, preferences: appState.preferences)
                .environment(appState.preferences)
        }
        .menuBarExtraStyle(.window)
        .commands {
            MacTornCommands(appState: appState, navigation: navigation)
        }
    }

    #if DEBUG
    // A MenuBarExtra has no ordinary window, so XCUITest cannot see or drive its content.
    // Under the UI-test harness, surface the exact same ContentView in a real window the
    // test runner can query. Otherwise fall back to an inert `Settings` scene, which never
    // auto-opens a window — so a normal Debug launch is unaffected. Production ships
    // MenuBarExtra only (this whole scene is `#if DEBUG`).
    //
    // Note: `SceneBuilder` does not support runtime `if`/`else` (only `#available`), so the
    // window cannot be conditionalized at the scene level — it is always present in DEBUG.
    // `UITestRootView` gates its content on `UITestConfiguration.isActive` and closes this
    // window on a normal (non-UI-test) Debug launch, so it is invisible outside UI tests.
    private var uiTestWindow: some Scene {
        WindowGroup("MacTorn UI Tests", id: "uitest-window") {
            UITestRootView(appState: appState, navigation: navigation)
        }
    }
    #endif
}

/// Native macOS command menu. The popover also exposes the same actions in its visible
/// Commands menu, while these entries make the standard shortcuts discoverable and usable
/// whenever MacTorn is the active application.
struct MacTornCommands: Commands {
    let appState: AppState
    let navigation: AppNavigationState

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button(MacTornCommand.settings.title) {
                navigation.showSettings()
            }
            .optionalCommandShortcut(MacTornCommand.settings.keyEquivalent)
        }

        CommandMenu("Commands") {
            Button(MacTornCommand.commandPalette.title) {
                navigation.toggleCommandPalette()
            }
            .optionalCommandShortcut(MacTornCommand.commandPalette.keyEquivalent)

            Button(MacTornCommand.refresh.title) {
                appState.refreshNow()
            }
            .optionalCommandShortcut(MacTornCommand.refresh.keyEquivalent)
            .disabled(appState.apiKey.isEmpty)

            Divider()

            ForEach(MacTornCommand.navigation) { command in
                Button(command.title) {
                    if let tab = command.tab { navigation.select(tab) }
                }
                .optionalCommandShortcut(command.keyEquivalent)
                .disabled(appState.apiKey.isEmpty)
            }
        }
    }
}

// MARK: - Menu Bar Label
struct MenuBarLabel: View {
    // @Bindable is the @Observable equivalent of @ObservedObject for views that
    // are passed an instance (vs. reading it from the environment). Plain `var`
    // would also work since SwiftUI tracks property reads in body for @Observable
    // types, but @Bindable keeps the call-site identical to before.
    @Bindable var appState: AppState
    let preferences: PreferencesStore

    #if DEBUG
    @Environment(\.openWindow) private var openWindow
    #endif

    init(appState: AppState, preferences: PreferencesStore? = nil) {
        self.appState = appState
        self.preferences = preferences ?? appState.preferences
    }

    var body: some View {
        labelContent
            .transaction { $0.animation = nil }
            // The menu-bar label is the only surface of this app that is always on screen.
            // Without this, VoiceOver reads the raw glyphs ("airplane, flag of United
            // Kingdom, 2 colon 35") instead of the state they stand for.
            .accessibilityLabel(accessibilityText)
            // The menu-bar label renders at launch even for an accessory app (LSUIElement = true),
            // whereas MenuBarExtra's popover content stays unmounted until clicked. Hydrate
            // credentials off MainActor and start background polling / launch services here in
            // both Debug and Release builds while keeping UI-test and unit-test host launches hermetic.
            .task {
                if !UITestConfiguration.isIsolated {
                    await appState.hydrateCredentialsIfNeeded()
                }
            }
            .onAppear {
                if !UITestConfiguration.isIsolated && !appState.accountSession.isHydratingCredentials {
                    appState.startBackgroundServices()
                }
                #if DEBUG
                if UITestConfiguration.showsTestWindow {
                    openWindow(id: "uitest-window")
                }
                #endif
            }
    }

    @ViewBuilder
    private var labelContent: some View {
        if let badgeText = unreadBadgeText {
            HStack(spacing: 4) {
                primaryLabel
                Text(badgeText)
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
            }
        } else {
            primaryLabel
        }
    }

    @ViewBuilder
    private var primaryLabel: some View {
        switch appState.player.menuBarDisplay {
        case .traveling(let destination, let seconds):
            Text("✈️\(flag(for: destination))\(Self.formatShortTime(seconds))")
        case .hospitalAbroad(let destination, let seconds):
            Text("🏥\(flag(for: destination))\(Self.formatShortTime(seconds))")
        case .hospitalAtHome(let seconds):
            Text("🏥\(Self.formatShortTime(seconds))")
        case .jail(let seconds):
            Text("🚓\(Self.formatShortTime(seconds))")
        case .activeChain(let current, _, let seconds):
            HStack(spacing: 4) {
                Image(systemName: "link")
                Text(Self.formatActiveChainText(current: current, seconds: seconds, style: preferences.menuBarStyle))
            }
        case .cooldown(let kind, let seconds):
            Text("\(kind.emoji)\(Self.formatShortTime(seconds))")
        case .nextEvent(let category, let seconds):
            HStack(spacing: 4) {
                Image(systemName: category.systemImage)
                let formatted = Self.formatNextEventTime(seconds)
                Text(preferences.menuBarStyle == .verbose
                     ? "\(category.label) \(formatted)"
                     : formatted)
            }
        case .liveBar(let kind, let current, let maximum, let fulltimeSeconds):
            if appState.errorMsg != nil {
                Image(systemName: idleState.icon)
            } else {
                HStack(spacing: 4) {
                    Image(systemName: kind.systemImage)
                    Text(Self.formatLiveBarText(
                        current: current,
                        maximum: maximum,
                        fulltimeSeconds: fulltimeSeconds,
                        style: preferences.menuBarStyle
                    ))
                    .monospacedDigit()
                }
            }
        case .fallbackIcon:
            Image(systemName: idleState.icon)
        }
    }

    private var unreadMessagesCount: Int {
        max(0, appState.player.notificationCounts?.messages ?? appState.player.unreadMessages)
    }

    private var unreadEventsCount: Int {
        max(0, appState.player.notificationCounts?.events ?? 0)
    }

    private var unreadBadgeText: String? {
        guard appState.alertPreferences.menuBarUnreadBadgeEnabled else { return nil }
        return Self.formatUnreadBadge(messages: unreadMessagesCount, events: unreadEventsCount)
    }

    /// With no timer running, the icon still says something: an error, being abroad, or
    /// full energy. Glyph and spoken text come from the same case.
    private enum IdleState {
        case error, abroad, energyFull, idle

        var icon: String {
            switch self {
            case .error: return "exclamationmark.triangle.fill"
            case .abroad: return "globe"
            case .energyFull: return "bolt.fill"
            case .idle: return "bolt"
            }
        }

        var spoken: String? {
            switch self {
            case .error: return "MacTorn — error, open for details"
            case .abroad: return "MacTorn — abroad"
            case .energyFull: return "MacTorn — energy full"
            case .idle: return nil
            }
        }
    }

    private var idleState: IdleState {
        if appState.errorMsg != nil { return .error }
        if let travel = appState.player.data?.travel, travel.isAbroad { return .abroad }
        if let energy = appState.player.data?.bars?.energy, energy.current >= energy.maximum { return .energyFull }
        return .idle
    }

    private var baseAccessibilityText: String {
        switch appState.player.menuBarDisplay {
        case .fallbackIcon:
            return idleState.spoken ?? appState.player.menuBarDisplay.accessibilityDescription
        case .liveBar:
            if appState.errorMsg != nil, let spoken = IdleState.error.spoken {
                return spoken
            }
            return appState.player.menuBarDisplay.accessibilityDescription
        default:
            return appState.player.menuBarDisplay.accessibilityDescription
        }
    }

    private var accessibilityText: String {
        Self.accessibilityText(
            base: baseAccessibilityText,
            unreadMessages: unreadMessagesCount,
            unreadEvents: unreadEventsCount,
            showBadge: appState.alertPreferences.menuBarUnreadBadgeEnabled
        )
    }

    /// Compact unread count badge (`•3`, capped at `•99+`) for messages + events.
    static func formatUnreadBadge(messages: Int, events: Int) -> String? {
        let clampedMessages = max(0, messages)
        let clampedEvents = max(0, events)
        guard clampedMessages > 0 || clampedEvents > 0 else { return nil }
        if clampedMessages > 99 || clampedEvents > 99 || clampedMessages + clampedEvents > 99 {
            return "•99+"
        }
        return "•\(clampedMessages + clampedEvents)"
    }

    /// Appends spoken unread message/event counts to the base menu bar accessibility label
    /// when the unread badge is enabled and non-zero.
    static func accessibilityText(
        base: String,
        unreadMessages: Int,
        unreadEvents: Int,
        showBadge: Bool
    ) -> String {
        guard showBadge else { return base }
        let messages = max(0, unreadMessages)
        let events = max(0, unreadEvents)
        var parts: [String] = []
        if messages > 0 {
            parts.append("\(messages) unread message\(messages == 1 ? "" : "s")")
        }
        if events > 0 {
            parts.append("\(events) unread event\(events == 1 ? "" : "s")")
        }
        guard !parts.isEmpty else { return base }
        return "\(base), \(parts.joined(separator: ", "))"
    }

    /// Presentation-only mapping. `MenuBarDisplay` carries the destination *name*; the
    /// flag glyph is derived here so the model stays speakable (see `MenuBarDisplay`).
    private func flag(for destination: String?) -> String {
        TornDestination.flag(for: destination ?? "?", hasPrivateIsland: preferences.travelFlightMethod.usesPrivateIsland)
    }

    /// Menu-bar label is the one surface where a zero countdown means "0:00" rather than
    /// "Ready" — it must keep showing a time, not a word.
    private static func formatShortTime(_ seconds: Int) -> String {
        seconds <= 0 ? "0:00" : TornFormatter.clock(seconds)
    }

    /// Formats the active faction chain timer for the menu bar: `M:SS` in compact style,
    /// and `<hits> · M:SS` in verbose style.
    static func formatActiveChainText(current: Int, seconds: Int, style: MenuBarStyle) -> String {
        let formatted = formatShortTime(seconds)
        switch style {
        case .compact:
            return formatted
        case .verbose:
            return "\(current) · \(formatted)"
        }
    }

    /// Formats a live bar readout for the menu bar: `current/maximum` in compact style,
    /// and `current/maximum · <coarse fulltime>` in verbose style when filling.
    static func formatLiveBarText(
        current: Int,
        maximum: Int,
        fulltimeSeconds: Int?,
        style: MenuBarStyle
    ) -> String {
        let ratio = "\(current)/\(maximum)"
        guard style == .verbose, let fulltimeSeconds, fulltimeSeconds > 0 else {
            return ratio
        }
        let duration = fulltimeSeconds < 60 ? "<1m" : TornFormatter.coarseDuration(fulltimeSeconds)
        return "\(ratio) · \(duration)"
    }

    /// Distant next events (>= 1 hour) render as calm coarse durations ("2h 15m", "2d 3h");
    /// imminent events (< 1 hour) render as `M:SS` countdowns.
    static func formatNextEventTime(_ seconds: Int) -> String {
        if seconds >= MenuBarDisplay.coarseNextEventThreshold {
            return TornFormatter.coarseDuration(seconds)
        }
        return formatShortTime(seconds)
    }
}
