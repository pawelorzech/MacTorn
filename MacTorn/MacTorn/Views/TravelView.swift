import SwiftUI

/// Where the player is, how long until they land, and what the trip is worth: flight
/// times, landing alerts and shop prices.
struct TravelView: View {
    @Environment(AppState.self) private var appState
    @Environment(PreferencesStore.self) private var preferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var foreignStockUndo = UndoController<RemovedForeignStockWatchRule>()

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

    private var selectedFlightMethod: TornDestination.FlightMethod {
        preferences.travelFlightMethod
    }

    var body: some View {
        @Bindable var preferences = preferences
        BoardPage(showsBanner: appState.foreignStocks.isEnabled && foreignStockUndo.pending != nil) {
            let _ = recordBodyEvaluation()
            TabModuleStateView(
                tab: .travel,
                hasContent: appState.player.data?.travel != nil,
                onRetry: appState.refreshNow
            )

            if let travel = appState.player.data?.travel {
                if travel.isTraveling {
                    FlightBoard(travel: travel)
                } else if travel.isAbroad {
                    abroad(travel)
                } else {
                    inTornHeader
                }
            } else {
                // No travel data: don't claim "In Torn" — the player may well be abroad.
                BoardEmptyState(title: "Travel status unavailable",
                                detail: "Torn hasn't told MacTorn where you are yet.")
            }

            alertsSection

            if let travel = appState.player.data?.travel, !travel.isTraveling, !travel.isAbroad {
                flightTimesSection
            }

            if appState.foreignStocks.isEnabled {
                ForeignStockPanel(flightMethod: $preferences.travelFlightMethod, undo: foreignStockUndo)
            }
            // The catalog lookup covers every Torn shop, not only abroad; the live feed adds to it.
            ShopPricesPanel()

            BoardSection("Open in Torn") {
                TornLinks(links: [
                    TornLinks.Link(title: "Travel agency", url: TornLink.travelAgency),
                    TornLinks.Link(title: "Item market", url: TornLink.itemMarket),
                ], columns: 2)
                .padding(.top, Board.Space.s)
            }
        } banner: {
            if appState.foreignStocks.isEnabled {
                PendingUndoBanner(controller: foreignStockUndo, message: \.message) {
                    undoRemovedWatchRule()
                }
            }
        }
        .onDisappear {
            foreignStockUndo.reset()
        }
    }

    private func undoRemovedWatchRule() {
        foreignStockUndo.undo(
            reduceMotion: reduceMotion,
            announcement: { $0.restoreAnnouncement }
        ) { removed in
            appState.foreignStocks.restoreWatchRule(removed.rule, at: removed.index)
        }
    }

    // MARK: - In Torn

