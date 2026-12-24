import SwiftUI

/// The faction chain as one line of the board: hits so far, and how long before it breaks.
struct ChainView: View {
    let chain: Chain
    var fetchTime: Date? = nil
    /// Mac↔Torn skew (issue #46). `chain.timeout` is an absolute server timestamp, so the
    /// tick has to be compared against Torn's now, not the Mac's.
    var serverClock: ServerClock = .synchronized

    /// Which row the chain gets. Pulled out of `body` so the choice is testable.
    enum Mode: Equatable {
        case active
        case cooldown
        /// Hits on the chain but no usable timeout. Shown rather than hidden: a chain in
        /// progress vanishing from the Faction tab reads as "no chain".
        case unavailable
        case hidden
    }

    static func mode(for chain: Chain) -> Mode {
        if chain.isActive { return .active }
        if chain.isOnCooldown { return .cooldown }
        if (chain.current ?? 0) > 0 { return .unavailable }
        return .hidden
    }

    private var hits: String { "\(chain.current ?? 0)/\(chain.maximum ?? 0)" }

    var body: some View {
        switch Self.mode(for: chain) {
        case .active:
            activeRow
        case .cooldown:
            CountdownRow(tone: .idle, title: "Chain", detail: "The faction can't start a new one yet", value: "Cooldown")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Chain on cooldown")
                .uiTestID("uitest.chain.cooldown")
        case .unavailable:
            CountdownRow(tone: .alert, title: "Chain", detail: "\(hits) hits", value: "No timer")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Chain \(hits), timeout unavailable")
                .uiTestID("uitest.chain.unavailable")
        case .hidden:
            EmptyView()
        }
    }

    /// Future local dates (`> now`), sorted ascending, at which `ChainUrgency` changes
    /// (`remaining < 180` -> `.warning`, `remaining < 60` -> `.critical`).
    static func urgencyTransitionDates(
        for chain: Chain,
        serverClock: ServerClock,
        now: Date
    ) -> [Date] {
        guard let timeout = chain.timeout, timeout > 0 else { return [] }
        // `ChainUrgency` uses `< 180` (.warning) and `< 60` (.critical), so the first server
        // seconds in those buckets are `timeout - 179` and `timeout - 59`.
        let thresholds = [180, 60]
        var dates: [Date] = []
        dates.reserveCapacity(thresholds.count)
        for threshold in thresholds {
            let (ts, overflow) = timeout.subtractingReportingOverflow(threshold - 1)
            guard !overflow, ts > 0 else { continue }
            let date = serverClock.localDate(forServerTimestamp: ts)
            if date > now {
                dates.append(date)
            }
        }
        return dates
    }

    /// Full explicit schedule for `ChainView.activeRow` urgency transitions, anchored at `now`.
    static func urgencyScheduleDates(
        for chain: Chain,
        serverClock: ServerClock,
        now: Date
    ) -> [Date] {
        [now] + urgencyTransitionDates(for: chain, serverClock: serverClock, now: now)
    }

    private var activeRow: some View {
        let anchorNow = fetchTime ?? Date()
        let scheduleDates = Self.urgencyScheduleDates(
            for: chain,
            serverClock: serverClock,
            now: anchorNow
        )

        return TimelineView(.explicit(scheduleDates)) { context in
            let remaining = chain.timeoutRemaining(at: serverClock.serverNow(context.date))
            let urgency = ChainUrgency(remaining: remaining)
            let tone = Self.tone(for: urgency)
            let valueColor = Self.valueColor(for: tone)

            VStack(spacing: 0) {
                HStack(alignment: .center, spacing: Board.Space.s) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Chain")
                            .font(.boardStrong)
                            .foregroundStyle(Board.ink)
                            .lineLimit(1)
                        Text("\(hits) hits, breaks at zero")
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                            .lineLimit(1)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Chain \(hits), \(urgency.spokenDescription)")

                    Spacer(minLength: Board.Space.s)

                    TimelineView(
                        CountdownSchedule(
                            targetTimestamp: chain.timeout,
                            serverClock: serverClock,
                            precision: .perSecond
                        )
                    ) { tick in
                        let tickRemaining = chain.timeoutRemaining(at: serverClock.serverNow(tick.date))
                        Text(TornFormatter.minutesSeconds(tickRemaining))
                            .font(.figureRow)
                            .foregroundStyle(valueColor)
                            .lineLimit(1)
                            .fixedSize()
                            .accessibilityLabel(
                                "\(TornFormatter.spokenDuration(tickRemaining, cadence: .urgent)) remaining"
                            )
                    }
                    .transaction { $0.animation = nil }
                }
                .padding(.leading, 13)
                .padding(.vertical, 8)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(tone.fill)
                        .frame(width: 3)
                        .padding(.vertical, 8)
                        .accessibilityHidden(true)
                }

                Board.hairline
                    .frame(height: 1)
                    .accessibilityHidden(true)
            }
            .transaction { $0.animation = nil }
            .accessibilityElement(children: .combine)
            .uiTestID("uitest.chain")
        }
        .transaction { $0.animation = nil }
    }

    private static func tone(for urgency: ChainUrgency) -> Board.Tone {
        switch urgency {
        case .critical: return .alert
        case .warning: return .counting
        case .healthy: return .ready
        }
    }

    private static func valueColor(for tone: Board.Tone) -> Color {
        switch tone {
        case .counting: return Board.ink
        case .ready, .alert, .idle: return tone.ink
        }
    }
}
