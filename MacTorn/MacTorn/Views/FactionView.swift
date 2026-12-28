import SwiftUI

/// "How is my faction doing": the faction and its chain, then my own organized crime, the
/// active war, what happened lately, and the armoury.
struct FactionView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openMacTornSettings) private var openSettings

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
        BoardPage {
            let _ = recordBodyEvaluation()
            TabModuleStateView(
                tab: .faction,
                hasContent: appState.factionData != nil
                    || appState.player.organizedCrime != nil
                    || appState.player.organizedCrimeUnavailableReason != nil
                    || (appState.isInFaction && appState.player.organizedCrimeAnswered)
                    || !appState.faction.wars.isEmpty
                    || !appState.faction.news.isEmpty,
                onRetry: appState.refreshNow
            )

            factionSection

            // Organized Crime 2.0 (your own current OC)
            if let oc = appState.player.organizedCrime {
                OC2StatusView(
                    oc: oc,
                    playerId: appState.effectivePlayerId,
                    serverClock: appState.player.serverClock,
                    itemName: { appState.itemName(for: $0) }
                )
            } else if let reason = appState.player.organizedCrimeUnavailableReason {
                BoardNotice(tone: .idle, message: "OC 2.0 unavailable", detail: reason)
            } else if appState.isInFaction && appState.player.organizedCrimeAnswered {
                BoardNotice(
                    tone: .idle,
                    message: "No OC joined",
                    detail: "Join an Organized Crime in your faction."
                ) {
                    Button("Open OC") { openTorn(TornLink.factionCrimes) }
                        .buttonStyle(.boardInline)
                        .accessibilityLabel("Open Organized Crimes in Torn")
                }
                .uiTestID("uitest.faction.ocIdle")
            }

            // Active or upcoming ranked war
            if let war = appState.faction.wars.first(where: { $0.isActive }) {
                RankedWarView(
                    war: war,
                    myFactionId: appState.factionData?.factionId,
                    serverClock: appState.player.serverClock,
                    appState: appState
                )
            }

            if !appState.faction.news.isEmpty {
                FactionNewsView(news: appState.faction.news)
            }

            RecruitingPanel()
            WarfarePanel()

            armourySection

            BoardSection("Open in Torn") {
                TornLinks(links: [
                    TornLinks.Link(title: "Faction", url: TornLink.faction),
                    TornLinks.Link(title: "Wars", url: TornLink.factionWars),
                    TornLinks.Link(title: "OC", url: TornLink.factionCrimes),
                ])
                .padding(.top, Board.Space.s)
            }
        }
    }

    // MARK: - Faction

    @ViewBuilder
    private var factionSection: some View {
        if let faction = appState.factionData {
            VStack(alignment: .leading, spacing: Board.Space.m) {
                HStack(alignment: .firstTextBaseline, spacing: Board.Space.m) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(faction.name)
                            .font(.boardTitle)
                            .foregroundStyle(Board.ink)
                            .lineLimit(2)
                        Text(verbatim: "Faction ID \(faction.factionId)")
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                    }
                    Spacer(minLength: Board.Space.s)
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(TornFormatter.formatNumber(faction.respect))
                            .font(.figure(24))
                            .foregroundStyle(Board.ink)
                            .lineLimit(1)
                        Text("Respect")
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                    }
                    .accessibilityElement(children: .combine)
                }

                if let chain = appState.liveChain, faction.chain.current > 0 {
                    VStack(spacing: 0) {
                        Board.ink.frame(height: 1)
                        ChainView(chain: chain, serverClock: appState.player.serverClock)
                    }
                }
            }
        } else if !appState.isLoading {
            // "Loading" only while nothing has ever arrived. Once a refresh has completed,
            // absent faction data is a state, not progress: a player with no faction sat on
            // "Loading" forever. While loading, the module bar above already says so.
            BoardSection("Faction") {
                BoardEmptyState(
                    title: "No faction data",
                    detail: "You may not be in a faction, or your API key has no faction access."
                ) {
                    Button("Account Settings") { openSettings(.account) }
                        .buttonStyle(.boardInline)
                        .accessibilityLabel("Open Account Settings")
                }
            }
        }
    }

    // MARK: - Armoury

    private var armourySection: some View {
        BoardSection("Armoury quick use") {
            HStack(spacing: 6) {
                Button("Xanax") {
                    openTorn(TornLink.page("factions.php?step=your#/tab=armoury&start=0&sub=donate"))
                }
                .buttonStyle(.boardFill)
                Button("Refill") { openTorn(TornLink.factionArmoury) }
                    .buttonStyle(.boardFill)
                Button("SED") { openTorn(TornLink.factionArmoury) }
                    .buttonStyle(.boardFill)
            }
            .padding(.top, Board.Space.s)
        }
        .disabled(appState.factionData == nil)
    }
}

