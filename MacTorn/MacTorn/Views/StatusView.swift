import SwiftUI

/// "You, right now": the four bars, what is ready, what is counting down, and what is
/// waiting. The player's name and state are in the panel header above.
struct StatusView: View {
    @Environment(AppState.self) private var appState
    @Environment(AppNavigationState.self) private var navigation: AppNavigationState?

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
        BoardPage {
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

            if let rehab = appState.personalRehabEstimate {
                addictionRehabSection(rehab)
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

    // MARK: - Addiction & Rehab

    private func addictionRehabSection(_ rehab: RehabEstimate) -> some View {
        let method = appState.preferences.travelFlightMethod
        let roundTripText = Self.switzerlandRoundTripDescription(method: method)
        let lifetimeRehabs = rehab.personalDrugStats?.rehabilitations ?? rehab.safePlan?.lifetimeRehabs
        let levelDetail: String = {
            if let lifetime = lifetimeRehabs {
                return "\(rehab.sourceDetailPrefix) · \(TornFormatter.formatNumber(lifetime)) lifetime rehabs"
            }
            return rehab.sourceDetailPrefix
        }()

        return BoardSection(
            "Addiction & rehab",
            note: rehab.personalDrugStats != nil ? "Personal stats" : "Status icon"
        ) {
            ValueRow(
                label: "Addiction level",
                value: rehab.addictionDisplayLabel,
                detail: levelDetail,
                tone: .alert,
                isFigure: false
            )

            if let plan = rehab.safePlan {
                ValueRow(
                    label: "Safe rehabs",
                    value: plan.safeRehabsLabel,
                    detail: "Daily addiction decay at \(RehabEstimator.dailyDecayTimeLabel)",
                    isFigure: false
                )

                BoardRow {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: Board.Space.m) {
                            Text("Est. Switzerland trip")
                                .font(.boardBody)
                                .foregroundStyle(Board.ink)
                            Spacer(minLength: Board.Space.s)
                            Text(TornFormatter.formatMoney(plan.estimatedFee))
                                .font(.figureValue)
                                .foregroundStyle(Board.ink)
                                .multilineTextAlignment(.trailing)
                        }
                        HStack(alignment: .center, spacing: Board.Space.s) {
                            Text(roundTripText)
                                .font(.boardDetail)
                                .foregroundStyle(Board.inkSecondary)
                                .lineLimit(1)
                            Spacer(minLength: Board.Space.s)
                            travelAgencyButton
                        }
                    }
                }
            } else {
                ValueRow(
                    label: "Switzerland rehab",
                    value: "\(TornFormatter.formatMoney(RehabEstimator.sessionFee)) / rehab",
                    detail: "Daily addiction decay at \(RehabEstimator.dailyDecayTimeLabel) · Check live slider in Switzerland",
                    isFigure: false
                )

                BoardRow {
                    HStack(alignment: .center, spacing: Board.Space.s) {
                        Text(roundTripText)
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                            .lineLimit(1)
                        Spacer(minLength: Board.Space.s)
                        travelAgencyButton
                    }
                }
            }
        }
        .uiTestID("uitest.status.addictionRehab")
    }

    private var travelAgencyButton: some View {
        Button("Travel agency") {
            BrowserManager.shared.open(TornLink.travelAgency)
        }
        .buttonStyle(.boardInline)
        .accessibilityLabel("Open Travel agency in Torn")
        .accessibilityHint("Opens the Torn travel agency to fly to Switzerland for rehab")
    }

    static func switzerlandRoundTripDescription(method: TornDestination.FlightMethod) -> String {
        let totalMinutes = TornDestination.switzerland.flightTimeMinutes(method: method) * 2
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        let duration = hours > 0 ? "\(hours)h \(minutes)m" : "\(minutes)m"
        let methodLabel: String
        switch method {
        case .standard: methodLabel = "Standard"
        case .airstrip: methodLabel = "Airstrip"
        case .wlt: methodLabel = "WLT"
        case .businessClass: methodLabel = "Business Class"
        }
        return "\(duration) round trip (\(methodLabel))"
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
        let items: [(count: Int, noun: String, url: URL)] = [
            (messages, "message", TornLink.messages),
            (counts?.events ?? 0, "event", TornLink.events),
            (counts?.awards ?? 0, "award", TornLink.page("awards.php")),
            (counts?.competition ?? 0, "competition", TornLink.page("competition.php")),
        ].filter { $0.count > 0 }

        return BoardSection("Waiting for you") {
            HStack(alignment: .firstTextBaseline, spacing: Board.Space.l) {
                ForEach(items, id: \.noun) { item in
                    Button {
                        BrowserManager.shared.open(item.url)
                    } label: {
                        CountLabel(count: item.count, noun: item.noun)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(item.count) \(item.noun)\(item.count == 1 ? "" : "s") waiting. Opens Torn.")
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
