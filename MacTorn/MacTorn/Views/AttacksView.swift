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
