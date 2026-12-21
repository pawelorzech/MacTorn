import SwiftUI

// MARK: - Ranked War Enemy Roster

struct EnemyRosterSection: View {
    let opponent: RankedWarFaction
    let appState: AppState

    @State private var stakeoutNotice: String?

    private var isExpanded: Bool { appState.faction.isEnemyRosterExpanded }
    private var selectedFilter: EnemyRosterFilter { appState.faction.enemyRosterFilter }
    private var selectedSort: EnemyRosterSort { appState.faction.enemyRosterSort }
    private var pollCadence: EnemyRosterPollCadence { appState.faction.enemyRosterPollCadence }

    private var members: [EnemyFactionMember] {
        appState.faction.enemyFactionId == opponent.id ? appState.faction.enemyMembers : []
    }

    private var updatedAt: Date? {
        appState.faction.enemyFactionId == opponent.id ? appState.faction.enemyMembersUpdatedAt : nil
    }

    private var isRefreshing: Bool {
        appState.faction.isLoadingEnemyMembers || (pollCadence != .off && appState.canTalkToTorn)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Board.hairline.frame(height: 1)

            headerRow
                .padding(.top, Board.Space.s)
                .padding(.bottom, isExpanded ? Board.Space.s : 4)

            if isExpanded {
                VStack(alignment: .leading, spacing: Board.Space.xs) {
                    filterChipsRow

                    HStack(alignment: .center, spacing: Board.Space.xs) {
                        if let updatedAt {
                            freshnessLabel(updatedAt: updatedAt)
                        }
                        Spacer(minLength: Board.Space.xs)
                        sortMenu
                    }
                }
                .padding(.bottom, Board.Space.s)

                if let stakeoutNotice {
                    BoardNotice(tone: .alert, message: stakeoutNotice)
                        .padding(.bottom, Board.Space.s)
                        .uiTestID("uitest.faction.enemyRoster.stakeoutNotice")
                }

                if let error = appState.faction.enemyMembersError {
                    BoardNotice(tone: .alert, message: error) {
                        Button("Retry") {
                            stakeoutNotice = nil
                            appState.refreshEnemyRoster(opponentFactionId: opponent.id)
                        }
                        .buttonStyle(.boardInline)
                        .disabled(appState.faction.isLoadingEnemyMembers || !appState.canTalkToTorn)
                        .uiTestID("uitest.faction.enemyRoster.retry")
                    }
                    .padding(.bottom, Board.Space.s)
                    .uiTestID("uitest.faction.enemyRoster.error")
                }

                if !members.isEmpty || appState.faction.isLoadingEnemyMembers || appState.faction.enemyMembersError == nil {
                    Board.hairline.frame(height: 1)

                    rosterBody
                }
            }
        }
        .onAppear {
            if isExpanded {
                if members.isEmpty && !appState.faction.isLoadingEnemyMembers && appState.faction.enemyMembersError == nil {
                    appState.refreshEnemyRoster(opponentFactionId: opponent.id)
                }
                appState.startEnemyRosterPolling(opponentFactionId: opponent.id, cadence: pollCadence)
            }
        }
        .onChange(of: isExpanded) { _, expanded in
            if expanded {
                if members.isEmpty {
                    appState.refreshEnemyRoster(opponentFactionId: opponent.id)
                }
                appState.startEnemyRosterPolling(opponentFactionId: opponent.id, cadence: pollCadence)
            } else {
                appState.stopEnemyRosterPolling()
            }
        }
        .onChange(of: pollCadence) { _, cadence in
            if isExpanded {
                appState.startEnemyRosterPolling(opponentFactionId: opponent.id, cadence: cadence)
            } else {
                appState.stopEnemyRosterPolling()
            }
        }
        .onChange(of: opponent.id) { _, newOpponentId in
            stakeoutNotice = nil
            if isExpanded {
                appState.refreshEnemyRoster(opponentFactionId: newOpponentId)
                appState.startEnemyRosterPolling(opponentFactionId: newOpponentId, cadence: pollCadence)
            } else {
                appState.stopEnemyRosterPolling()
            }
        }
        .onDisappear {
            appState.stopEnemyRosterPolling()
        }
    }

    private func freshnessLabel(updatedAt: Date) -> some View {
        TimelineView(.periodic(from: updatedAt, by: 15)) { context in
            Text("Updated " + TornFormatter.relativeDate(updatedAt, relativeTo: context.date, abbreviated: true))
                .font(.boardDetail)
                .foregroundStyle(Board.inkSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .uiTestID("uitest.faction.enemyRoster.updatedAt")
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: Board.Space.xs) {
            Button {
                appState.faction.isEnemyRosterExpanded.toggle()
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Board.inkSecondary)
                        .frame(width: 10)
                    Text("Enemy roster")
                        .font(.boardSection)
                        .foregroundStyle(Board.ink)
                    if !members.isEmpty {
                        Text("\(members.count) \(members.count == 1 ? "member" : "members")")
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                members.isEmpty
                    ? "Enemy roster for \(opponent.name)"
                    : "Enemy roster for \(opponent.name), \(members.count) \(members.count == 1 ? "member" : "members")"
            )
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .uiTestID("uitest.faction.enemyRoster.toggle")

            Spacer(minLength: Board.Space.xs)

            if isExpanded {
                HStack(spacing: 2) {
                    cadenceMenu

                    IconButton(
                        systemImage: "arrow.clockwise",
                        label: "Refresh enemy roster"
                    ) {
                        stakeoutNotice = nil
                        appState.refreshEnemyRoster(opponentFactionId: opponent.id)
                    }
                    .disabled(appState.faction.isLoadingEnemyMembers || !appState.canTalkToTorn)
                    .uiTestID("uitest.faction.enemyRoster.refresh")
                }
            }
        }
    }

    private var cadenceMenu: some View {
        Menu {
            ForEach(EnemyRosterPollCadence.allCases) { cadence in
                Button {
                    appState.faction.enemyRosterPollCadence = cadence
                } label: {
                    if pollCadence == cadence {
                        Label(cadence.label, systemImage: "checkmark")
                    } else {
                        Text(cadence.label)
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text(pollCadence.label)
                    .font(.boardDetail.weight(.medium))
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(pollCadence == .off ? Board.inkSecondary : Board.ink)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Board.surface, in: RoundedRectangle(cornerRadius: Board.Radius.small))
            .overlay {
                RoundedRectangle(cornerRadius: Board.Radius.small)
                    .strokeBorder(Board.outline, lineWidth: 1)
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Enemy roster polling cadence: \(pollCadence.label)")
    }

    private var filterChipsRow: some View {
        let counts = EnemyRosterFilterCounts(members: members)
        return HStack(spacing: 4) {
            ForEach(EnemyRosterFilter.allCases) { filter in
                let count = counts.count(for: filter)
                let isSelected = selectedFilter == filter

                Button {
                    appState.faction.enemyRosterFilter = filter
                } label: {
                    Text("\(filter.label) \(count)")
                        .font(.boardDetail.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Board.onAccent : Board.ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(isSelected ? Board.accent : Board.well, in: RoundedRectangle(cornerRadius: Board.Radius.control))
                        .overlay {
                            RoundedRectangle(cornerRadius: Board.Radius.control)
                                .strokeBorder(isSelected ? Board.accent : Board.hairline, lineWidth: 1)
                        }
                        .contentShape(RoundedRectangle(cornerRadius: Board.Radius.control))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(filter.accessibilityTitle), \(count) \(count == 1 ? "member" : "members")")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .uiTestID("uitest.faction.enemyRoster.filter.\(filter.rawValue)")
            }
            Spacer(minLength: 0)
        }
    }

    private var sortMenu: some View {
        Menu {
            ForEach(EnemyRosterSort.allCases) { sort in
                Button {
                    appState.faction.enemyRosterSort = sort
                } label: {
                    if selectedSort == sort {
                        Label(sort.label, systemImage: "checkmark")
                    } else {
                        Text(sort.label)
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text(selectedSort.label)
                    .font(.boardDetail.weight(.medium))
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(Board.inkSecondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Sort enemy roster: \(selectedSort.label)")
    }

    @ViewBuilder
    private var rosterBody: some View {
        if members.isEmpty && appState.faction.isLoadingEnemyMembers {
            HStack(spacing: Board.Space.s) {
                ProgressView()
                    .controlSize(.small)
                Text("Loading \(opponent.name) roster…")
                    .font(.boardCaption)
                    .foregroundStyle(Board.inkSecondary)
            }
            .padding(.vertical, Board.Space.m)
        } else if members.isEmpty && appState.faction.enemyMembersError == nil {
            BoardEmptyState(
                title: "No opposing members loaded",
                detail: "Tap refresh to load \(opponent.name)'s roster."
            )
        } else if !members.isEmpty {
            let serverClock = appState.player.serverClock
            let anchorNow = appState.time.now
            let expiryDates = EnemyRosterSort.expiryDates(
                for: members,
                sort: selectedSort,
                serverClock: serverClock,
                now: anchorNow
            )
            if expiryDates.isEmpty {
                rosterRows(at: serverClock.serverNow(anchorNow))
            } else {
                TimelineView(.explicit([anchorNow] + expiryDates)) { context in
                    let serverNow = serverClock.serverNow(context.date)
                    rosterRows(at: serverNow)
                }
            }
        }
    }

    @ViewBuilder
    private func rosterRows(at now: Date) -> some View {
        let visible = EnemyRosterSort.filteredAndSorted(
            members,
            filter: selectedFilter,
            sort: selectedSort,
            at: now
        )
        if visible.isEmpty {
            BoardEmptyState(
                title: "No \(selectedFilter.accessibilityTitle.lowercased()) enemies",
                detail: "Try another status filter or refresh the roster."
            )
        } else {
            let watchedIDs = appState.stakeouts.watchedPlayerIDs
            let serverClock = appState.player.serverClock
            ForEach(visible) { member in
                EnemyMemberRow(
                    member: member,
                    serverClock: serverClock,
                    isRefreshing: isRefreshing,
                    isStakedOut: watchedIDs.contains(member.id),
                    onProfile: { openTorn(TornLink.profile(member.id)) },
                    onAttack: { openTorn(TornLink.attack(member.id)) },
                    onStakeOut: { stakeOutEnemy(member) }
                )
            }
        }
    }

    private func stakeOutEnemy(_ member: EnemyFactionMember) {
        switch appState.addStakeout(playerID: member.id, name: member.name) {
        case .added:
            stakeoutNotice = nil
        case .limitReached(let max):
            stakeoutNotice = "Stakeout list is full (maximum \(max) players)."
        case .duplicate, .invalidInput:
            break
        }
    }
}

struct EnemyMemberRow: View {
    let member: EnemyFactionMember
    let serverClock: ServerClock
    let isRefreshing: Bool
    let isStakedOut: Bool
    let onProfile: () -> Void
    let onAttack: () -> Void
    let onStakeOut: () -> Void

    var body: some View {
        let tone = member.statusTone
        let attackStyle: BoardButtonStyle = member.isOkay ? .board(.ready, fillsWidth: false) : .board

        BoardRow {
            HStack(alignment: .center, spacing: Board.Space.s) {
                VStack(alignment: .leading, spacing: 3) {
                    Button(action: onProfile) {
                        Text(verbatim: "\(member.name) · Lv \(member.level)")
                            .font(.boardStrong)
                            .foregroundStyle(Board.ink)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open \(member.name) profile in Torn")

                    PlayerStatusCountdownBadge(
                        subject: member,
                        tone: tone,
                        foregroundColor: Board.inkSecondary,
                        serverClock: serverClock,
                        statusText: { member.statusText(at: $0, isRefreshing: isRefreshing) }
                    )
                }

                Spacer(minLength: Board.Space.xs)

                HStack(spacing: 2) {
                    Button("Attack", action: onAttack)
                        .buttonStyle(attackStyle)
                        .accessibilityLabel("Attack \(member.name) in Torn")

                    IconButton(
                        systemImage: isStakedOut ? "eye.fill" : "eye",
                        label: isStakedOut
                            ? "Already staking out \(member.name)"
                            : "Stake out \(member.name)",
                        tone: isStakedOut ? .ready : .idle,
                        action: onStakeOut
                    )
                    .disabled(isStakedOut)
                }
            }
        }
        .transaction { $0.animation = nil }
        .uiTestID("uitest.faction.enemy.\(member.id)")
    }
}

extension EnemyFactionMember {
    var statusTone: Board.Tone {
        if statusState == "Fallen" || statusState == "Federal" {
            return .alert
        }
        if isOkay {
            return .ready
        }
        if isConfined {
            return .counting
        }
        return .idle
    }
}
