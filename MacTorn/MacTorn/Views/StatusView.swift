import SwiftUI

/// "You, right now": the four bars, what is ready, what is counting down, and what is
/// waiting. The player's name and state are in the panel header above.
struct StatusView: View {
    @Environment(AppState.self) private var appState
    @Environment(AppNavigationState.self) private var navigation: AppNavigationState?
    @State private var scrollRequest: BoardScrollRequest?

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

    var body: some View {
        BoardPage(scrollRequest: scrollRequest) {
            let _ = recordBodyEvaluation()
            TabModuleStateView(
                tab: .status,
                hasContent: appState.player.data != nil,
                onRetry: appState.refreshNow,
                showsGlobalErrorDetail: true
            )

            if let bars = appState.player.data?.bars {
                MeterGrid(meters: [
                    MeterReading(name: "Energy", current: bars.energy.current, maximum: bars.energy.maximum, color: Board.Meter.energy),
                    MeterReading(name: "Nerve", current: bars.nerve.current, maximum: bars.nerve.maximum, color: Board.Meter.nerve),
                    MeterReading(name: "Happy", current: bars.happy.current, maximum: bars.happy.maximum, color: Board.Meter.happy),
                    MeterReading(name: "Life", current: bars.life.current, maximum: bars.life.maximum, color: Board.Meter.life),
                ])
            }

            if !activeStatusIcons.isEmpty {
                StatusIconStripView(items: activeStatusIcons) {
                    navigation?.showSettings(.display)
                }
            }

            // Someone placed a bounty on you: a safety signal, so it sits above the board.
            if !appState.player.bountiesOnMe.isEmpty {
                bountyRow
            }

            if let missingOCItem = Self.missingOCItemAlert(
                for: appState.player.organizedCrime,
                playerId: appState.effectivePlayerId,
                itemName: { appState.itemName(for: $0) }
            ) {
                missingOCItemNotice(missingOCItem)
            }

            if appState.player.data != nil {
                NextUpSection()
            }

            // `notificationCounts` wins outright once it exists. Falling back to
            // `unreadMessages` while it is present would render an empty section, because
            // that value comes from the slower activity poll and can still be non-zero
            // after the counters have gone to zero.
            if appState.player.notificationCounts?.hasAny == true
                || (appState.player.notificationCounts == nil && appState.player.unreadMessages > 0) {
                waitingSection
            }

            AwardsPanel()

            CompetitionPanel()

            if !appState.player.activityEvents.isEmpty {
                EventsView(events: appState.player.activityEvents, serverClock: appState.player.serverClock)
            }

            BoardSection(title: "Open in Torn", trailing: {
                Button("Edit") {
                    navigation?.showSettings(.quickLinks)
                }
                .buttonStyle(.boardInline)
                .accessibilityLabel("Edit quick links")
            }) {
                if tornLinks.isEmpty {
                    BoardEmptyState(
                        title: "No quick links",
                        detail: "Select Edit to add Torn pages or restore the defaults."
                    )
                } else {
                    TornLinks(links: tornLinks)
                        .padding(.top, Board.Space.s)
                }
            }
        }
    }

    // MARK: - Status Icons

    private var activeStatusIcons: [StatusIconItem] {
        StatusIconCatalog.resolve(
            icons: appState.player.data?.icons,
            hiddenCategories: appState.preferences.hiddenStatusIconCategories
        )
    }

    // MARK: - Bounty

    private var bountyRow: some View {
        let bounties = appState.player.bountiesOnMe
        let total = NumericSafety.total(bounties.map(\.reward))
        let amount = total.map { TornFormatter.formatMoney($0) } ?? "Unavailable"
        let title = bounties.count == 1 ? "Bounty on you" : "\(bounties.count) bounties on you"
        return InteractiveRowButton(
            accessibilityLabel: "\(title), \(amount)",
            accessibilityHint: "Opens the bounty list in Torn",
            action: { BrowserManager.shared.open(TornLink.bounties) }
        ) {
            CountdownRow(
                tone: .alert,
                title: title,
                detail: "Opens the bounty list",
                value: amount,
                destinationCue: .externalLink
            )
        }
    }

