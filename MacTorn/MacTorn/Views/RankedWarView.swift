import SwiftUI

// MARK: - Ranked War

struct RankedWarView: View {
    let war: RankedWar
    let myFactionId: Int?
    var appState: AppState? = nil

    var body: some View {
        let mine = myFactionId.flatMap { war.faction(id: $0) }
        let opp = myFactionId.flatMap { war.opponent(of: $0) }

        BoardSection("Ranked war", note: "Target \(TornFormatter.formatNumber(war.target))") {
            if let mine, let opp,
               let lead = NumericSafety.scoreLead(mine: mine.score, opponent: opp.score) {
                let progressValue = min(max(lead, 0), max(0, war.target))
                let progressTotal = max(war.target, 1)
                let tone: Board.Tone = lead >= 0 ? .ready : .alert

                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: Board.Space.s) {
                        Text(verbatim: "\(TornFormatter.formatNumber(mine.score)) to \(TornFormatter.formatNumber(opp.score))")
                            .font(.figureRow)
                            .foregroundStyle(Board.ink)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                        Spacer(minLength: Board.Space.s)
                        Text(lead >= 0 ? "Leading by \(TornFormatter.formatNumber(lead))" : "Behind by \(TornFormatter.formatNumber(-lead))")
                            .font(.boardCaption.weight(.medium))
                            .foregroundStyle(tone.ink)
                            .lineLimit(1)
                    }
                    Text(verbatim: "\(mine.name) against \(opp.name)")
                        .font(.boardCaption)
                        .foregroundStyle(Board.inkSecondary)
                        .lineLimit(2)

                    // War is won when a faction's *lead* reaches `target`.
                    ProgressLine(progress: Double(progressValue) / Double(progressTotal), color: tone.fill)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Ranked War lead progress")
                        .accessibilityValue("\(TornFormatter.formatNumber(progressValue)) of \(TornFormatter.formatNumber(progressTotal))")
                        .uiTestID("uitest.faction.warProgress")
                }
                .padding(.vertical, 8)
            } else {
                BoardNotice(tone: .idle, message: "Lead unavailable")
                    .padding(.vertical, 8)
                ForEach(war.factions) { f in
                    BoardRow {
                        HStack(alignment: .firstTextBaseline) {
                            Text(f.name)
                                .font(.boardBody)
                                .foregroundStyle(Board.ink)
                                .lineLimit(1)
                            Spacer()
                            Text(TornFormatter.formatNumber(f.score))
                                .font(.figureValue)
                                .foregroundStyle(Board.ink)
                        }
                    }
                }
            }

            if let opp, let appState {
                EnemyRosterSection(opponent: opp, appState: appState)
            }
        }
    }
}
