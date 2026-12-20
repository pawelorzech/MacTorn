import SwiftUI

/// Live target stakeouts, recent fights with one-click watch, and battle stats.
struct AttacksView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showAddTarget = true
    @State private var targetInput = ""
    @State private var targetInputError: String?
    @State private var undo = UndoController<RemovedStakeoutTarget>()

    var body: some View {
        BoardPage(showsBanner: undo.pending != nil) {
            ModuleStateView(
                state: appState.presentationState(
                    for: .attacks,
                    hasContent: appState.player.battleStats != nil
                        || appState.player.recentAttacks != nil
                        || !appState.stakeouts.targets.isEmpty
                ),
                onRetry: appState.refreshNow
            )

            stakeoutsSection

            recentAttacksSection
            battleStatsSection

            BoardSection("Open in Torn") {
                TornLinks(links: [
                    TornLinks.Link(title: "Hospital", url: TornLink.hospital),
                    TornLinks.Link(title: "Bounties", url: TornLink.bounties),
                ], columns: 2)
                .padding(.top, Board.Space.s)
            }
        } banner: {
            PendingUndoBanner(controller: undo, message: \.message) {
                undoRemoval()
            }
        }
        .onDisappear {
            undo.reset()
        }
    }

    // MARK: - Stakeouts

    @ViewBuilder
    private var stakeoutsSection: some View {
        BoardSection(title: "Stakeouts", trailing: {
            HStack(spacing: 2) {
                stakeoutCadenceMenu

                IconButton(systemImage: "arrow.clockwise", label: "Refresh stakeouts") {
                    appState.refreshStakeouts()
                }
                .disabled(appState.stakeouts.targets.isEmpty)

                IconButton(
                    systemImage: showAddTarget ? "minus" : "plus",
                    label: showAddTarget ? "Close add target form" : "Add stakeout target"
                ) {
                    withAnimation(reduceMotion ? nil : .default) {
                        showAddTarget.toggle()
                    }
                }
            }
        }) {
            if showAddTarget {
                addTargetPanel
            }

            if appState.stakeouts.targets.isEmpty {
                BoardEmptyState(
                    title: "No targets staked out",
                    detail: "Paste a player ID or profile URL above, or click the eye icon on a recent opponent."
                )
            } else {
                stakeoutNotices
                stakeoutRows
            }
        }
    }

    private var stakeoutCadenceMenu: some View {
        let config = appState.stakeouts.config
        let label = config.isPaused ? "Paused" : "\(Self.intervalLabel(config.pollingIntervalSeconds)) poll"

        return Menu {
            Button(config.isPaused ? "Resume polling" : "Pause polling") {
                appState.stakeouts.setPaused(!config.isPaused)
            }
            Divider()
            ForEach(StakeoutConfig.pollingIntervals, id: \.self) { seconds in
                Button {
                    appState.stakeouts.setPollingInterval(seconds)
                    if appState.stakeouts.config.isPaused {
                        appState.stakeouts.setPaused(false)
                    }
                } label: {
                    let text = "\(Self.intervalLabel(seconds)) poll"
                    if !config.isPaused && config.pollingIntervalSeconds == seconds {
                        Label(text, systemImage: "checkmark")
                    } else {
                        Text(text)
                    }
                }
            }
        } label: {
            Text(label)
                .font(.boardDetail)
                .foregroundStyle(config.isPaused ? Board.Tone.counting.ink : Board.inkSecondary)
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Stakeout polling cadence: \(label)")
    }

    private var addTargetPanel: some View {
        VStack(alignment: .leading, spacing: Board.Space.s) {
            HStack(spacing: 6) {
                TextField("Player ID or profile URL", text: $targetInput)
                    .accessibilityLabel("Player ID or profile URL")
                    .textFieldStyle(.board)
                    .onChange(of: targetInput) { _, _ in
                        targetInputError = nil
                    }
                    .onSubmit {
                        addTarget()
                    }
                    .uiTestID("uitest.stakeouts.input")

                Button("Add") {
                    addTarget()
                }
                .buttonStyle(.boardPrimary)
                .disabled(targetInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .uiTestID("uitest.stakeouts.add")
            }

            if let targetInputError {
                BoardNotice(tone: .alert, message: targetInputError)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Stakeout input error: \(targetInputError)")
            }
        }
        .padding(.top, Board.Space.s)
        .padding(.bottom, Board.Space.s)
        .overlay(alignment: .bottom) {
            Board.hairline.frame(height: 1)
        }
    }

    private var stakeoutAlertsActive: Bool {
        appState.alertPreferences.masterEnabled && appState.alertPreferences.stakeoutEnabled
    }

    private var mutedAlertsNoticeMessage: String {
        let prefs = appState.alertPreferences
        if !prefs.masterEnabled && !prefs.stakeoutEnabled {
            return "Notifications and stakeout alerts are muted"
        } else if !prefs.masterEnabled {
            return "All notifications are muted"
        } else {
            return "Stakeout alerts are muted"
        }
    }

    @ViewBuilder
    private var stakeoutNotices: some View {
        let showPaused = appState.stakeouts.config.isPaused
        let showMuted = !stakeoutAlertsActive && appState.stakeouts.targets.contains { $0.hasAnyAlertEnabled }

        if showPaused || showMuted {
            VStack(alignment: .leading, spacing: Board.Space.s) {
                if showPaused {
                    BoardNotice(tone: .counting, message: "Stakeout polling is paused") {
                        Button("Resume") {
                            appState.resumeStakeouts()
                        }
                        .buttonStyle(.boardInline)
                        .accessibilityLabel("Resume stakeout polling")
                    }
                    .accessibilityElement(children: .contain)
                }

                if showMuted {
                    BoardNotice(tone: .counting, message: mutedAlertsNoticeMessage) {
                        Button("Enable") {
                            appState.enableStakeoutAlerts()
                        }
                        .buttonStyle(.boardInline)
                        .accessibilityLabel("Enable stakeout alerts")
                    }
                    .accessibilityElement(children: .contain)
                }
            }
            .padding(.vertical, Board.Space.s)
            .overlay(alignment: .bottom) {
                Board.hairline.frame(height: 1)
            }
        }
    }

    private var stakeoutRows: some View {
        let alertsActive = stakeoutAlertsActive
        let isPaused = appState.stakeouts.config.isPaused
        return ForEach(appState.stakeouts.targets) { target in
            StakeoutRow(
                target: target,
                serverClock: appState.player.serverClock,
                alertsActive: alertsActive,
                isPaused: isPaused,
                onAttack: { openTorn(TornLink.attack(target.id)) },
                onProfile: { openTorn(TornLink.profile(target.id)) },
                onToggleTrigger: { trigger in
                    appState.stakeouts.toggleAlert(trigger, for: target.id)
                },
                onRemove: { removeWithUndo(target) }
            )
        }
    }

    private func addTarget() {
        switch appState.addStakeout(input: targetInput) {
        case .added:
            targetInput = ""
            targetInputError = nil
        case .invalidInput:
            targetInputError = "Enter a positive player ID or Torn profile URL."
        case .duplicate:
            targetInputError = "This player is already being staked out."
        case .limitReached(let max):
            targetInputError = "Stakeout list is full (maximum \(max) players)."
        }
    }

    private func stakeOutOpponent(id: Int, name: String) {
        switch appState.addStakeout(playerID: id, name: name) {
        case .added:
            targetInputError = nil
        case .limitReached(let max):
            showAddTarget = true
            targetInputError = "Stakeout list is full (maximum \(max) players)."
        case .duplicate, .invalidInput:
            break
        }
    }

    private func removeWithUndo(_ target: StakeoutTarget) {
        guard let index = appState.stakeouts.targets.firstIndex(where: { $0.id == target.id }) else {
            return
        }
        let removed = RemovedStakeoutTarget(target: appState.stakeouts.targets[index], index: index)
        undo.schedule(
            removed,
            reduceMotion: reduceMotion,
            announcement: removed.scheduleAnnouncement
        ) {
            appState.stakeouts.remove(playerID: target.id)
        }
    }

    private func undoRemoval() {
        undo.undo(reduceMotion: reduceMotion, announcement: { $0.restoreAnnouncement }) { removed in
            appState.stakeouts.restore(removed.target, at: removed.index)
        }
    }

    // MARK: - Recent attacks

    @ViewBuilder
    private var recentAttacksSection: some View {
        BoardSection("Recent attacks") {
            if let attacks = appState.player.recentAttacks, !attacks.isEmpty,
               let userId = appState.player.data?.playerId {
                ForEach(attacks.prefix(5)) { attack in
                    let opponentId = attack.opponentId(forUserId: userId)
                    let isWatched = opponentId.map { appState.stakeouts.isWatching($0) } ?? false
                    AttackRow(
                        attack: attack,
                        userId: userId,
                        now: appState.serverNow,
                        isStakedOut: isWatched,
                        onStakeOut: opponentId.map { id in
                            { stakeOutOpponent(id: id, name: attack.opponentName(forUserId: userId)) }
                        }
                    )
                }
            } else {
                BoardEmptyState(
                    title: "No recent attacks",
                    detail: "Fights you start or take part in show up here."
                )
            }
        }
    }

    // MARK: - Battle stats

    @ViewBuilder
    private var battleStatsSection: some View {
        BoardSection("Battle stats") {
            if let stats = appState.player.battleStats {
                let total = stats.total.map(formatStat) ?? "Unavailable"
                BoardRow(verticalPadding: Board.Space.m) {
                    HStack(alignment: .firstTextBaseline, spacing: Board.Space.s) {
                        Text("Total")
                            .font(.boardStrong)
                            .foregroundStyle(Board.inkSecondary)
                        Spacer(minLength: Board.Space.s)
                        Text(total)
                            .font(stats.total == nil ? .boardBody : .figureHero)
                            .foregroundStyle(Board.ink)
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Total: \(total)")
                .uiTestID("uitest.battleStats.total")

                statRow("Strength", stats.strength)
                statRow("Defense", stats.defense)
                statRow("Speed", stats.speed)
                statRow("Dexterity", stats.dexterity)
            } else if appState.isLoading {
                BoardEmptyState(title: "Loading stats")
            } else {
                // Battle stats need a key with the right access; a finished
                // refresh without them is a permission answer, not progress.
                BoardEmptyState(
                    title: "No battle stats",
                    detail: "Your API key may not have access. Check its access level in Settings."
                )
            }
        }
    }

    private func statRow(_ label: String, _ value: Int) -> some View {
        ValueRow(label: label, value: formatStat(value))
            .uiTestID("uitest.battleStats.\(label)")
    }

    private func formatStat(_ value: Int) -> String {
        if value >= 1_000_000_000 {
            return String(format: "%.1fB", Double(value) / 1_000_000_000)
        } else if value >= 1_000_000 {
            return String(format: "%.1fM", Double(value) / 1_000_000)
        } else if value >= 1_000 {
            return String(format: "%.1fK", Double(value) / 1_000)
        }
        return "\(value)"
    }

    private static func intervalLabel(_ seconds: Int) -> String {
        seconds < 120 ? "\(seconds)s" : "\(seconds / 60)m"
    }
}

private struct RemovedStakeoutTarget {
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

private struct StakeoutRow: View {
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

                StakeoutStatusBadge(
                    target: target,
                    tone: tone,
                    serverClock: serverClock,
                    isPaused: isPaused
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

/// Leaf status badge for a stakeout target. Only confined targets with a positive
/// `statusUntil` install a bounded 1 Hz `CountdownSchedule`, keeping all other rows idle.
private struct StakeoutStatusBadge: View {
    let target: StakeoutTarget
    let tone: Board.Tone
    let serverClock: ServerClock
    let isPaused: Bool

    private var countdownTarget: Int? {
        guard target.isConfined, let until = target.statusUntil, until > 0 else {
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
        let remaining = target.releaseTimeRemaining(at: serverNow)
        return HStack(spacing: 4) {
            StateDot(tone: tone)
            if target.isConfined, remaining > 0 {
                HStack(spacing: 3) {
                    Text("\(target.isInHospital ? "Hospital" : "Jail") ·")
                        .font(.boardDetail)
                    Text(TornFormatter.clock(remaining))
                        .font(.figure(12, weight: .medium))
                }
                .foregroundStyle(tone.ink)
                .lineLimit(1)
            } else {
                Text(target.statusText(at: serverNow, isPaused: isPaused))
                    .font(.boardDetail)
                    .foregroundStyle(tone.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenStatus(remaining: remaining, at: serverNow))
    }

    private func spokenStatus(remaining: Int, at serverNow: Date) -> String {
        if target.isConfined, remaining > 0 {
            let place = target.isInHospital ? "Hospital" : "Jail"
            return "\(place), \(TornFormatter.spokenDuration(remaining)) remaining"
        }
        return target.statusText(at: serverNow, isPaused: isPaused)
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

// MARK: - Attack Row

/// One fight: what happened to whom, which way it went, and how long ago. A hit against
/// the player reads in the alert tone, a win in the ready tone; the words and the symbol
/// say the same thing, so colour is never the only carrier.
private struct AttackRow: View {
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
