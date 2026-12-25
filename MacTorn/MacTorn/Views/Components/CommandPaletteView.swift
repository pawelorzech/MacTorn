import AppKit
import SwiftUI

/// Modal Cmd+K Command Palette overlay for MacTorn.
/// Styled with opaque flat dispatch-board surfaces (`Theme.swift`) so it reads cleanly
/// under both Reduce Transparency and Reduce Motion.
struct CommandPaletteView: View {
    @Environment(AppState.self) private var appState
    @Environment(AppNavigationState.self) private var navigation
    @Environment(PreferencesStore.self) private var preferences

    @State private var query = ""
    @State private var selection = CommandPaletteSelectionState()
    @State private var hoveredID: String?
    @State private var statusNotice: String?
    @State private var lastExpiredAnnouncementAt: Date?
    @FocusState private var isSearchFocused: Bool

    private let engine = CommandPaletteEngine()

    private var allItems: [CommandPaletteItem] {
        let hasAPIKey = !appState.apiKey.isEmpty
        guard hasAPIKey else {
            return engine.items(from: CommandPaletteInput(hasAPIKey: false))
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

        return engine.items(
            from: CommandPaletteInput(
                hasAPIKey: true,
                upcomingEvents: upcomingEvents,
                readyItems: readyItems,
                quickLinks: appState.quickLinks,
                boosterTarget: preferences.boosterCooldownTarget,
                alertsEnabled: appState.alertPreferences.masterEnabled,
                isAlertsTemporarilyMuted: isTemporarilyMuted
            )
        )
    }

    private func computeResults() -> [CommandPaletteItem] {
        engine.search(query: query, in: allItems)
    }

    var body: some View {
        let liveResults = computeResults()
        let displayedResults = selection.hasSynced ? selection.displayedItems : liveResults
        let currentGroups = engine.grouped(displayedResults)
        let activeID = selection.hasSynced ? selection.selectedID : liveResults.first?.id

        VStack(spacing: 0) {
            searchHeader

            if let notice = statusNotice {
                statusNoticeBanner(notice)
            }

            if displayedResults.isEmpty {
                emptyState
            } else {
                resultsList(groups: currentGroups, activeID: activeID)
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
        .onAppear {
            statusNotice = nil
            lastExpiredAnnouncementAt = nil
            selection.reset(with: computeResults())
            isSearchFocused = true
        }
        .task {
            // Secondary focus pass for macOS MenuBarExtra popovers where first-responder
            // assignment can settle on the next run-loop turn.
            isSearchFocused = true
        }
        .onChange(of: query) { _, _ in
            statusNotice = nil
            let updated = computeResults()
            selection.reset(with: updated)
            announceResultCount(updated.count)
        }
        .onChange(of: liveResults) { _, updated in
            if selection.reconcile(with: updated) {
                presentExpiredSelectionFeedback(remainingCount: updated.count)
            }
        }
        .onKeyPress(.upArrow) {
            moveSelectionAndAnnounce(by: -1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            moveSelectionAndAnnounce(by: 1)
            return .handled
        }
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
        .onKeyPress(.return) {
            executeSelected()
            return .handled
        }
        .onExitCommand(perform: dismiss)
        .uiTestID("uitest.commandPalette")
    }

    // MARK: - Search Header

    private var searchHeader: some View {
        HStack(spacing: Board.Space.s) {
            Image(systemName: "magnifyingglass")
                .font(.boardStrong)
                .foregroundStyle(Board.inkSecondary)
                .accessibilityHidden(true)

            TextField("Jump to module, timer, setting…", text: $query)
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
                keycap("Esc")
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
                            let isSelected = item.id == activeID
                            let isHovered = hoveredID == item.id
                            resultRow(item: item, isSelected: isSelected, isHovered: isHovered)
                                .id(item.id)
                                .onHover { hovering in
                                    hoveredID = hovering ? item.id : (hoveredID == item.id ? nil : hoveredID)
                                }
                        }
                    }
                }
            }
            .frame(maxHeight: 340)
            .onChange(of: activeID) { _, newID in
                guard let newID else { return }
                proxy.scrollTo(newID, anchor: .center)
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

    private func resultRow(item: CommandPaletteItem, isSelected: Bool, isHovered: Bool) -> some View {
        Button {
            executeItem(withID: item.id)
        } label: {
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

                trailingBadge(for: item, isSelected: isSelected)
            }
            .padding(.horizontal, Board.Space.m)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(rowBackground(isSelected: isSelected, isHovered: isHovered))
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
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel(for: item))
        .accessibilityHint(CommandPaletteEngine.accessibilityHint(for: item))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .uiTestID("uitest.commandPalette.row.\(item.id)")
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

    @ViewBuilder
    private func trailingBadge(for item: CommandPaletteItem, isSelected: Bool) -> some View {
        if isSelected && item.trailingText == nil {
            keycap("Return", highlighted: true)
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
            keycap(shortcut)
        } else if item.isExternalLink {
            Image(systemName: "arrow.up.right.square")
                .font(.boardDetail)
                .foregroundStyle(Board.inkSecondary)
                .accessibilityHidden(true)
        }
    }

    private func rowBackground(isSelected: Bool, isHovered: Bool) -> Color {
        if isSelected { return Board.well }
        if isHovered { return Board.rail }
        return Board.surface
    }

    private func keycap(_ text: String, highlighted: Bool = false) -> some View {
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
                query = ""
                statusNotice = nil
                selection.reset(with: computeResults())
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
        // can race with dismissal or cross-window state changes. Every action closes the
        // palette, so a second arrival finds it closed and does nothing.
        guard navigation.isShowingCommandPalette else { return }
        let liveResults = computeResults()
        let hadTarget = targetID != nil || selection.selectedID != nil
        let resolved: CommandPaletteItem?
        if let targetID {
            resolved = selection.resolveForActivation(id: targetID, in: liveResults)
        } else {
            resolved = selection.resolveSelectedForActivation(in: liveResults)
        }
        guard let item = resolved else {
            if hadTarget || selection.expiredItemTitle != nil {
                presentExpiredSelectionFeedback(remainingCount: liveResults.count)
            }
            return
        }
        statusNotice = nil
        execute(item)
    }

    private func execute(_ item: CommandPaletteItem) {
        switch item.action {
        case .selectTab(let tab):
            navigation.select(tab)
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
        let previousID = selection.selectedID
        selection.moveSelection(by: delta)
        statusNotice = nil
        guard let newID = selection.selectedID,
              newID != previousID,
              let index = selection.displayedItems.firstIndex(where: { $0.id == newID }) else {
            return
        }
        let item = selection.displayedItems[index]
        let message = CommandPaletteEngine.selectionAnnouncement(
            for: item,
            index: index,
            total: selection.displayedItems.count
        )
        AccessibilityNotification.Announcement(message).post()
    }

    private func presentExpiredSelectionFeedback(remainingCount: Int) {
        let message = CommandPaletteEngine.expiredSelectionAnnouncement(
            expiredTitle: selection.expiredItemTitle,
            remainingCount: remainingCount
        )
        statusNotice = message
        let now = Date()
        if let last = lastExpiredAnnouncementAt, now.timeIntervalSince(last) < 0.25 {
            return
        }
        lastExpiredAnnouncementAt = now
        AccessibilityNotification.Announcement(message).post()
    }

    private func dismiss() {
        navigation.dismissCommandPalette()
    }

    private func accessibilityLabel(for item: CommandPaletteItem) -> String {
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

    private func announceResultCount(_ count: Int) {
        let message = CommandPaletteEngine.resultCountAnnouncement(for: count)
        AccessibilityNotification.Announcement(message).post()
    }
}
