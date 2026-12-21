import SwiftUI

// MARK: - Attack Row

/// One fight: what happened to whom, which way it went, and how long ago. A hit against
/// the player reads in the alert tone, a win in the ready tone; the words and the symbol
/// say the same thing, so colour is never the only carrier.
struct AttackRow: View {
    let attack: AttackResult
    let userId: Int
    let now: Date
    let isStakedOut: Bool
    let onStakeOut: (() -> Void)?

    var body: some View {
        let result = attack.result.flatMap { $0.isEmpty ? nil : $0 } ?? "Result unavailable"
        let userWasAttacker = attack.wasAttacker(userId: userId)
        let opponentName = attack.opponentName(forUserId: userId)
        let tone = attack.resultTone(forUserId: userId)
        let timeAgo = attack.timeAgo(at: now)
        let direction = userWasAttacker ? "outgoing attack against" : "incoming attack from"
        let timeDescription = timeAgo.isEmpty ? ""
            : timeAgo == "now" ? ", just now"
            : ", \(timeAgo) ago"

        BoardRow {
            HStack(alignment: .center, spacing: Board.Space.s) {
                Button {
                    if let opponentId = attack.opponentId(forUserId: userId) {
                        BrowserManager.shared.open(TornLink.profile(opponentId))
                    }
                } label: {
                    HStack(alignment: .center, spacing: Board.Space.m) {
                        Image(systemName: attack.resultIcon(forUserId: userId))
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(tone.ink)
                            .frame(width: 20)
                            .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 1) {
                            Text(opponentName)
                                .font(.boardStrong)
                                .foregroundStyle(Board.ink)
                                .lineLimit(1)
                            Text("\(result), \(userWasAttacker ? "you attacked" : "attacked you")")
                                .font(.boardDetail)
                                .foregroundStyle(tone.ink)
                                .lineLimit(1)
                        }

                        Spacer(minLength: Board.Space.s)

                        Text(timeAgo)
                            .font(.figure(14, weight: .medium))
                            .foregroundStyle(Board.inkSecondary)
                            .lineLimit(1)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(result), \(direction) \(opponentName)\(timeDescription)")
                .disabled(attack.opponentId(forUserId: userId) == nil)
                .uiTestID("uitest.attack.\(attack.id)")

                if let onStakeOut {
                    IconButton(
                        systemImage: isStakedOut ? "eye.fill" : "eye",
                        label: isStakedOut
                            ? "Already staking out \(opponentName)"
                            : "Stake out \(opponentName)",
                        tone: isStakedOut ? .ready : .idle,
                        action: onStakeOut
                    )
                    .disabled(isStakedOut)
                }
            }
        }
    }
}

extension AttackResult {
    func resultIcon(forUserId userId: Int) -> String {
        let userWasAttacker = wasAttacker(userId: userId)
        switch result {
        case "Attacked": return userWasAttacker ? "checkmark.circle.fill" : "xmark.circle.fill"
        case "Mugged": return userWasAttacker ? "dollarsign.circle.fill" : "xmark.circle.fill"
        case "Hospitalized": return userWasAttacker ? "cross.circle.fill" : "xmark.circle.fill"
        case "Lost": return userWasAttacker ? "xmark.circle.fill" : "shield.checkered"
        case "Stalemate": return "equal.circle.fill"
        case "Escape": return userWasAttacker ? "figure.run" : "shield.checkered"
        case "Assist": return "person.2.fill"
        default: return "questionmark.circle"
        }
    }

    /// Ready for a win, alert for a hit against the player, counting for a draw or a
    /// getaway on your side, idle for everything else.
    func resultTone(forUserId userId: Int) -> Board.Tone {
        let userWasAttacker = wasAttacker(userId: userId)
        switch result {
        case "Attacked", "Mugged", "Hospitalized":
            return userWasAttacker ? .ready : .alert
        case "Lost":
            return userWasAttacker ? .alert : .ready
        case "Stalemate":
            return .counting
        case "Escape":
            return userWasAttacker ? .counting : .ready
        default:
            return .idle
        }
    }
}