// MARK: - Organized Crime 2.0 Status (your own current OC)

struct OC2StatusView: View {
    let oc: OrganizedCrime2
    let playerId: Int?
    /// Mac↔Torn skew (issue #46): `readyAt` is server-absolute.
    var serverClock: ServerClock = .synchronized
    var itemName: (Int) -> String = { "Item #\($0)" }

    struct TopRowPresentation: Equatable {
        let tone: Board.Tone
        let value: String
    }

    private var missingRequirement: OCItemRequirement? {
        playerId.flatMap { oc.missingItemRequirement(playerId: $0) }
    }

    private var detail: String? {
        var parts: [String] = []
        if let status = oc.status { parts.append(status) }
        if oc.totalSlots > 0 { parts.append("\(oc.filledSlots)/\(oc.totalSlots) filled") }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    func topRowPresentation(remaining: Int?, hasMissingItem: Bool) -> TopRowPresentation {
        if remaining == 0 {
            if hasMissingItem {
                return TopRowPresentation(tone: .alert, value: "Missing item")
            }
            return TopRowPresentation(tone: .ready, value: "Ready")
        } else if let remaining, remaining > 0 {
            return TopRowPresentation(tone: .counting, value: TornFormatter.clock(remaining))
        } else {
            return TopRowPresentation(tone: .idle, value: "Unavailable")
        }
    }

    func spokenStatus(remaining: Int?, detail: String?, hasMissingItem: Bool = false) -> String {
        let prefix = detail.map { "\(oc.name), \($0)" } ?? oc.name
        if remaining == 0 {
            return hasMissingItem ? "\(prefix), Missing item" : "\(prefix), Ready"
        } else if let remaining, remaining > 0 {
            return "\(prefix), \(TornFormatter.spokenDuration(remaining)) remaining"
        } else {
            return "\(prefix), Unavailable"
        }
    }

    var body: some View {
        let rowDetail = detail
        let missing = missingRequirement
        let hasMissingItem = missing != nil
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
                let presentation = topRowPresentation(remaining: remaining, hasMissingItem: hasMissingItem)

                CountdownRow(
                    tone: presentation.tone,
                    title: oc.name,
                    detail: rowDetail,
                    value: presentation.value
                )
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(spokenStatus(remaining: remaining, detail: rowDetail, hasMissingItem: hasMissingItem))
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

            if let pid = playerId,
               let requirement = missing {
                let itemLabel = requirement.displayLabel(itemName: itemName)
                let positionText = oc.mySlot(playerId: pid)?.position.flatMap { $0.isEmpty ? nil : $0 }
                let noticeDetail = positionText.map { "\(itemLabel) required for \($0)" }
                    ?? "\(itemLabel) required for your slot"
                BoardNotice(
                    tone: .alert,
                    message: "Missing OC item",
                    detail: noticeDetail
                ) {
                    if let itemID = requirement.id, itemID > 0 {
                        Button("Buy") { openTorn(TornLink.itemMarket(itemID: itemID)) }
                            .buttonStyle(.boardInline)
                            .accessibilityLabel("Buy \(itemName(itemID)) on the Item Market")
                    }
                }
                .padding(.top, Board.Space.s)
                .uiTestID("uitest.faction.ocMissingItem")
            }
        }
    }
}

// MARK: - Ranked War

struct RankedWarView: View {
    let war: RankedWar
    let myFactionId: Int?
    var serverClock: ServerClock? = nil
    var appState: AppState? = nil

    @State private var timeZoneRevision = 0

