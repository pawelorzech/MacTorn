import SwiftUI

/// Leaf status badge for a Torn player (`EnemyFactionMember`, `StakeoutTarget`).
/// Only confined players with a positive `statusUntil` install a bounded 1 Hz
/// `CountdownSchedule`, keeping all other rows idle.
struct PlayerStatusCountdownBadge<Subject: PlayerStatusRepresentable>: View {
    let subject: Subject
    let tone: Board.Tone
    let foregroundColor: Color
    let serverClock: ServerClock
    let statusText: (Date) -> String

    private var countdownTarget: Int? {
        guard subject.isConfined, let until = subject.statusUntil, until > 0 else {
            return nil
        }
        return until
    }

    var body: some View {
        if let until = countdownTarget {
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
        let remaining = subject.releaseTimeRemaining(at: serverNow)
        return HStack(spacing: 4) {
            StateDot(tone: tone)
            if subject.isConfined, remaining > 0 {
                HStack(spacing: 3) {
                    Text("\(subject.isInHospital ? "Hospital" : "Jail") ·")
                        .font(.boardDetail)
                    Text(TornFormatter.clock(remaining))
                        .font(.figure(12, weight: .medium))
                }
                .foregroundStyle(foregroundColor)
                .lineLimit(1)
            } else {
                Text(statusText(serverNow))
                    .font(.boardDetail)
                    .foregroundStyle(foregroundColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenStatus(remaining: remaining, at: serverNow))
    }

    private func spokenStatus(remaining: Int, at serverNow: Date) -> String {
        if subject.isConfined, remaining > 0 {
            let place = subject.isInHospital ? "Hospital" : "Jail"
            return "\(place), \(TornFormatter.spokenDuration(remaining)) remaining"
        }
        return statusText(serverNow)
    }
}
