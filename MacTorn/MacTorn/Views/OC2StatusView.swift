import SwiftUI

// MARK: - Organized Crime 2.0 Status (your own current OC)

struct OC2StatusView: View {
    let oc: OrganizedCrime2
    let playerId: Int?
    /// Mac↔Torn skew (issue #46): `readyAt` is server-absolute.
    var serverClock: ServerClock = .synchronized

    private var detail: String? {
        var parts: [String] = []
        if let status = oc.status { parts.append(status) }
        if oc.totalSlots > 0 { parts.append("\(oc.filledSlots)/\(oc.totalSlots) filled") }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    private func spokenStatus(remaining: Int?, detail: String?) -> String {
        let prefix = detail.map { "\(oc.name), \($0)" } ?? oc.name
        if remaining == 0 {
            return "\(prefix), Ready"
        } else if let remaining, remaining > 0 {
            return "\(prefix), \(TornFormatter.spokenDuration(remaining)) remaining"
        } else {
            return "\(prefix), Unavailable"
        }
    }

    var body: some View {
        let rowDetail = detail
        BoardSection("Organized crime", note: oc.difficulty.map { "Level \($0)" } ?? "") {
            // Name + ready countdown. `readyAt` is an absolute server Unix timestamp, so a
            // bounded 1 Hz `CountdownSchedule` ticks until zero and stays idle for static states.
            TimelineView(
                CountdownSchedule(
                    targetTimestamp: oc.readyAt,
                    serverClock: serverClock,
                    precision: .perSecond
                )
            ) { context in
                let now = serverClock.serverUnix(context.date)
                let remaining = NumericSafety.remaining(until: oc.readyAt, now: now)

                Group {
                    if remaining == 0 {
                        CountdownRow(tone: .ready, title: oc.name, detail: rowDetail, value: "Ready")
                    } else if let remaining, remaining > 0 {
                        CountdownRow(tone: .counting, title: oc.name, detail: rowDetail, value: TornFormatter.clock(remaining))
                    } else {
                        CountdownRow(tone: .idle, title: oc.name, detail: rowDetail, value: "Unavailable")
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(spokenStatus(remaining: remaining, detail: rowDetail))
            }

            // Your own progress in your slot, if you hold one.
            if let pid = playerId, let progress = oc.myProgress(playerId: pid) {
                let clamped = min(max(progress, 0), 100)
                BoardRow {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .firstTextBaseline) {
                            Text("Your progress")
                                .font(.boardBody)
                                .foregroundStyle(Board.ink)
                            Spacer()
                            Text("\(Int(clamped))%")
                                .font(.figureValue)
                                .foregroundStyle(Board.ink)
                        }
                        ProgressLine(progress: clamped / 100, color: Board.Tone.counting.fill)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Organized Crime progress")
                .accessibilityValue("\(Int(clamped)) percent")
                .uiTestID("uitest.faction.ocProgress")
            }
        }
    }
}