    private final class LocalStartFormatterCache: @unchecked Sendable {
        private struct Key: Hashable {
            let locale: Locale
            let timeZone: TimeZone
        }

        private struct Entry {
            let timeFormatter: DateFormatter
            let dayFormatter: DateFormatter
        }

        private let lock = NSLock()
        private let maxEntries: Int
        private var entries: [Key: Entry] = [:]

        init(maxEntries: Int = 16) {
            self.maxEntries = maxEntries
        }

        func formattedStrings(
            from date: Date,
            includeDayLabel: Bool,
            locale: Locale,
            timeZone: TimeZone
        ) -> (time: String, day: String?) {
            let key = Key(locale: locale, timeZone: timeZone)
            return lock.withLock {
                let entry: Entry
                if let cached = entries[key] {
                    entry = cached
                } else {
                    if entries.count >= maxEntries {
                        entries.removeAll(keepingCapacity: true)
                    }
                    let timeFormatter = DateFormatter()
                    timeFormatter.locale = locale
                    timeFormatter.timeZone = timeZone
                    timeFormatter.dateStyle = .none
                    timeFormatter.timeStyle = .short

                    let dayFormatter = DateFormatter()
                    dayFormatter.locale = locale
                    dayFormatter.timeZone = timeZone
                    dayFormatter.setLocalizedDateFormatFromTemplate("EEEMMMd")

                    let created = Entry(timeFormatter: timeFormatter, dayFormatter: dayFormatter)
                    entries[key] = created
                    entry = created
                }

                let time = entry.timeFormatter.string(from: date)
                let day = includeDayLabel ? entry.dayFormatter.string(from: date) : nil
                return (time, day)
            }
        }
    }

    private static let localStartFormatterCache = LocalStartFormatterCache()

    static func formattedLocalStart(
        forServerTimestamp timestamp: Int,
        serverClock: ServerClock = .synchronized,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        let startDate = serverClock.localDate(forServerTimestamp: timestamp)

        let relativeDayLabel: String?
        if calendar.isDate(startDate, inSameDayAs: now) {
            relativeDayLabel = "Today"
        } else if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
                  calendar.isDate(startDate, inSameDayAs: tomorrow) {
            relativeDayLabel = "Tomorrow"
        } else {
            relativeDayLabel = nil
        }

        let formatted = localStartFormatterCache.formattedStrings(
            from: startDate,
            includeDayLabel: relativeDayLabel == nil,
            locale: locale,
            timeZone: calendar.timeZone
        )
        let dayLabel = relativeDayLabel ?? formatted.day ?? ""

        return "Starts \(dayLabel), \(formatted.time) local"
    }