    private var inTornHeader: some View {
        HStack(alignment: .center, spacing: Board.Space.s) {
            PlaceLine(tone: .ready, place: "In Torn", note: "Ready to travel")
            if let cash = appState.player.moneyData?.cash {
                Spacer(minLength: Board.Space.s)
                VStack(alignment: .trailing, spacing: 2) {
                    Text("Wallet")
                        .font(.boardCaption)
                        .foregroundStyle(Board.inkSecondary)
                    Text(TornFormatter.formatMoney(cash))
                        .font(.figureValue)
                        .foregroundStyle(Board.ink)
                        .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    // MARK: - Abroad

    private func abroad(_ travel: Travel) -> some View {
        VStack(alignment: .leading, spacing: Board.Space.m) {
            PlaceLine(tone: .idle,
                      place: travel.destination.map { "In \($0)" } ?? "Abroad",
                      note: "Away from Torn")
            Button("Return to Torn") { openTorn(TornLink.travelAgency) }
                .buttonStyle(.boardPrimary)
                .accessibilityHint("Opens the travel agency in your browser")
        }
    }

    // MARK: - Landing alerts

    private var alertsSection: some View {
        let isMuted = !appState.alertPreferences.masterEnabled
        return BoardSection("Alert me before landing") {
            BoardDisclosure(isPresented: isMuted) {
                BoardNotice(
                    tone: .idle,
                    message: "Landing alerts are muted",
                    detail: "All notifications are turned off in Settings."
                ) {
                    Button("Turn on") {
                        appState.alertPreferences.masterEnabled = true
                    }
                    .buttonStyle(.boardInline)
                    .accessibilityLabel("Turn on all notifications")
                }
                .accessibilityElement(children: .contain)
                .padding(.top, Board.Space.s)
            }

            LandingAlertChips(isMuted: isMuted)
                .padding(.top, Board.Space.s)
        }
    }

    // MARK: - Flight times

    private var flightTimesSection: some View {
        @Bindable var preferences = preferences
        let snapshot = appState.makeTravelConflictSnapshot(now: appState.time.now)
        let conflictsByDestination = TravelConflictEvaluator.summariesByDestination(
            method: selectedFlightMethod,
            snapshot: snapshot,
            hidden: appState.hiddenNextActionCategories
        )

        let personalRehab = appState.personalRehabEstimate

        return BoardSection(title: "Flight times", trailing: {
            FlightMethodPicker(selection: $preferences.travelFlightMethod)
        }) {
            ForEach(TornDestination.allCases) { destination in
                let conflict = conflictsByDestination[destination]
                let rehabNote = Self.switzerlandRehabNote(for: destination, rehab: personalRehab)
                InteractiveBoardRow(
                    destinationCue: .externalLink,
                    verticalPadding: 6,
                    accessibilityLabel: destinationAccessibilityLabel(
                        for: destination,
                        conflict: conflict,
                        rehabNote: rehabNote?.text
                    ),
                    accessibilityHint: "Estimated with \(selectedFlightMethod.rawValue.lowercased()) travel. Opens the travel agency.",
                    action: { BrowserManager.shared.open(TornLink.travelAgency) }
                ) {
                    HStack(alignment: (conflict == nil && rehabNote == nil) ? .firstTextBaseline : .center, spacing: Board.Space.s) {
                        Text(destination.flag)
                            .font(.boardBody)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(destination.rawValue)
                                .font(.boardBody)
                                .foregroundStyle(Board.ink)
                            if let rehabNote {
                                Text(rehabNote.text)
                                    .font(.boardDetail)
                                    .foregroundStyle(rehabNote.tone.ink)
                                    .monospacedDigit()
                                    .lineLimit(1)
                            }
                            if let conflict {
                                Text(conflict.inlineLabel)
                                    .font(.boardDetail)
                                    .foregroundStyle(conflict.severity.boardTone.ink)
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .help(conflict.tooltipSummary)
                            }
                        }
                        Spacer(minLength: Board.Space.s)
                        Text(destination.flightTimeFormatted(method: selectedFlightMethod))
                            .font(.figureValue)
                            .foregroundStyle(Board.ink)
                    }
                }
            }

            Text(estimateNote)
                .font(.boardDetail)
                .foregroundStyle(Board.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, Board.Space.s)
        }
    }

    static func switzerlandRehabNote(
        for destination: TornDestination,
        rehab: RehabEstimate?
    ) -> (text: String, tone: Board.Tone)? {
        guard destination == .switzerland, let rehab else { return nil }
        if let plan = rehab.safePlan {
            if plan.recommendedRehabs > 0 {
                return ("Rehab: \(plan.safeRehabsLabel) (\(TornFormatter.formatMoney(plan.estimatedFee)))", .alert)
            }
            return ("Rehab: \(plan.safeRehabsLabel)", .idle)
        }
        if let stats = rehab.personalDrugStats {
            return ("Addiction: \(rehab.addictionDisplayLabel) · \(TornFormatter.formatNumber(stats.rehabilitations)) lifetime rehabs", .alert)
        }
        return ("Addiction: \(rehab.addictionDisplayLabel)", .alert)
    }

    private func destinationAccessibilityLabel(
        for destination: TornDestination,
        conflict: TravelConflictSummary?,
        rehabNote: String? = nil
    ) -> String {
        var parts = ["\(destination.rawValue), about \(destination.flightTimeFormatted(method: selectedFlightMethod))"]
        if let rehabNote {
            parts.append(rehabNote)
        }
        if let conflict {
            parts.append(conflict.spokenSummary)
        }
        return parts.joined(separator: ". ")
    }

    private var estimateNote: String {
        Self.estimateNote(for: selectedFlightMethod)
    }

    static func estimateNote(for method: TornDestination.FlightMethod) -> String {
        let base = "Torn's base times; a real flight can differ by ±\(TornDestination.estimateVariancePercent)%. "
            + "Timer conflicts compare \(TravelConflictEvaluator.trackedConflictScopeSummary) against base round-trip times. "
            + "A flight in progress counts down from Torn's own arrival time."
        switch method {
        case .standard:
            return base
        case .airstrip:
            return "Airstrip times need the Private Island Airstrip upgrade and a hired pilot. " + base
        case .wlt:
            return "WLT Private Jet times require the Wind Lines Travel stock benefit block. " + base
        case .businessClass:
            return "Business Class times require a Business Class Ticket. " + base
        }
    }
}

extension TravelTimerConflict.Severity {
    var boardTone: Board.Tone {
        switch self {
        case .bar: return .counting
        case .urgent: return .alert
        }
    }
}

/// "In Torn" / "In Japan": the place as the screen's headline, with a state dot.
private struct PlaceLine: View {
    let tone: Board.Tone
    let place: String
    let note: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(place)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(Board.ink)
            HStack(spacing: 6) {
                StateDot(tone: tone)
                Text(note)
                    .font(.boardCaption)
                    .foregroundStyle(Board.inkSecondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A flight in progress: the one screen where a single countdown gets the whole width.
/// Observes `travelSecondsRemaining`, which AppState ticks against Torn's clock.
struct FlightBoard: View {
    @Environment(AppState.self) private var appState
    /// `destination` is optional because `Travel.isTraveling` only requires a positive
    /// `time_left`: Torn can report an in-progress flight before the destination is set.
    let travel: Travel

    private var secondsRemaining: Int { appState.player.travelSecondsRemaining }

    private var progress: Double {
        Travel.flightProgress(arrival: travel.timestamp ?? 0, departure: travel.departed ?? 0,
                              remainingSeconds: secondsRemaining)
    }

    private var spokenCountdown: String {
        let destinationPhrase = travel.destination.map { "Flying to \($0)" } ?? "Flying, destination pending"
        guard secondsRemaining > 0 else {
            return "\(destinationPhrase), Landed"
        }
        return "\(destinationPhrase), arriving in \(TornFormatter.spokenDuration(secondsRemaining))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .lastTextBaseline, spacing: Board.Space.m) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Flying to")
                        .font(.boardCaption)
                        .foregroundStyle(Board.inkSecondary)
                    Text(travel.destination ?? "Destination pending")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(Board.ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                Spacer(minLength: Board.Space.s)
                Text(TornFormatter.clock(secondsRemaining, zeroText: "Landed"))
                    .font(.figureHero)
                    .foregroundStyle(Board.Tone.counting.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spokenCountdown)

            ProgressLine(progress: progress, color: Board.Tone.counting.fill, height: 4)
                .accessibilityHidden(false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Flight progress")
                .accessibilityValue("\(Int(progress * 100)) percent")
                .uiTestID("uitest.travel.progress")

            HStack(alignment: .firstTextBaseline) {
                if let departed = travel.departed, departed > 0 {
                    Text("Left \(Self.time(departed))")
                }
                Spacer(minLength: Board.Space.s)
                if let arrival = travel.timestamp, arrival > 0 {
                    Text("Lands \(Self.time(arrival))")
                }
            }
            .font(.boardCaption)
            .foregroundStyle(Board.inkSecondary)
        }
        .transaction { $0.animation = nil }
    }

    private static func time(_ unix: Int) -> String {
        Date(timeIntervalSince1970: TimeInterval(unix)).formatted(date: .omitted, time: .shortened)
    }
}

/// Row of pre-landing reminder chips shared between Travel and Settings.
struct LandingAlertChips: View {
    @Environment(AppState.self) private var appState
    var isMuted: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            ForEach(appState.travelNotificationSettings) { setting in
                ToggleChip(title: setting.shortDisplayName, isOn: Binding(
                    get: { setting.enabled },
                    set: { newValue in
                        var updated = setting
                        updated.enabled = newValue
                        appState.updateTravelNotificationSetting(updated)
                    }
                ))
                .accessibilityLabel(setting.displayName)
                .accessibilityHint(isMuted ? "All notifications are turned off in Settings." : "")
            }
        }
        .opacity(isMuted ? 0.55 : 1)
    }
}
