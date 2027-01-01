import AppKit
import SwiftUI

/// Modal Cmd+K Command Palette overlay for MacTorn.
/// Styled with opaque flat dispatch-board surfaces (`Theme.swift`) so it reads cleanly
/// under both Reduce Transparency and Reduce Motion.
struct CommandPaletteView: View {
    @Environment(AppState.self) private var appState
    @Environment(AppNavigationState.self) private var navigation
    @Environment(PreferencesStore.self) private var preferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.activeModalOverlay) private var activeModal
    @Environment(\.isEnabled) private var isEnabled

    @State private var viewModel = CommandPaletteViewModel()
    @State private var lastExpiredAnnouncementAt: Date?
    @FocusState private var isSearchFocused: Bool

    /// Whether this Command Palette instance currently owns modal input and may execute
    /// actions. Requires the Command Palette to be the active modal overlay (not superseded
    /// by Sentry opt-in or Feedback prompts), still presented in navigation state, and enabled.
    static func canExecuteCommand(
        activeModal: ActiveModalOverlay?,
        isShowingCommandPalette: Bool,
        isEnabled: Bool = true
    ) -> Bool {
        activeModal == .commandPalette && isShowingCommandPalette && isEnabled
    }

    private var isActiveModal: Bool {
        Self.canExecuteCommand(
            activeModal: activeModal,
            isShowingCommandPalette: navigation.isShowingCommandPalette,
            isEnabled: isEnabled
        )
    }

    private var queryBinding: Binding<String> {
        Binding(
            get: { viewModel.query },
            set: { newValue in
                if let count = viewModel.updateQuery(newValue) {
                    announceResultCount(count)
                }
            }
        )
    }

    private func currentInput() -> CommandPaletteInput {
        CommandPaletteInput.make(appState: appState, preferences: preferences)
    }

    var body: some View {
        VStack(spacing: 0) {
            searchHeader

            BoardDisclosure(item: viewModel.statusNotice) { notice in
                statusNoticeBanner(notice)
            }

            if viewModel.displayedResults.isEmpty {
                emptyState
            } else {
                resultsList(groups: viewModel.groupedResults, activeID: viewModel.activeID)
            }

            footerBar
        }
        .frame(width: 320)
        .frame(maxHeight: 440)
        .background(Board.surface, in: RoundedRectangle(cornerRadius: Board.Radius.control))
        .overlay {
            RoundedRectangle(cornerRadius: Board.Radius.control)
                .strokeBorder(Board.outline, lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: Board.Radius.control))
        .background {
            CommandPaletteInputObserver(
                viewModel: viewModel,
                onExpiredSelection: presentExpiredSelectionFeedback
            )
            .equatable()
        }
        .onAppear {
            lastExpiredAnnouncementAt = nil
            if isActiveModal {
                viewModel.syncOnAppear(input: currentInput())
                isSearchFocused = true
            } else {
                isSearchFocused = false
            }
        }
        .task(id: isActiveModal) {
            // Secondary focus pass for macOS MenuBarExtra popovers where first-responder
            // assignment can settle on the next run-loop turn. Also clears focus when
            // superseded by a higher-priority modal and restores it when returning to active.
            isSearchFocused = isActiveModal
        }
        .onChange(of: isActiveModal) { _, active in
            if active {
                viewModel.syncOnAppear(input: currentInput())
            }
            isSearchFocused = active
        }
        .onKeyPress(.upArrow) {
            guard isActiveModal else { return .ignored }
            moveSelectionAndAnnounce(by: -1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            guard isActiveModal else { return .ignored }
            moveSelectionAndAnnounce(by: 1)
            return .handled
        }
        .onKeyPress(.escape) {
            guard isActiveModal else { return .ignored }
            dismiss()
            return .handled
        }
        .onKeyPress(.return) {
            guard isActiveModal else { return .ignored }
            executeSelected()
            return .handled
        }
        .onExitCommand {
            guard isActiveModal else { return }
            dismiss()
        }
        .uiTestID("uitest.commandPalette")
    }

    // MARK: - Search Header

    private var searchHeader: some View {
        HStack(spacing: Board.Space.s) {
            Image(systemName: "magnifyingglass")
                .font(.boardStrong)
                .foregroundStyle(Board.inkSecondary)
                .accessibilityHidden(true)

            TextField("Jump to module, timer, setting…", text: queryBinding)
                .textFieldStyle(.plain)
                .font(.boardBody)
                .foregroundStyle(Board.ink)
                .focused($isSearchFocused)
                .onSubmit(executeSelected)
                .accessibilityLabel("Command palette search")
                .accessibilityHint("Type to filter modules, settings, timers, and quick links")
                .uiTestID("uitest.commandPalette.search")

            Button {
                dismiss()
            } label: {
                CommandPaletteKeycap(text: "Esc")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close command palette")
        }
        .padding(.horizontal, Board.Space.m)
        .padding(.vertical, 10)
        .background(Board.well)
        .overlay(alignment: .bottom) {
            Board.hairline.frame(height: 1)
        }
    }

    // MARK: - Results List

    private func resultsList(groups: [CommandPaletteGroup], activeID: String?) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(groups) { group in
                        sectionHeader(group.section.rawValue)

                        ForEach(group.items) { item in
                            CommandPaletteRowView(
                                item: item,
                                isSelected: item.id == activeID,
                                onActivate: { executeItem(withID: item.id) }
                            )
                            .id(item.id)
                        }
                    }
                }
            }
            .frame(maxHeight: 340)
            .onChange(of: activeID) { _, newID in
                guard let newID else { return }
                if let animation = Board.Motion.scroll(reduceMotion: reduceMotion) {
                    withAnimation(animation) {
                        proxy.scrollTo(newID, anchor: .center)
                    }
                } else {
                    proxy.scrollTo(newID, anchor: .center)
                }
            }
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.boardDetail.weight(.medium))
            .foregroundStyle(Board.inkSecondary)
            .padding(.horizontal, Board.Space.m)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Board.rail)
            .overlay(alignment: .bottom) {
                Board.hairline.frame(height: 1)
            }
            .accessibilityAddTraits(.isHeader)
    }

    private func statusNoticeBanner(_ notice: String) -> some View {
        HStack(spacing: Board.Space.xs) {
            Image(systemName: "clock.badge.exclamationmark")
                .font(.boardDetail)
                .foregroundStyle(Board.Tone.counting.ink)
                .accessibilityHidden(true)

            Text(notice)
                .font(.boardDetail)
                .foregroundStyle(Board.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, Board.Space.m)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Board.Tone.counting.wash)
        .overlay(alignment: .bottom) {
            Board.hairline.frame(height: 1)
        }
        .uiTestID("uitest.commandPalette.statusNotice")
    }

    // MARK: - Empty State

    private var emptyState: some View {
        VStack(spacing: Board.Space.s) {
            Text("No matching commands")
                .font(.boardStrong)
                .foregroundStyle(Board.ink)

            Text("Try a module name, Settings section, timer, or Quick Link.")
                .font(.boardCaption)
                .foregroundStyle(Board.inkSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            Button("Clear Search") {
                guard isActiveModal else { return }
                if let count = viewModel.clearSearch() {
                    announceResultCount(count)
                }
                isSearchFocused = true
            }
            .buttonStyle(.board)
            .padding(.top, Board.Space.xs)
            .uiTestID("uitest.commandPalette.clearSearch")
        }
        .padding(.horizontal, Board.gutter)
        .padding(.vertical, Board.Space.xl)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack {
            Text("↑↓ Navigate")
            Spacer()
            Text("Return Open")
            Spacer()
            Text("Esc Close")
        }
        .font(.boardDetail.weight(.medium).monospaced())
        .foregroundStyle(Board.inkSecondary)
        .padding(.horizontal, Board.Space.m)
        .padding(.vertical, 7)
        .background(Board.well)
        .overlay(alignment: .top) {
            Board.hairline.frame(height: 1)
        }
        .accessibilityHidden(true)
    }

    // MARK: - Actions & Navigation

    private func executeSelected() {
        executeValidated(targetID: nil)
    }

    private func executeItem(withID id: String) {
        executeValidated(targetID: id)
    }

    private func executeValidated(targetID: String?) {
        // Return can arrive through both `onSubmit` and `onKeyPress`, and pointer clicks
        // can race with dismissal or higher-priority modal handoff (Sentry/Feedback).
        // Gate execution on active modal identity, enabled state, and palette presentation
        // so an exiting or superseded palette can never execute a stale action.
        guard isActiveModal else { return }
        switch viewModel.resolveForActivation(targetID: targetID, freshInput: currentInput()) {
        case .execute(let item):
            execute(item)
        case .expired(let feedback):
            presentExpiredSelectionFeedback(feedback)
        case .noop:
            break
        }
    }

    private func execute(_ item: CommandPaletteItem) {
        switch item.action {
        case .selectTab(let tab):
            navigation.select(tab)
        case .openMoneyProperties:
            navigation.selectMoneyProperties()
        case .openSettings(let section):
            navigation.showSettings(section)
        case .muteAlerts(let preset):
            navigation.dismissCommandPalette()
            appState.muteAlerts(for: preset)
        case .resumeAlerts:
            navigation.dismissCommandPalette()
            appState.resumeAlerts()
        case .refresh:
            navigation.dismissCommandPalette()
            appState.refreshNow()
        case .quit:
            navigation.dismissCommandPalette()
            NSApplication.shared.terminate(nil)
        case .openURL(let url):
            navigation.dismissCommandPalette()
            BrowserManager.shared.open(url)
        }
    }

    private func moveSelectionAndAnnounce(by delta: Int) {
        guard let payload = viewModel.moveSelection(by: delta) else { return }
        let message = CommandPaletteEngine.selectionAnnouncement(
            for: payload.item,
            index: payload.index,
            total: payload.total
        )
        AccessibilityNotification.Announcement(message).post()
    }

    private func presentExpiredSelectionFeedback(
        _ feedback: CommandPaletteViewModel.ExpiredSelectionFeedback
    ) {
        let message = CommandPaletteEngine.expiredSelectionAnnouncement(
            expiredTitle: feedback.expiredTitle,
            remainingCount: feedback.remainingCount
        )
        viewModel.statusNotice = message
        let now = Date()
        if let last = lastExpiredAnnouncementAt, now.timeIntervalSince(last) < 0.25 {
            return
        }
        lastExpiredAnnouncementAt = now
        AccessibilityNotification.Announcement(message).post()
    }

    private func dismiss() {
        guard isActiveModal else { return }
        isSearchFocused = false
        navigation.dismissCommandPalette()
    }

    private func announceResultCount(_ count: Int) {
        let message = CommandPaletteEngine.resultCountAnnouncement(for: count)
        AccessibilityNotification.Announcement(message).post()
    }
}