    // MARK: - Missing OC Item

    struct MissingOCItemAlert: Equatable {
        let itemID: Int?
        let itemName: String?
        let detail: String
    }

    static func missingOCItemAlert(
        for oc: OrganizedCrime2?,
        playerId: Int?,
        itemName: (Int) -> String
    ) -> MissingOCItemAlert? {
        guard let oc,
              let playerId,
              let requirement = oc.missingItemRequirement(playerId: playerId) else {
            return nil
        }
        let itemLabel = requirement.displayLabel(itemName: itemName)
        let position = oc.mySlot(playerId: playerId)?.position.flatMap { $0.isEmpty ? nil : $0 }
        let detail = position.map { "\(itemLabel) required for \(oc.name) (\($0))" }
            ?? "\(itemLabel) required for \(oc.name)"
        let validItemID = requirement.id.flatMap { $0 > 0 ? $0 : nil }
        return MissingOCItemAlert(
            itemID: validItemID,
            itemName: validItemID.map(itemName),
            detail: detail
        )
    }

    private func missingOCItemNotice(_ alert: MissingOCItemAlert) -> some View {
        BoardNotice(
            tone: .alert,
            message: "Missing OC item",
            detail: alert.detail
        ) {
            if let itemID = alert.itemID {
                Button("Buy") {
                    BrowserManager.shared.open(TornLink.itemMarket(itemID: itemID))
                }
                .buttonStyle(.boardInline)
                .accessibilityLabel("Buy \(alert.itemName ?? "Item #\(itemID)") on the Item Market")
            }
        }
        .uiTestID("uitest.status.ocMissingItem")
    }

    // MARK: - Waiting for you

    /// Torn's own header counters: what is sitting unread. Each opens its page.
    private var waitingSection: some View {
        let counts = appState.player.notificationCounts
        let messages = counts?.messages ?? appState.player.unreadMessages
        let awardsModuleEnabled = appState.companion.enabled.contains(.awards)
        let items: [(count: Int, noun: String, url: URL)] = [
            (messages, "message", TornLink.messages),
            (counts?.events ?? 0, "event", TornLink.events),
            (counts?.awards ?? 0, "award", TornLink.awards),
            (counts?.competition ?? 0, "competition", TornLink.page("competition.php")),
        ].filter { $0.count > 0 }

        return BoardSection("Waiting for you") {
            HStack(alignment: .firstTextBaseline, spacing: Board.Space.l) {
                ForEach(items, id: \.noun) { item in
                    let scrollsToAwards = item.noun == "award" && awardsModuleEnabled
                    Button {
                        if scrollsToAwards {
                            scrollRequest = BoardScrollRequest(id: AwardsPanel.scrollAnchorID, anchor: .top)
                        } else {
                            BrowserManager.shared.open(item.url)
                        }
                    } label: {
                        CountLabel(count: item.count, noun: item.noun)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        scrollsToAwards
                            ? "\(item.count) \(item.noun)\(item.count == 1 ? "" : "s") waiting. Scrolls to Awards & Merits."
                            : "\(item.count) \(item.noun)\(item.count == 1 ? "" : "s") waiting. Opens Torn."
                    )
                }
                Spacer(minLength: 0)
            }
            .padding(.top, Board.Space.s)
        }
    }

    // MARK: - Links

    private var tornLinks: [TornLinks.Link] {
        appState.quickLinks.compactMap { shortcut in
            guard let url = URL(string: shortcut.url), BrowserManager.isWebURL(url) else { return nil }
            return TornLinks.Link(id: shortcut.id, title: shortcut.name, url: url)
        }
    }
}
