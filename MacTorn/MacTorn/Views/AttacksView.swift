import SwiftUI

/// Live NPC loot timers, target stakeouts, recent fights with one-click watch, and battle stats.
struct AttacksView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openMacTornSettings) private var openSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private enum PendingYATAAction: Equatable {
        case importTargets
        case exportTargets
    }

    @State private var showAddTarget = true
    @State private var targetInput = ""
    @State private var targetInputError: String?
    @State private var pendingYATAAction: PendingYATAAction?
    @State private var undo = UndoController<RemovedStakeoutTarget>()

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
        BoardPage(showsBanner: undo.pending != nil) {
            let _ = recordBodyEvaluation()
            TabModuleStateView(
                tab: .attacks,
                hasContent: appState.player.battleStats != nil
                    || appState.player.recentAttacks != nil
                    || !appState.stakeouts.targets.isEmpty
                    || (appState.npcLoot.isEnabled && appState.npcLoot.snapshot != nil),
                onRetry: appState.refreshNow
            )

            if appState.npcLoot.isEnabled {
                npcLootSection
            }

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
        .task(id: appState.npcLoot.isEnabled) {
            guard appState.npcLoot.isEnabled else { return }
            while !Task.isCancelled && appState.npcLoot.isEnabled {
                await appState.npcLoot.refreshIfDue(
                    isConnected: appState.connectivity.isConnected,
                    origin: .foreground
                )
                let waitSeconds = max(
                    Int(NPCLootStore.minimumRefreshCooldown),
                    appState.npcLoot.secondsUntilNextRefresh()
                )
                do {
                    try await Task.sleep(for: .seconds(waitSeconds))
                } catch {
                    break
                }
            }
        }
        .onDisappear {
            undo.reset()
        }
        .alert(
            "Send API key to YATA?",
            isPresented: Binding(
                get: { pendingYATAAction != nil },
                set: { if !$0 { pendingYATAAction = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) {
                pendingYATAAction = nil
            }
            Button("Continue") {
                let action = pendingYATAAction
                pendingYATAAction = nil
                appState.stakeouts.grantYATASyncConsent()
                if let action {
                    runYATAAction(action)
                }
            }
        } message: {
            Text("YATA target sync sends your Torn API key along with your target IDs and notes to yata.yt. It only runs on demand when you trigger it.")
        }
    }

    // MARK: - NPC Loot

    @ViewBuilder
    private var npcLootSection: some View {
        let anchorNow = appState.time.now
        let isConnected = appState.connectivity.isConnected

        BoardSection(title: "NPC Loot", trailing: {
            HStack(spacing: 4) {
                if let snapshot = appState.npcLoot.snapshot {
                    Text(npcLootSectionMeta(for: snapshot))
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                        .lineLimit(1)
                }

                NPCLootFreshnessControl(
                    store: appState.npcLoot,
                    isConnected: isConnected,
                    anchorDate: anchorNow
                )
            }
        }) {
            if let notice = appState.npcLoot.statusNotice {
                BoardNotice(tone: .counting, message: notice)
                    .padding(.vertical, Board.Space.s)
                    .overlay(alignment: .bottom) {
                        if appState.npcLoot.snapshot != nil {
                            Board.hairline.frame(height: 1)
                        }
                    }
            }

            if let snapshot = appState.npcLoot.snapshot {
                NPCLootBoardContent(
                    snapshot: snapshot,
                    serverClock: appState.player.serverClock,
                    anchorDate: anchorNow,
                    onAttack: { npcID in openTorn(TornLink.attack(npcID)) }
                )
            } else if appState.npcLoot.isLoading {
                BoardEmptyState(title: "Loading NPC loot timers")
            } else {
                NPCLootEmptyState(
                    store: appState.npcLoot,
                    isConnected: isConnected,
                    anchorDate: anchorNow
                )
            }
        }
        .uiTestID("uitest.npcLoot.section")
    }

    private func npcLootSectionMeta(for snapshot: NPCLootSnapshot) -> String {
        if appState.isNPCLootBackgroundPollingEligible {
            return "\(snapshot.provider.displayName) · \(appState.alertPreferences.effectiveNPCLootLeadMinutes)m alert"
        }
        return snapshot.provider.displayName
    }

    // MARK: - Stakeouts

    @ViewBuilder
    private var stakeoutsSection: some View {
        BoardSection(title: "Stakeouts", trailing: {
            HStack(spacing: 4) {
                stakeoutCadenceMenu
                stakeoutSyncMenu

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

            stakeoutSyncFeedback

            if let preview = appState.stakeouts.pendingImportPreview {
                StakeoutImportPreviewStrip(
                    preview: preview,
                    onApply: { appState.applyPendingStakeoutImport() },
                    onCancel: { appState.cancelPendingStakeoutImport() }
                )
            } else if let exportPreview = appState.stakeouts.pendingExportPreview {
                StakeoutExportPreviewStrip(
                    preview: exportPreview,
                    isSyncing: appState.stakeouts.isSyncingTargets,
                    onExport: { overwriteConflicts in
                        Task { await appState.applyPendingYATAExport(overwriteConflicts: overwriteConflicts) }
                    },
                    onCancel: { appState.cancelPendingYATAExport() }
                )
            }

            if appState.stakeouts.targets.isEmpty {
                BoardEmptyState(
                    title: "No targets staked out",
                    detail: "Paste a player ID or profile URL above, use Sync to import from Torn or YATA, or click the eye icon on a recent opponent."
                )
            } else {
                stakeoutNotices
                stakeoutRows
            }
        }
    }

    private var stakeoutSyncMenu: some View {
        Menu {
            Button {
                Task { await appState.importTornTargets() }
            } label: {
                Label("Import from Torn", systemImage: "arrow.down.circle")
            }

            Divider()

            Button {
                requestYATAAction(.importTargets)
            } label: {
                Label("Import from YATA…", systemImage: "arrow.down.doc")
            }

            Button {
                requestYATAAction(.exportTargets)
            } label: {
                Label("Export to YATA…", systemImage: "arrow.up.doc")
            }
            .disabled(appState.stakeouts.targets.isEmpty)
        } label: {
            HStack(spacing: 3) {
                if appState.stakeouts.isSyncingTargets {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 10, weight: .medium))
                }
                Text("Sync")
                    .font(.boardDetail.weight(.medium))
            }
            .foregroundStyle(Board.ink)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Board.well, in: RoundedRectangle(cornerRadius: Board.Radius.small))
            .overlay {
                RoundedRectangle(cornerRadius: Board.Radius.small)
                    .strokeBorder(Board.outline, lineWidth: 1)
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(appState.stakeouts.isSyncingTargets || !appState.canTalkToTorn)
        .accessibilityLabel("Sync stakeout targets")
        .uiTestID("uitest.stakeouts.sync")
    }

    @ViewBuilder
    private var stakeoutSyncFeedback: some View {
        if let error = appState.stakeouts.syncErrorMessage {
            BoardNotice(tone: .alert, message: error) {
                Button("Dismiss") {
                    appState.stakeouts.clearSyncFeedback()
                }
                .buttonStyle(.boardInline)
            }
            .padding(.vertical, Board.Space.s)
            .overlay(alignment: .bottom) {
                Board.hairline.frame(height: 1)
            }
        } else if let status = appState.stakeouts.syncStatusMessage {
            BoardNotice(tone: .ready, message: status) {
                Button("Dismiss") {
                    appState.stakeouts.clearSyncFeedback()
                }
                .buttonStyle(.boardInline)
            }
            .padding(.vertical, Board.Space.s)
            .overlay(alignment: .bottom) {
                Board.hairline.frame(height: 1)
            }
        }
    }

    private func requestYATAAction(_ action: PendingYATAAction) {
        if appState.stakeouts.yataSyncConsentGranted {
            runYATAAction(action)
        } else {
            pendingYATAAction = action
        }
    }

    private func runYATAAction(_ action: PendingYATAAction) {
        Task {
            switch action {
            case .importTargets:
                await appState.importYATATargets()
            case .exportTargets:
                await appState.exportYATATargets()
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
                onUpdateNote: { note in
                    appState.stakeouts.updateNote(note, for: target.id)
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
                ) {
                    Button("Account Settings") { openSettings(.account) }
                        .buttonStyle(.boardInline)
                        .accessibilityLabel("Open Account Settings")
                }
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

// MARK: - NPC Loot Refresh Presentation & Rows

/// Pure schedule and copy helpers for the NPC loot refresh button and empty state.
enum NPCLootRefreshPresentation {
    /// Formats a remaining cooldown or backoff duration concisely: `"45s"` under a minute,
    /// rounded-up whole minutes (`"1m"`, `"2m"`, `"30m"`) at or above 60 seconds.
    static func formatWaitDuration(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        if clamped < 60 {
            return "\(clamped)s"
        }
        return "\((clamped + 59) / 60)m"
    }

    /// Bounded explicit `TimelineView` schedule anchored at `now` that wakes on each
    /// displayed wait-duration step (minute marks above 60s, per-second under 60s) and
    /// at the exact `gateDate`. Emits `[now]` (zero future ticks) when no gate is active.
    static func scheduleDates(gateDate: Date?, now: Date) -> [Date] {
        guard let gateDate, gateDate > now else { return [now] }
        let remaining = Int(ceil(gateDate.timeIntervalSince(now)))
        guard remaining > 0 else { return [now] }

        var dates: [Date] = [now]

        if remaining > 60 {
            let highestMinute = min((remaining - 1) / 60, 60)
            if highestMinute >= 1 {
                for minute in stride(from: highestMinute, through: 1, by: -1) {
                    let candidate = gateDate.addingTimeInterval(-TimeInterval(minute * 60))
                    if candidate > now, dates.last != candidate {
                        dates.append(candidate)
                    }
                }
            }
        }

        let highestSecond = min(remaining - 1, 59)
        if highestSecond >= 1 {
            for second in stride(from: highestSecond, through: 1, by: -1) {
                let candidate = gateDate.addingTimeInterval(-TimeInterval(second))
                if candidate > now, dates.last != candidate {
                    dates.append(candidate)
                }
            }
        }

        if dates.last != gateDate {
            dates.append(gateDate)
        }
        return dates
    }

    static func helpText(
        isConnected: Bool,
        remainingSeconds: Int,
        consecutiveFailures: Int
    ) -> String {
        guard isConnected else {
            return "No internet connection"
        }
        if remainingSeconds > 0 {
            let wait = formatWaitDuration(remainingSeconds)
            return consecutiveFailures > 0
                ? "Retry available in \(wait)"
                : "Refresh available in \(wait)"
        }
        return "Refresh NPC loot timers"
    }

    static func emptyStateDetail(
        isConnected: Bool,
        remainingSeconds: Int,
        consecutiveFailures: Int
    ) -> String {
        guard isConnected else {
            return "No internet connection. Reconnect to load Loot Rangers and YATA loot timers."
        }
        if remainingSeconds > 0 {
            let wait = formatWaitDuration(remainingSeconds)
            return consecutiveFailures > 0
                ? "Automatic retry in \(wait). Manual refresh unlocks when the wait ends."
                : "Refresh available in \(wait)."
        }
        return "Refresh to check Loot Rangers and YATA loot timers."
    }
}

private struct NPCLootFreshnessControl: View {
    let store: NPCLootStore
    let isConnected: Bool
    let anchorDate: Date

    var body: some View {
        if store.isLoading {
            ProgressView()
                .controlSize(.mini)
                .frame(width: 28, height: 28)
                .accessibilityLabel("Loading NPC loot timers")
        } else {
            let scheduleDates = NPCLootRefreshPresentation.scheduleDates(
                gateDate: isConnected ? store.refreshGateDate : nil,
                now: anchorDate
            )

            TimelineView(.explicit(scheduleDates)) { context in
                let remaining = store.secondsUntilNextRefresh(at: context.date)
                let canRefresh = isConnected && remaining == 0
                let helpText = NPCLootRefreshPresentation.helpText(
                    isConnected: isConnected,
                    remainingSeconds: remaining,
                    consecutiveFailures: store.consecutiveFailures
                )

                Button {
                    store.refreshManually(isConnected: isConnected)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Board.Tone.idle.ink)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(canRefresh ? 1 : 0.35)
                .disabled(!canRefresh)
                .accessibilityLabel("Refresh NPC loot timers")
                .accessibilityHint(
                    canRefresh ? "Checks Loot Rangers and YATA for updated loot timers" : helpText
                )
                .help(helpText)
            }
            .transaction { $0.animation = nil }
        }
    }
}

private struct NPCLootEmptyState: View {
    let store: NPCLootStore
    let isConnected: Bool
    let anchorDate: Date

    var body: some View {
        let scheduleDates = NPCLootRefreshPresentation.scheduleDates(
            gateDate: isConnected ? store.refreshGateDate : nil,
            now: anchorDate
        )

        TimelineView(.explicit(scheduleDates)) { context in
            let remaining = store.secondsUntilNextRefresh(at: context.date)
            BoardEmptyState(
                title: "NPC loot unavailable",
                detail: NPCLootRefreshPresentation.emptyStateDetail(
                    isConnected: isConnected,
                    remainingSeconds: remaining,
                    consecutiveFailures: store.consecutiveFailures
                )
            )
        }
        .transaction { $0.animation = nil }
    }
}

private struct NPCLootBoardContent: View {
    let snapshot: NPCLootSnapshot
    let serverClock: ServerClock
    let anchorDate: Date
    let onAttack: (Int) -> Void

    var body: some View {
        let scheduleDates = snapshot.boardScheduleDates(
            serverClock: serverClock,
            now: anchorDate
        )

        TimelineView(.explicit(scheduleDates)) { context in
            let nowUnix = serverClock.serverUnix(context.date)
            let sorted = snapshot.sortedNPCs(at: nowUnix)

            VStack(alignment: .leading, spacing: 0) {
                if let schedule = snapshot.lootRangers, schedule.isUpcoming(at: nowUnix) {
                    LootRangersRow(
                        schedule: schedule,
                        orderedNPCs: snapshot.orderedLootRangersNPCs(),
                        serverClock: serverClock,
                        onAttack: onAttack
                    )
                }

                if sorted.isEmpty {
                    BoardEmptyState(
                        title: "No active NPCs",
                        detail: "No lootable NPCs were reported by \(snapshot.provider.displayName)."
                    )
                } else {
                    ForEach(sorted) { npc in
                        NPCLootRow(
                            npc: npc,
                            serverClock: serverClock,
                            onAttack: { onAttack(npc.id) }
                        )
                    }
                }
            }
        }
        .transaction { $0.animation = nil }
    }
}

private struct LootRangersRow: View {
    let schedule: LootRangersSchedule
    let orderedNPCs: [NPCLootEntry]
    let serverClock: ServerClock
    let onAttack: (Int) -> Void

    var body: some View {
        let firstTargetID = orderedNPCs.first?.id ?? schedule.order.first
        let orderSummary = orderedNPCs.map(\.name).joined(separator: " → ")
        let subtitle = orderSummary.isEmpty ? "Scheduled community attack" : "Order: \(orderSummary)"

        BoardRow {
            HStack(alignment: .center, spacing: Board.Space.s) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Loot Rangers Attack")
                        .font(.boardStrong)
                        .foregroundStyle(Board.ink)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: Board.Space.xs)

                TimelineView(
                    CountdownSchedule(
                        targetTimestamp: schedule.attackAt,
                        serverClock: serverClock,
                        precision: .perSecond
                    )
                ) { context in
                    let nowUnix = serverClock.serverUnix(context.date)
                    let remaining = NumericSafety.remaining(until: schedule.attackAt, now: nowUnix) ?? 0
                    Text(remaining > 0 ? TornFormatter.clock(remaining) : "Now")
                        .font(.figure(16, weight: .semibold))
                        .foregroundStyle(remaining > 0 ? Board.Tone.counting.ink : Board.Tone.ready.ink)
                        .lineLimit(1)
                        .accessibilityLabel(
                            remaining > 0
                                ? "Loot Rangers attack in \(TornFormatter.spokenDuration(remaining))"
                                : "Loot Rangers attack starting now"
                        )
                }
                .transaction { $0.animation = nil }

                if let firstTargetID {
                    Button("Attack") {
                        onAttack(firstTargetID)
                    }
                    .buttonStyle(.board)
                    .accessibilityLabel("Attack first Loot Rangers target in Torn")
                }
            }
        }
        .uiTestID("uitest.npcLoot.lootRangers")
    }
}

struct NPCLootRow: View {
    let npc: NPCLootEntry
    let serverClock: ServerClock
    let onAttack: () -> Void

    /// Future local dates (`> now`), sorted ascending, at which this NPC transitions to a new
    /// loot level (hospital exit -> Level I, or Levels II–V).
    static func levelTransitionDates(
        for npc: NPCLootEntry,
        serverClock: ServerClock,
        now: Date
    ) -> [Date] {
        guard npc.hospOut > 0 else { return [] }
        var dates: [Date] = []
        dates.reserveCapacity(5)
        for level in [NPCLootLevel.level1, .level2, .level3, .level4, .level5] {
            let ts = npc.levelTimestamp(level)
            guard ts > 0 else { continue }
            let date = serverClock.localDate(forServerTimestamp: ts)
            if date > now {
                dates.append(date)
            }
        }
        return dates
    }

    /// Full explicit schedule for `NPCLootRow` structural transitions, anchored at `now`.
    static func levelScheduleDates(
        for npc: NPCLootEntry,
        serverClock: ServerClock,
        now: Date
    ) -> [Date] {
        [now] + levelTransitionDates(for: npc, serverClock: serverClock, now: now)
    }

    var body: some View {
        let anchorNow = Date()
        let scheduleDates = Self.levelScheduleDates(
            for: npc,
            serverClock: serverClock,
            now: anchorNow
        )

        TimelineView(.explicit(scheduleDates)) { context in
            rowContent(level: npc.currentLevel(at: serverClock.serverUnix(context.date)))
        }
        .transaction { $0.animation = nil }
    }

    private func rowContent(level: NPCLootLevel) -> some View {
        let isReady = level >= .level4
        let isHospital = level == .hospital

        return BoardRow {
            HStack(alignment: .center, spacing: Board.Space.s) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(npc.name)
                        .font(.boardStrong)
                        .foregroundStyle(Board.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    subtitleLeaf(for: level)
                }

                Spacer(minLength: Board.Space.xs)

                figureLeaf(for: level)

                if !isHospital {
                    Button("Attack", action: onAttack)
                        .buttonStyle(isReady ? .board(.ready, fillsWidth: false) : .board)
                        .accessibilityLabel("Attack \(npc.name) in Torn")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(containerAccessibilityLabel(for: level))
        .uiTestID("uitest.npcLoot.\(npc.id)")
    }

    @ViewBuilder
    private func subtitleLeaf(for level: NPCLootLevel) -> some View {
        switch level {
        case .hospital:
            Text("In hospital")
                .font(.boardDetail)
                .foregroundStyle(Board.inkSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityHidden(true)
        case .level1, .level2, .level3:
            let level4TS = npc.levelTimestamp(.level4)
            TimelineView(
                CountdownSchedule(
                    targetTimestamp: level4TS > 0 ? level4TS : nil,
                    serverClock: serverClock,
                    precision: .perMinute
                )
            ) { context in
                let remainingToIV = npc.remainingSeconds(
                    until: level4TS,
                    at: serverClock.serverUnix(context.date)
                )
                Text("\(level.displayName) · IV in \(TornFormatter.coarseDuration(remainingToIV))")
                    .font(.boardDetail)
                    .foregroundStyle(Board.inkSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .accessibilityHidden(true)
            }
            .transaction { $0.animation = nil }
        case .level4:
            Text("Loot Level IV · Ready")
                .font(.boardDetail)
                .foregroundStyle(Board.Tone.ready.ink)
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityHidden(true)
        case .level5:
            Text("Loot Level V · Max")
                .font(.boardDetail)
                .foregroundStyle(Board.Tone.ready.ink)
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func figureLeaf(for level: NPCLootLevel) -> some View {
        switch level {
        case .hospital:
            TimelineView(
                CountdownSchedule(
                    targetTimestamp: npc.hospOut > 0 ? npc.hospOut : nil,
                    serverClock: serverClock,
                    precision: .perSecond
                )
            ) { context in
                let remaining = npc.remainingSeconds(
                    until: npc.hospOut,
                    at: serverClock.serverUnix(context.date)
                )
                Text(remaining > 0 ? TornFormatter.clock(remaining) : "Out")
                    .font(.figureValue)
                    .foregroundStyle(Board.inkSecondary)
                    .lineLimit(1)
                    .accessibilityLabel(
                        remaining > 0
                            ? "\(npc.name), in hospital, releases in \(TornFormatter.spokenDuration(remaining))"
                            : "\(npc.name), leaving hospital"
                    )
            }
            .transaction { $0.animation = nil }
        case .level1, .level2, .level3:
            let level4TS = npc.levelTimestamp(.level4)
            TimelineView(
                CountdownSchedule(
                    targetTimestamp: level4TS > 0 ? level4TS : nil,
                    serverClock: serverClock,
                    precision: .perSecond
                )
            ) { context in
                let remainingToIV = npc.remainingSeconds(
                    until: level4TS,
                    at: serverClock.serverUnix(context.date)
                )
                Text(TornFormatter.clock(remainingToIV))
                    .font(.figureValue)
                    .foregroundStyle(Board.Tone.counting.ink)
                    .lineLimit(1)
                    .accessibilityLabel(
                        "\(npc.name), \(level.displayName), Loot Level IV in \(TornFormatter.spokenDuration(remainingToIV))"
                    )
            }
            .transaction { $0.animation = nil }
        case .level4:
            let level5TS = npc.levelTimestamp(.level5)
            TimelineView(
                CountdownSchedule(
                    targetTimestamp: level5TS > 0 ? level5TS : nil,
                    serverClock: serverClock,
                    precision: .perSecond
                )
            ) { context in
                let remainingToV = npc.remainingSeconds(
                    until: level5TS,
                    at: serverClock.serverUnix(context.date)
                )
                Text(remainingToV > 0 ? "IV · \(TornFormatter.clock(remainingToV))" : "IV")
                    .font(.figureValue)
                    .foregroundStyle(Board.Tone.ready.ink)
                    .lineLimit(1)
                    .accessibilityLabel(
                        remainingToV > 0
                            ? "\(npc.name), Loot Level IV ready, Level V in \(TornFormatter.spokenDuration(remainingToV))"
                            : "\(npc.name), Loot Level IV ready"
                    )
            }
            .transaction { $0.animation = nil }
        case .level5:
            Text("V")
                .font(.figureValue)
                .foregroundStyle(Board.Tone.ready.ink)
                .lineLimit(1)
                .accessibilityLabel("\(npc.name), Loot Level V maximum")
        }
    }

    private func containerAccessibilityLabel(for level: NPCLootLevel) -> String {
        switch level {
        case .hospital:
            return "\(npc.name), in hospital"
        case .level1, .level2, .level3:
            return "\(npc.name), \(level.displayName)"
        case .level4:
            return "\(npc.name), Loot Level IV ready"
        case .level5:
            return "\(npc.name), Loot Level V maximum"
        }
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

// MARK: - Stakeout Sync Preview Strip

private struct StakeoutImportPreviewStrip: View {
    let preview: StakeoutImportPreview
    let onApply: () -> Void
    let onCancel: () -> Void

    private static let maxPreviewItems = 4

    var body: some View {
        VStack(alignment: .leading, spacing: Board.Space.s) {
            HStack(alignment: .firstTextBaseline, spacing: Board.Space.s) {
                Text("\(preview.source.displayName) Sync Preview")
                    .font(.boardStrong)
                    .foregroundStyle(Board.ink)

                Spacer(minLength: Board.Space.xs)

                Text("\(preview.resultingTotalCount) / \(StakeoutConfig.maxTargets) targets")
                    .font(.boardDetail.monospacedDigit())
                    .foregroundStyle(Board.inkSecondary)
            }

            Text(summaryLine)
                .font(.boardCaption)
                .foregroundStyle(Board.inkSecondary)

            let visibleItems = Array(preview.allChangeItems.prefix(Self.maxPreviewItems))
            if !visibleItems.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(visibleItems) { item in
                        Text(itemLine(for: item))
                            .font(.boardDetail.monospacedDigit())
                            .foregroundStyle(item.change == .added ? Board.ink : Board.inkSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    let remaining = preview.allChangeItems.count - visibleItems.count
                    if remaining > 0 {
                        Text("+\(remaining) more \(remaining == 1 ? "change" : "changes")")
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                    }
                }
            }

            HStack(spacing: Board.Space.s) {
                Spacer(minLength: 0)

                Button("Cancel", action: onCancel)
                    .buttonStyle(.board)
                    .accessibilityLabel("Cancel \(preview.source.displayName) sync preview")

                Button("Apply", action: onApply)
                    .buttonStyle(.boardPrimary)
                    .disabled(!preview.hasChanges)
                    .accessibilityLabel("Apply \(preview.source.displayName) sync changes")
            }
        }
        .padding(.vertical, Board.Space.s)
        .padding(.horizontal, Board.Space.s)
        .background(Board.well, in: RoundedRectangle(cornerRadius: Board.Radius.control))
        .overlay {
            RoundedRectangle(cornerRadius: Board.Radius.control)
                .strokeBorder(Board.outline, lineWidth: 1)
        }
        .padding(.vertical, Board.Space.s)
        .overlay(alignment: .bottom) {
            Board.hairline.frame(height: 1)
        }
        .uiTestID("uitest.stakeouts.syncPreview")
    }

    private var summaryLine: String {
        var parts: [String] = []
        if !preview.added.isEmpty {
            parts.append("+\(preview.added.count) new")
        }
        if !preview.updated.isEmpty {
            let label = preview.updated.count == 1 ? "note update" : "note updates"
            parts.append("\(preview.updated.count) \(label)")
        }
        if preview.skippedCount > 0 {
            parts.append("\(preview.skippedCount) skipped")
        }
        return parts.isEmpty ? "No changes to apply" : parts.joined(separator: " · ")
    }

    private func itemLine(for item: StakeoutImportPreviewItem) -> String {
        switch item.change {
        case .added:
            return "\(item.name) [\(item.id)] — New from \(preview.source.displayName)"
        case .noteUpdated:
            return "\(item.name) [\(item.id)] — Note updated"
        }
    }
}

// MARK: - Stakeout YATA Export Preview Strip

private struct StakeoutExportPreviewStrip: View {
    let preview: StakeoutExportPreview
    let isSyncing: Bool
    let onExport: (Bool) -> Void
    let onCancel: () -> Void

    @State private var overwriteConflicts = false

    private static let maxPreviewItems = 4

    var body: some View {
        VStack(alignment: .leading, spacing: Board.Space.s) {
            HStack(alignment: .firstTextBaseline, spacing: Board.Space.s) {
                Text("YATA Export Preview")
                    .font(.boardStrong)
                    .foregroundStyle(Board.ink)

                Spacer(minLength: Board.Space.xs)

                let exportCount = preview.exportPayloadTargets(overwriteConflicts: overwriteConflicts).count
                Text("\(exportCount) to send")
                    .font(.boardDetail.monospacedDigit())
                    .foregroundStyle(Board.inkSecondary)
            }

            Text(summaryLine)
                .font(.boardCaption)
                .foregroundStyle(Board.inkSecondary)

            let lines = previewLines
            if !lines.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(lines.prefix(Self.maxPreviewItems).enumerated()), id: \.offset) { _, line in
                        Text(line.text)
                            .font(.boardDetail.monospacedDigit())
                            .foregroundStyle(line.isConflict ? Board.Tone.counting.ink : Board.inkSecondary)
                            .lineLimit(2)
                            .truncationMode(.tail)
                    }
                    let remaining = lines.count - min(lines.count, Self.maxPreviewItems)
                    if remaining > 0 {
                        Text("+\(remaining) more \(remaining == 1 ? "change" : "changes")")
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                    }
                }
            }

            if preview.hasConflicts {
                Toggle(isOn: $overwriteConflicts) {
                    Text("Overwrite \(preview.conflicts.count) existing YATA \(preview.conflicts.count == 1 ? "note" : "notes")")
                        .font(.boardDetail)
                        .foregroundStyle(Board.ink)
                }
                .toggleStyle(.checkbox)
                .accessibilityLabel("Overwrite conflicting YATA notes")
            }

            HStack(spacing: Board.Space.s) {
                Spacer(minLength: 0)

                Button("Cancel", action: onCancel)
                    .buttonStyle(.board)
                    .disabled(isSyncing)
                    .accessibilityLabel("Cancel YATA export preview")

                Button(overwriteConflicts && preview.hasConflicts ? "Overwrite & Export" : "Export") {
                    onExport(overwriteConflicts)
                }
                .buttonStyle(.boardPrimary)
                .disabled(isSyncing || (!preview.hasNonConflictChanges && !overwriteConflicts))
                .accessibilityLabel("Confirm YATA export")
            }
        }
        .padding(.vertical, Board.Space.s)
        .padding(.horizontal, Board.Space.s)
        .background(Board.well, in: RoundedRectangle(cornerRadius: Board.Radius.control))
        .overlay {
            RoundedRectangle(cornerRadius: Board.Radius.control)
                .strokeBorder(Board.outline, lineWidth: 1)
        }
        .padding(.vertical, Board.Space.s)
        .overlay(alignment: .bottom) {
            Board.hairline.frame(height: 1)
        }
        .onChange(of: preview) { _, _ in
            overwriteConflicts = false
        }
        .uiTestID("uitest.stakeouts.exportPreview")
    }

    private var summaryLine: String {
        var parts: [String] = []
        if !preview.newTargets.isEmpty {
            parts.append("+\(preview.newTargets.count) new")
        }
        if !preview.noteAdditions.isEmpty {
            let label = preview.noteAdditions.count == 1 ? "note added" : "notes added"
            parts.append("\(preview.noteAdditions.count) \(label)")
        }
        if !preview.conflicts.isEmpty {
            let label = preview.conflicts.count == 1 ? "note conflict" : "note conflicts"
            parts.append("\(preview.conflicts.count) \(label)")
        }
        return parts.isEmpty ? "No changes to export" : parts.joined(separator: " · ")
    }

    private var previewLines: [(text: String, isConflict: Bool)] {
        var items: [(text: String, isConflict: Bool)] = []
        for conflict in preview.conflicts {
            items.append((
                "\(conflict.name) [\(conflict.id)] — Conflict (YATA: \"\(conflict.remoteNote)\")",
                true
            ))
        }
        for item in preview.newTargets {
            items.append(("\(item.name) [\(item.id)] — New in YATA", false))
        }
        for item in preview.noteAdditions {
            items.append(("\(item.name) [\(item.id)] — Add note to YATA", false))
        }
        return items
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
    let onUpdateNote: (String?) -> Void
    let onRemove: () -> Void

    @State private var isEditingNote = false
    @State private var noteDraft = ""

    var body: some View {
        let tone = target.statusTone
        let attackStyle: BoardButtonStyle = target.status.isOkay ? .board(.ready, fillsWidth: false) : .board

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

                PlayerStatusBadge(
                    status: target.status,
                    tone: tone,
                    serverClock: serverClock,
                    textColor: tone.ink,
                    expiredLabel: isPaused ? "Stale" : "Refreshing",
                    emptyFallback: target.statusEmptyFallback
                )

                noteSection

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

    @ViewBuilder
    private var noteSection: some View {
        if isEditingNote {
            HStack(spacing: 6) {
                TextField("Target note", text: $noteDraft)
                    .textFieldStyle(.board)
                    .accessibilityLabel("Edit note for \(target.name)")
                    .onSubmit {
                        saveNote()
                    }
                    .onExitCommand {
                        isEditingNote = false
                    }

                Button("Save") {
                    saveNote()
                }
                .buttonStyle(.board)
                .accessibilityLabel("Save note for \(target.name)")

                IconButton(systemImage: "xmark", label: "Cancel editing note for \(target.name)") {
                    isEditingNote = false
                }
            }
            .padding(.top, 2)
        } else if let note = target.note {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(note)
                    .font(.boardCaption)
                    .foregroundStyle(Board.inkSecondary)
                    .lineLimit(2)
                    .truncationMode(.tail)

                Button {
                    noteDraft = note
                    isEditingNote = true
                } label: {
                    Image(systemName: "pencil")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Board.inkSecondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edit note for \(target.name)")
                .help("Edit note")
            }
        } else {
            Button {
                noteDraft = ""
                isEditingNote = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "pencil")
                        .font(.system(size: 10, weight: .medium))
                    Text("Add note")
                        .font(.boardDetail)
                }
                .foregroundStyle(Board.inkSecondary.opacity(0.75))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Add note for \(target.name)")
        }
    }

    private func saveNote() {
        onUpdateNote(noteDraft)
        isEditingNote = false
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
        if error != nil || status.state == "Fallen" || status.state == "Federal" {
            return .alert
        }
        if status.isOkay {
            return .ready
        }
        if status.isConfined || status.isAwayFromTorn {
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
