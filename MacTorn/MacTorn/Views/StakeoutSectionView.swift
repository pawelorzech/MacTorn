import SwiftUI

struct RemovedStakeoutTarget {
    let target: StakeoutTarget
    let index: Int

    var message: String {
        "\(target.name) removed"
    }

    var scheduleAnnouncement: String {
        "\(message). Undo available."
    }

    var restoreAnnouncement: String {
        "\(target.name) restored."
    }
}

// MARK: - Stakeout Row

struct StakeoutRow: View {
    let target: StakeoutTarget
    let serverClock: ServerClock
    let alertsActive: Bool
    let isPaused: Bool
    let onAttack: () -> Void
    let onProfile: () -> Void
    let onToggleTrigger: (StakeoutTrigger) -> Void
    let onRemove: () -> Void

    var body: some View {
        let tone = target.statusTone
        let attackStyle: BoardButtonStyle = target.isOkay ? .board(.ready, fillsWidth: false) : .board

        BoardRow {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .center, spacing: Board.Space.s) {
                    Button(action: onProfile) {
                        Text(target.displayName)
                            .font(.boardStrong)
                            .foregroundStyle(Board.ink)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open \(target.displayName) profile in Torn")

                    Spacer(minLength: Board.Space.xs)

                    HStack(spacing: 2) {
                        Button("Attack", action: onAttack)
                            .buttonStyle(attackStyle)
                            .accessibilityLabel("Attack \(target.name) in Torn")

                        IconButton(
                            systemImage: "xmark",
                            label: "Remove \(target.name) from stakeouts",
                            action: onRemove
                        )
                    }
                }

                PlayerStatusCountdownBadge(
                    subject: target,
                    tone: tone,
                    foregroundColor: tone.ink,
                    serverClock: serverClock,
                    statusText: { target.statusText(at: $0, isPaused: isPaused) }
                )

                HStack(alignment: .center, spacing: Board.Space.s) {
                    triggerToggles

                    Spacer(minLength: Board.Space.xs)

                    if let checked = target.lastChecked {
                        Text("Checked " + TornFormatter.relativeDate(checked, abbreviated: true))
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                if let error = target.error {
                    BoardNotice(tone: .alert, message: error)
                        .padding(.vertical, 2)
                }
            }
        }
        .transaction { $0.animation = nil }
        .uiTestID("uitest.stakeout.\(target.id)")
    }

    private var triggerToggles: some View {
        HStack(spacing: 2) {
            triggerButton(
                trigger: .okay,
                systemImage: target.alertOnOkay ? "checkmark.circle.fill" : "checkmark.circle",
                title: "Okay alert",
                activeTone: .ready
            )
            triggerButton(
                trigger: .landed,
                systemImage: "airplane.arrival",
                title: "Landed alert",
                activeTone: .counting
            )
            triggerButton(
                trigger: .online,
                systemImage: target.alertOnOnline ? "bolt.fill" : "bolt",
                title: "Online alert",
                activeTone: .ready
            )
        }
    }

    private func triggerButton(
        trigger: StakeoutTrigger,
        systemImage: String,
        title: String,
        activeTone: Board.Tone
    ) -> some View {
        let isOn = target.isAlertEnabled(trigger)
        let foreground = isOn
            ? (alertsActive ? activeTone.ink : Board.Tone.idle.ink)
            : Board.inkSecondary.opacity(0.45)
        let accessibilityValue = isOn ? (alertsActive ? "On" : "On, alerts muted") : "Off"
        let tooltip = isOn ? (alertsActive ? "\(title): On" : "\(title): On (alerts muted)") : "\(title): Off"

        return Button {
            onToggleTrigger(trigger)
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(foreground)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title) for \(target.name)")
        .accessibilityValue(accessibilityValue)
        .accessibilityAddTraits(isOn ? [.isToggle, .isSelected] : .isToggle)
        .help(tooltip)
    }
}

extension StakeoutTarget {
    var statusTone: Board.Tone {
        if error != nil || statusState == "Fallen" || statusState == "Federal" {
            return .alert
        }
        if isOkay {
            return .ready
        }
        if isConfined || isAwayFromTorn {
            return .counting
        }
        return .idle
    }
}
