import SwiftUI

/// "What am I worth right now": the total across everything MacTorn can see, then the cash
/// and vault it is made of.
struct MoneyView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openMacTornSettings) private var openSettings
    @State private var isBreakdownExpanded = false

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
                tab: .money,
                hasContent: appState.player.moneyData != nil,
                onRetry: appState.refreshNow
            )

            if let money = appState.player.moneyData {
                totalHero(money)
                moneySection(money)
                if let networth = appState.player.networthData, !networth.breakdownBuckets.isEmpty {
                    networthBreakdownSection(networth)
                }
            } else if appState.isLoading {
                Text("Loading money")
                    .font(.boardCaption)
                    .foregroundStyle(Board.inkSecondary)
            } else {
                // A completed refresh with no money data means the key can't read it, so
                // say so instead of spinning "Loading" forever.
                BoardEmptyState(
                    title: "No money data",
                    detail: "Your API key may not have access. Check its permissions in Settings."
                ) {
                    Button("Account Settings") { openSettings(.account) }
                        .buttonStyle(.boardInline)
                        .accessibilityLabel("Open Account Settings")
                }
            }

            // Renders nothing unless the trades module is on.
            TradesPanel()

            BoardSection("Open in Torn") {
                TornLinks(links: [
                    TornLinks.Link(title: "Send money", url: TornLink.page("sendcash.php")),
                    TornLinks.Link(title: "Bazaar", url: TornLink.page("bazaar.php")),
                    TornLinks.Link(title: "Bank", url: TornLink.bank),
                ])
                .padding(.top, Board.Space.s)
            }
        }
        .accessibilityIdentifier("account.money")
    }

    // MARK: - Total

    @ViewBuilder
    private func totalHero(_ money: MoneyData) -> some View {
        if let networth = appState.player.networthData {
            officialNetworthHero(networth)
        } else {
            trackedFallbackHero(money)
        }
    }

    private func officialNetworthHero(_ networth: NetworthData) -> some View {
        let amount = TornFormatter.formatMoney(networth.total)
        let delta = appState.player.dailyNetworthBaseline?.delta(currentTotal: networth.total)
        let deltaLine = delta.map { formatDeltaLine($0) }
        let deltaColor: Color = {
            guard let delta else { return Board.inkSecondary }
            if delta.amount > 0 { return Board.Tone.ready.ink }
            if delta.amount < 0 { return Board.Tone.alert.ink }
            return Board.inkSecondary
        }()
        let spoken = deltaLine.map { "Net worth: \(amount), \($0)" } ?? "Net worth: \(amount)"

        return VStack(alignment: .leading, spacing: 2) {
            Text("Net worth")
                .font(.boardCaption)
                .foregroundStyle(Board.inkSecondary)
            Text(amount)
                .font(.figure(34))
                .foregroundStyle(Board.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            if let deltaLine {
                Text(deltaLine)
                    .font(.boardDetail.monospacedDigit())
                    .foregroundStyle(deltaColor)
                    .fixedSize(horizontal: false, vertical: true)
                    .uiTestID("uitest.money.dailyDelta")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .uiTestID("uitest.money.totalTracked")
    }

    private func formatDeltaLine(_ delta: NetworthDelta) -> String {
        let signedAmount = TornFormatter.formatSignedMoney(delta.amount)
        if let percent = delta.percent.flatMap(TornFormatter.formatSignedPercent) {
            return "\(signedAmount) (\(percent)) since the first reading today (TCT)"
        }
        return "\(signedAmount) since the first reading today (TCT)"
    }

    private func trackedFallbackHero(_ money: MoneyData) -> some View {
        let propertyMarketTotal = NumericSafety.total((appState.player.propertiesData ?? []).map(\.marketprice))
        let stocksMarketTotal = NumericSafety.optionalTotal(appState.player.stocksData.map {
            $0.marketValue(using: appState.stocksMetadata)
        })
        let totalTracked = NumericSafety.optionalTotal([
            money.cash,
            money.vault,
            money.cityBankAmount,
            money.cayman,
            propertyMarketTotal,
            stocksMarketTotal
        ])
        let amount = TornFormatter.formatMoney(totalTracked)

        return VStack(alignment: .leading, spacing: 2) {
            Text("Total tracked")
                .font(.boardCaption)
                .foregroundStyle(Board.inkSecondary)
            Text(amount)
                .font(.figure(34))
                .foregroundStyle(Board.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text("Cash, vault, City Bank, Cayman, properties and stocks")
                .font(.boardDetail)
                .foregroundStyle(Board.inkSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Total Tracked: \(amount)")
        .uiTestID("uitest.money.totalTracked")
    }

    // MARK: - Net worth breakdown

    private func networthBreakdownSection(_ networth: NetworthData) -> some View {
        let buckets = networth.breakdownBuckets
        return BoardSection(title: "Net worth breakdown", trailing: {
            Button {
                isBreakdownExpanded.toggle()
            } label: {
                HStack(spacing: 4) {
                    Text(isBreakdownExpanded ? "Hide" : "\(buckets.count) \(buckets.count == 1 ? "bucket" : "buckets")")
                    Image(systemName: isBreakdownExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Net worth breakdown, \(buckets.count) \(buckets.count == 1 ? "bucket" : "buckets")")
            .accessibilityValue(isBreakdownExpanded ? "Expanded" : "Collapsed")
            .uiTestID("uitest.money.networthBreakdown.toggle")
        }) {
            if isBreakdownExpanded {
                ForEach(buckets) { bucket in
                    let formatted = TornFormatter.formatMoney(bucket.amount)
                    MoneyLine(
                        label: bucket.label,
                        value: formatted,
                        spoken: "\(bucket.label): \(formatted)",
                        labelTone: bucket.isLiability ? .alert : nil,
                        valueTone: bucket.isLiability ? .alert : nil
                    )
                    .uiTestID("uitest.money.networth.\(bucket.id)")
                }
            }
        }
    }

    // MARK: - Rows

    private func moneySection(_ money: MoneyData) -> some View {
        BoardSection("Money") {
            MoneyLine(
                label: "On hand",
                value: TornFormatter.formatMoney(money.cash),
                spoken: "On Hand: \(TornFormatter.formatMoney(money.cash))"
            )
            .uiTestID("uitest.money.cash")

            MoneyLine(
                label: "Vault",
                value: TornFormatter.formatMoney(money.vault),
                spoken: "Vault: \(TornFormatter.formatMoney(money.vault))"
            )
            .uiTestID("uitest.money.vault")

            if money.cityBankAmount > 0 {
                cityBankRow(money)
            }

            if money.cayman > 0 {
                MoneyLine(
                    label: "Cayman",
                    value: TornFormatter.formatMoney(money.cayman),
                    spoken: "Cayman: \(TornFormatter.formatMoney(money.cayman))"
                )
                .uiTestID("uitest.money.cayman")
            }

            MoneyLine(
                label: "Points",
                value: TornFormatter.formatNumber(money.points),
                spoken: "Points: \(money.points)"
            )
            .uiTestID("uitest.money.points")

            MoneyLine(
                label: "Tokens",
                value: TornFormatter.formatNumber(money.tokens),
                spoken: "Tokens: \(money.tokens)"
            )
            .uiTestID("uitest.money.tokens")
        }
    }

    private func cityBankRow(_ money: MoneyData) -> some View {
        let formatted = TornFormatter.formatMoney(money.cityBankAmount)
        return CityBankRow(
            formattedAmount: formatted,
            timeLeft: money.cityBankTimeLeft,
            maturesAt: appState.cityBankMaturesAt(),
            serverClock: appState.player.serverClock
        )
    }
}

/// Leaf view for the City Bank row so formatted currency stays outside the timeline closure
/// and countdown ticks follow `CountdownSchedule` (zero ticks when nil/ready, hourly at >=24h,
/// 1 Hz below 24h, plus local midnight/timezone refresh for `NextUpSection.when`).
private struct CityBankRow: View {
    let formattedAmount: String
    let timeLeft: Int?
    let maturesAt: Int?
    let serverClock: ServerClock

    @State private var timeZoneRevision = 0

    var body: some View {
        let _ = timeZoneRevision
        if let timeLeft, timeLeft > 0, let maturesAt {
            TimelineView(
                CountdownSchedule(
                    targetTimestamp: maturesAt,
                    serverClock: serverClock,
                    precision: .coarseThenPerSecond,
                    includeLocalMidnight: true
                )
            ) { context in
                let status = Self.status(
                    timeLeft: timeLeft,
                    maturesAt: maturesAt,
                    serverClock: serverClock,
                    at: context.date
                )
                rowContent(status: status)
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
                timeZoneRevision &+= 1
            }
        } else {
            let status: (detail: String?, tone: Board.Tone?) = timeLeft == 0
                ? ("Ready to collect", .ready)
                : (nil, nil)
            rowContent(status: status)
        }
    }

    private func rowContent(status: (detail: String?, tone: Board.Tone?)) -> some View {
        MoneyLine(
            label: "City Bank",
            value: formattedAmount,
            spoken: status.detail.map { "City Bank: \(formattedAmount), \($0)" } ?? "City Bank: \(formattedAmount)",
            detail: status.detail,
            detailTone: status.tone
        )
        .transaction { $0.animation = nil }
        .uiTestID("uitest.money.cityBank")
    }

    @MainActor
    private static func status(
        timeLeft: Int?,
        maturesAt: Int?,
        serverClock: ServerClock,
        at now: Date
    ) -> (detail: String?, tone: Board.Tone?) {
        guard let timeLeft else {
            return (nil, nil)
        }
        if timeLeft == 0 {
            return ("Ready to collect", .ready)
        }
        guard let maturesAt else {
            return (nil, nil)
        }
        let remaining = max(0, maturesAt - serverClock.serverUnix(now))
        guard remaining > 0 else {
            return ("Ready to collect", .ready)
        }
        let duration = remaining < CountdownSchedule.coarseThresholdSeconds
            ? TornFormatter.clock(remaining)
            : TornFormatter.coarseDuration(remaining)
        let when = NextUpSection.when(serverClock.localDate(forServerTimestamp: maturesAt), from: now)
        return ("Matures in \(duration) · \(when)", .counting)
    }
}

/// A `ValueRow` whose spoken label is fixed by the caller: VoiceOver and the UI tests read
/// "On Hand: $1,000,000" while the screen shows "On hand".
private struct MoneyLine: View {
    let label: String
    let value: String
    let spoken: String
    var detail: String? = nil
    var detailTone: Board.Tone? = nil
    var labelTone: Board.Tone? = nil
    var valueTone: Board.Tone? = nil

    var body: some View {
        BoardRow {
            HStack(alignment: .firstTextBaseline, spacing: Board.Space.m) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(label)
                        .font(.boardBody)
                        .foregroundStyle(labelTone?.ink ?? Board.ink)
                    if let detail {
                        Text(detail)
                            .font(.boardDetail)
                            .foregroundStyle(detailTone?.ink ?? Board.inkSecondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: Board.Space.s)
                Text(value)
                    .font(.figureValue)
                    .foregroundStyle(valueTone?.ink ?? Board.ink)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }
}