    /// Explicit schedule dates for structural transitions of `RankedWarView` (anchor date,
    /// upcoming local midnights before `war.start`, the 24-hour tone threshold at
    /// `war.start - 86_399`, and `war.start`), sorted ascending and deduplicated.
    static func structuralScheduleDates(
        for war: RankedWar,
        serverClock: ServerClock,
        now: Date,
        calendar: Calendar = .current,
        maxMidnights: Int = 31
    ) -> [Date] {
        let nowUnix = serverClock.serverUnix(now)
        guard war.end == 0,
              war.start > 0,
              let remaining = NumericSafety.remaining(until: war.start, now: nowUnix),
              remaining > 0 else {
            return [now]
        }

        let startDate = serverClock.localDate(forServerTimestamp: war.start)
        var transitions: [Date] = []

        var cursor = now
        var midnightCount = 0
        while midnightCount < maxMidnights,
              let nextMidnight = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: cursor)),
              nextMidnight > cursor,
              nextMidnight < startDate {
            transitions.append(nextMidnight)
            cursor = nextMidnight
            midnightCount += 1
        }

        // Tone switches from `.idle` to `.counting` when `remaining < 86_400`,
        // so the first server second in `.counting` is `war.start - 86_399`.
        let (toneThresholdUnix, overflow) = war.start.subtractingReportingOverflow(
            CountdownSchedule.coarseThresholdSeconds - 1
        )
        if !overflow, toneThresholdUnix > 0 {
            let toneThresholdDate = serverClock.localDate(forServerTimestamp: toneThresholdUnix)
            if toneThresholdDate > now, toneThresholdDate < startDate {
                transitions.append(toneThresholdDate)
            }
        }

        if startDate > now {
            transitions.append(startDate)
        }

        transitions.sort()
        var schedule: [Date] = [now]
        schedule.reserveCapacity(1 + transitions.count)
        for date in transitions where date > schedule.last! {
            schedule.append(date)
        }
        return schedule
    }

    var body: some View {
        let _ = timeZoneRevision
        let effectiveClock = serverClock ?? appState?.player.serverClock ?? .synchronized
        let mine = myFactionId.flatMap { war.faction(id: $0) }
        let opp = myFactionId.flatMap { war.opponent(of: $0) }
        let scheduleTarget: Int? = (war.end == 0 && war.start > 0) ? war.start : nil
        let structuralSchedule = Self.structuralScheduleDates(
            for: war,
            serverClock: effectiveClock,
            now: Date(),
            calendar: .current
        )

        BoardSection("Ranked war", note: "Target \(TornFormatter.formatNumber(war.target))") {
            TimelineView(.explicit(structuralSchedule)) { context in
                let serverNowUnix = effectiveClock.serverUnix(context.date)

                if war.phase(atServerUnix: serverNowUnix) == .upcoming {
                    let remaining = war.secondsUntilStart(atServerUnix: serverNowUnix) ?? 0
                    let tone: Board.Tone = remaining < CountdownSchedule.coarseThresholdSeconds ? .counting : .idle
                    let localStartText = Self.formattedLocalStart(
                        forServerTimestamp: war.start,
                        serverClock: effectiveClock,
                        now: context.date
                    )

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .firstTextBaseline, spacing: Board.Space.s) {
                            Text("Starts in")
                                .font(.boardCaption.weight(.medium))
                                .foregroundStyle(tone.ink)
                                .lineLimit(1)
                                .accessibilityHidden(true)
                            Spacer(minLength: Board.Space.s)
                            TimelineView(
                                CountdownSchedule(
                                    targetTimestamp: scheduleTarget,
                                    serverClock: effectiveClock,
                                    precision: .coarseThenPerSecond,
                                    includeLocalMidnight: false
                                )
                            ) { tick in
                                let tickRemaining = war.secondsUntilStart(
                                    atServerUnix: effectiveClock.serverUnix(tick.date)
                                ) ?? 0
                                let countdownText = tickRemaining >= CountdownSchedule.coarseThresholdSeconds
                                    ? TornFormatter.coarseDuration(tickRemaining)
                                    : TornFormatter.clock(tickRemaining)
                                Text(countdownText)
                                    .font(.figureRow)
                                    .foregroundStyle(tone.ink)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.7)
                                    .accessibilityLabel("Ranked War starts in \(TornFormatter.spokenDuration(tickRemaining))")
                                    .uiTestID("uitest.faction.warCountdown")
                            }
                            .transaction { $0.animation = nil }
                        }
                        if let mine, let opp {
                            Text(verbatim: "\(mine.name) against \(opp.name)")
                                .font(.boardCaption)
                                .foregroundStyle(Board.inkSecondary)
                                .lineLimit(2)
                        } else if war.factions.count >= 2 {
                            Text(verbatim: "\(war.factions[0].name) against \(war.factions[1].name)")
                                .font(.boardCaption)
                                .foregroundStyle(Board.inkSecondary)
                                .lineLimit(2)
                        }
                        Text(localStartText)
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                            .lineLimit(1)
                            .uiTestID("uitest.faction.warStartLocal")
                    }
                    .padding(.vertical, 8)
                    .accessibilityElement(children: .combine)
                } else if let mine, let opp,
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
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
                timeZoneRevision &+= 1
            }

            if let opp, let appState {
                EnemyRosterSection(opponent: opp, appState: appState)
            }
        }
    }
}

// MARK: - Ranked War Enemy Roster

private struct EnemyRosterSection: View {
    let opponent: RankedWarFaction
    let appState: AppState

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var stakeoutNotice: String?
    @State private var isHeaderHovered = false
    @FocusState private var isHeaderFocused: Bool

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
                .animation(Board.Motion.disclosure(reduceMotion: reduceMotion), value: isExpanded)