// MARK: - Live App-State Input Observer

/// Observes `AppState` and `PreferencesStore` changes in isolation so arrow-key navigation
/// and row hover never trigger input snapshot computation on `CommandPaletteView.body`.
private struct CommandPaletteInputObserver: View, Equatable {
    @Environment(AppState.self) private var appState
    @Environment(PreferencesStore.self) private var preferences

    let viewModel: CommandPaletteViewModel
    let onExpiredSelection: @MainActor (CommandPaletteViewModel.ExpiredSelectionFeedback) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.viewModel === rhs.viewModel
    }

    var body: some View {
        let input = CommandPaletteInput.make(appState: appState, preferences: preferences)
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: input) { _, newInput in
                if let feedback = viewModel.updateInput(newInput) {
                    onExpiredSelection(feedback)
                }
            }
    }
}

// MARK: - Isolated Row Subview

/// Dedicated row subview owning local hover state so pointer movement only invalidates
/// the affected row instead of `CommandPaletteView.body`.
private struct CommandPaletteRowView: View {
    let item: CommandPaletteItem
    let isSelected: Bool
    let onActivate: @MainActor () -> Void

    var body: some View {
        Button(action: onActivate) {
            HStack(spacing: Board.Space.s) {
                Image(systemName: item.systemImage)
                    .font(.boardBody.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Board.accent : Board.inkSecondary)
                    .frame(width: 18, alignment: .center)
                    .accessibilityHidden(true)

                HStack(spacing: 0) {
                    Text(item.title)
                        .font(isSelected ? .boardStrong : .boardBody)
                        .foregroundStyle(Board.ink)
                        .lineLimit(1)
                    if let subtitle = item.subtitle {
                        Text(" — \(subtitle)")
                            .font(.boardBody)
                            .foregroundStyle(Board.inkSecondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: Board.Space.s)

                trailingBadge
            }
            .padding(.horizontal, Board.Space.m)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                if isSelected {
                    Board.accent.frame(width: 2)
                }
            }
            .overlay(alignment: .bottom) {
                Board.hairline.frame(height: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .boardInteractiveChrome(
            cornerRadius: 0,
            baseFill: isSelected ? Board.well : Board.surface,
            hoverFill: isSelected ? Board.well : Board.rail
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(CommandPaletteEngine.accessibilityHint(for: item))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .uiTestID("uitest.commandPalette.row.\(item.id)")
    }

    @ViewBuilder
    private var trailingBadge: some View {
        if isSelected && item.trailingText == nil {
            CommandPaletteKeycap(text: "Return", highlighted: true)
        } else if let trailing = item.trailingText {
            HStack(spacing: 4) {
                Text(trailing)
                    .font(.boardCaption.weight(.medium).monospacedDigit())
                    .foregroundStyle(item.isReadyTone ? Board.Tone.ready.ink : Board.Tone.counting.ink)
                    .lineLimit(1)
                    .fixedSize()
                if item.isExternalLink {
                    Image(systemName: "arrow.up.right.square")
                        .font(.boardDetail)
                        .foregroundStyle(isSelected ? Board.accent : Board.inkSecondary)
                        .accessibilityHidden(true)
                } else if case .selectTab = item.action {
                    Image(systemName: "chevron.right")
                        .font(.boardDetail)
                        .foregroundStyle(isSelected ? Board.accent : Board.inkSecondary)
                        .accessibilityHidden(true)
                }
            }
        } else if let shortcut = item.shortcutHint {
            CommandPaletteKeycap(text: shortcut)
        } else if item.isExternalLink {
            Image(systemName: "arrow.up.right.square")
                .font(.boardDetail)
                .foregroundStyle(Board.inkSecondary)
                .accessibilityHidden(true)
        }
    }

    private var accessibilityLabel: String {
        var parts = [item.title]
        if let subtitle = item.subtitle {
            parts.append(subtitle)
        }
        if let trailing = item.trailingText {
            parts.append(trailing)
        }
        if let shortcut = item.shortcutHint {
            parts.append(shortcut)
        }
        return parts.joined(separator: ", ")
    }
}

private struct CommandPaletteKeycap: View {
    let text: String
    var highlighted: Bool = false

    var body: some View {
        Text(text)
            .font(.boardDetail.weight(.medium).monospaced())
            .foregroundStyle(highlighted ? Board.accent : Board.inkSecondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Board.surface, in: RoundedRectangle(cornerRadius: Board.Radius.small))
            .overlay {
                RoundedRectangle(cornerRadius: Board.Radius.small)
                    .strokeBorder(Board.outline, lineWidth: 1)
            }
            .fixedSize()
    }
}

// MARK: - Live App-State Input Builder

private extension CommandPaletteInput {
    @MainActor
    static func make(appState: AppState, preferences: PreferencesStore) -> CommandPaletteInput {
        let hasAPIKey = !appState.apiKey.isEmpty
        guard hasAPIKey else {
            return CommandPaletteInput(hasAPIKey: false)
        }

        let now = appState.time.now
        let events = appState.nextEvents(now: now)
        let readyActions = NextUpSection.readyActions(
            events: events,
            player: appState.player,
            hiddenCategories: appState.hiddenNextActionCategories,
            boosterTarget: preferences.boosterCooldownTarget,
            now: now
        )
        let readyItems = readyActions.map {
            CommandPaletteReadyItem(id: $0.id, title: $0.title, spoken: $0.spoken, url: $0.url)
        }
        let upcomingEvents = events.filter { !$0.isReady }
        let isTemporarilyMuted: Bool = {
            if case .temporaryMute = appState.alertSuppressionState { return true }
            return false
        }()

        return CommandPaletteInput(
            hasAPIKey: true,
            upcomingEvents: upcomingEvents,
            readyItems: readyItems,
            quickLinks: appState.quickLinks,
            boosterTarget: preferences.boosterCooldownTarget,
            alertsEnabled: appState.alertPreferences.masterEnabled,
            isAlertsTemporarilyMuted: isTemporarilyMuted
        )
    }
}
