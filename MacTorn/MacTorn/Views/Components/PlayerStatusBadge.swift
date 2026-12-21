import SwiftUI

/// Leaf status badge for another Torn player (Ranked War enemy roster and Stakeouts).
/// Only confined players with a positive `status.until` install a bounded 1 Hz
/// `CountdownSchedule`, keeping all other rows idle.
struct PlayerStatusBadge: View {
    let status: TornPlayerStatus
    let tone: Board.Tone
    let serverClock: ServerClock
    let textColor: Color
    let expiredLabel: String
    let emptyFallback: String

    init(
        status: TornPlayerStatus,
        tone: Board.Tone,
        serverClock: ServerClock,
        textColor: Color = Board.inkSecondary,
        expiredLabel: String,
        emptyFallback: String = "Unavailable"
    ) {
        self.status = status
        self.tone = tone
        self.serverClock = serverClock
        self.textColor = textColor
        self.expiredLabel = expiredLabel
        self.emptyFallback = emptyFallback
    }

    var body: some View {
        if let until = status.countdownTarget {
            TimelineView(
                CountdownSchedule(
                    targetTimestamp: until,
                    serverClock: serverClock,
                    precision: .perSecond
                )
            ) { context in
                badgeContent(at: serverClock.serverNow(context.date))
            }
            .transaction { $0.animation = nil }
        } else {
            badgeContent(at: serverClock.serverNow(Date()))
        }
    }

    private func badgeContent(at serverNow: Date) -> some View {
        let remaining = status.releaseTimeRemaining(at: serverNow)
        return HStack(spacing: 4) {
            StateDot(tone: tone)
            if status.isConfined, remaining > 0 {
                HStack(spacing: 3) {
                    Text("\(status.isInHospital ? "Hospital" : "Jail") ·")
                        .font(.boardDetail)
                    Text(TornFormatter.clock(remaining))
                        .font(.figure(12, weight: .medium))
                }
                .foregroundStyle(textColor)
                .lineLimit(1)
            } else {
                Text(status.statusText(at: serverNow, expiredLabel: expiredLabel, emptyFallback: emptyFallback))
                    .font(.boardDetail)
                    .foregroundStyle(textColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenStatus(remaining: remaining, at: serverNow))
    }

    private func spokenStatus(remaining: Int, at serverNow: Date) -> String {
        if status.isConfined, remaining > 0 {
            let place = status.isInHospital ? "Hospital" : "Jail"
            return "\(place), \(TornFormatter.spokenDuration(remaining)) remaining"
        }
        return status.statusText(at: serverNow, expiredLabel: expiredLabel, emptyFallback: emptyFallback)
    }
}