            BoardDisclosure(isPresented: isExpanded) {
                VStack(alignment: .leading, spacing: 0) {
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

                    BoardDisclosure(item: stakeoutNotice) { notice in
                        BoardNotice(tone: .alert, message: notice)
                            .padding(.bottom, Board.Space.s)
                            .uiTestID("uitest.faction.enemyRoster.stakeoutNotice")
                    }

                    BoardDisclosure(item: appState.faction.enemyMembersError) { error in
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
                .padding(.horizontal, Board.Space.xs)
                .padding(.vertical, 2)
                .background(
                    isHeaderHovered ? Board.well : Color.clear,
                    in: RoundedRectangle(cornerRadius: Board.Radius.small)
                )
                .overlay {
                    if isHeaderFocused {
                        RoundedRectangle(cornerRadius: Board.Radius.small)
                            .strokeBorder(Board.accent, lineWidth: 1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($isHeaderFocused)
            .onHover { hovering in
                if reduceMotion {
                    isHeaderHovered = hovering
                } else {
                    withAnimation(.easeOut(duration: 0.12)) {
                        isHeaderHovered = hovering
                    }
                }
            }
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
                .transition(.opacity)
            }
        }
        .animation(Board.Motion.disclosure(reduceMotion: reduceMotion), value: isExpanded)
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

    private var filterCounts: EnemyRosterFilterCounts {
        appState.faction.enemyFactionId == opponent.id
            ? appState.faction.enemyRosterFilterCounts
            : .empty
    }

    private var filterChipsRow: some View {
        let counts = filterCounts
        return HStack(spacing: 4) {
            ForEach(EnemyRosterFilter.allCases) { filter in
                let count = counts.count(for: filter)
                let isSelected = selectedFilter == filter

                Button {
                    withAnimation(Board.Motion.disclosure(reduceMotion: reduceMotion)) {
                        appState.faction.enemyRosterFilter = filter
                    }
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
        .animation(Board.Motion.disclosure(reduceMotion: reduceMotion), value: selectedFilter)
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
                detail: "Click Refresh to load \(opponent.name)'s roster."
            ) {
                Button("Refresh") {
                    stakeoutNotice = nil
                    appState.refreshEnemyRoster(opponentFactionId: opponent.id)
                }
                .buttonStyle(.boardInline)
                .disabled(appState.faction.isLoadingEnemyMembers || !appState.canTalkToTorn)
            }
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
        let visible = appState.faction.enemyFactionId == opponent.id
            ? appState.faction.sortedEnemyMembers(at: now)
            : []
        if visible.isEmpty {
            BoardEmptyState(
                title: "No \(selectedFilter.accessibilityTitle.lowercased()) enemies",
                detail: "Try another status filter or refresh the roster."
            )
        } else {
            let watchedIDs = appState.stakeouts.watchedPlayerIDs
            let serverClock = appState.player.serverClock
            LazyVStack(alignment: .leading, spacing: 0) {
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

private struct EnemyMemberRow: View {
    let member: EnemyFactionMember
    let serverClock: ServerClock
    let isRefreshing: Bool
    let isStakedOut: Bool
    let onProfile: () -> Void
    let onAttack: () -> Void
    let onStakeOut: () -> Void

    var body: some View {
        let tone = member.statusTone
        let attackStyle: BoardButtonStyle = member.status.isOkay ? .board(.ready, fillsWidth: false) : .board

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

                    PlayerStatusBadge(
                        status: member.status,
                        tone: tone,
                        serverClock: serverClock,
                        textColor: Board.inkSecondary,
                        expiredLabel: isRefreshing ? "Refreshing" : "Stale"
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
        if status.state == "Fallen" || status.state == "Federal" {
            return .alert
        }
        if status.isOkay {
            return .ready
        }
        if status.isConfined {
            return .counting
        }
        return .idle
    }
}

// MARK: - Faction News

struct FactionNewsView: View {
    let news: [FactionNews]

    var body: some View {
        BoardSection("Faction news") {
            ForEach(news.prefix(5)) { item in
                BoardRow {
                    Text(item.plainText)
                        .font(.boardCaption)
                        .foregroundStyle(Board.ink)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
