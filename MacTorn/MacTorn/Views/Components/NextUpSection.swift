import SwiftUI

/// Pure schedule calculator for `NextUpSection` and its upcoming countdown rows.
///
/// The outer board only needs to wake up on discrete state transitions (an event reaching zero,
/// an event crossing the 24-hour coarse-to-clock threshold, a hidden cooldown finishing, the
/// stock bonus freshness window expiring, or local midnight rolling day buckets). Individual
/// row leaves own their own ticking cadence matching their displayed precision.
enum NextUpSchedule {
    static let coarseThresholdSeconds = CountdownSchedule.coarseThresholdSeconds
    static let stockBonusFreshnessSeconds: TimeInterval = 600

    enum RowCadence: Equatable, Sendable {
        case perSecond
        case coarse
    }

    static func rowCadence(remainingSeconds: Int) -> RowCadence {
        remainingSeconds < coarseThresholdSeconds ? .perSecond : .coarse
    }

    /// Future transition dates (`> now`), sorted ascending and deduplicated, at which the
    /// outer `NextUpSection` board must re-evaluate `readySection`, `upcoming`, or wall-clock
    /// day-bucket labels.
    static func boardTransitionDates(
        events: [NextEvent],
        cooldownEnds: CooldownEnds?,
        serverClock: ServerClock,
        stockBonusCheckedAt: Date?,
        stockBonusFreshnessSeconds: TimeInterval = NextUpSchedule.stockBonusFreshnessSeconds,
        now: Date,
        calendar: Calendar = .current
    ) -> [Date] {
        var dates: [Date] = []
        let nowUnix = serverClock.serverUnix(now)

        func addIfFuture(_ date: Date) {
            if date > now {
                dates.append(date)
            }
        }

        for event in events where !event.isReady && event.category != .chain {
            addIfFuture(serverClock.localDate(forServerTimestamp: event.fireAt))
            if event.fireAt - nowUnix >= coarseThresholdSeconds {
                // First second where remaining time drops below 86,400 (23:59:59) and the row
                // transitions from coarse hourly formatting + `.idle` to 1Hz clock + `.counting`.
                addIfFuture(serverClock.localDate(forServerTimestamp: event.fireAt - coarseThresholdSeconds + 1))
            }
        }

        // Hidden cooldowns are omitted from `events` but still surface in `Ready now` on expiry.
        if let ends = cooldownEnds {
            for endsAt in [ends.drugEndsAt, ends.medicalEndsAt, ends.boosterEndsAt] where endsAt > 0 {
                addIfFuture(serverClock.localDate(forServerTimestamp: endsAt))
            }
        }

        if let checked = stockBonusCheckedAt {
            addIfFuture(checked.addingTimeInterval(stockBonusFreshnessSeconds))
        }

        let todayStart = calendar.startOfDay(for: now)
        let tomorrowStart = calendar.date(byAdding: .day, value: 1, to: todayStart)
            ?? todayStart.addingTimeInterval(TimeInterval(coarseThresholdSeconds))
        addIfFuture(tomorrowStart)

        dates.sort()
        var unique: [Date] = []
        unique.reserveCapacity(dates.count)
        for date in dates where unique.last != date {
            unique.append(date)
        }
        return unique
    }

    /// Full explicit schedule for the outer board, anchored at `now` followed by future boundaries.
    static func boardScheduleDates(
        events: [NextEvent],
        cooldownEnds: CooldownEnds?,
        serverClock: ServerClock,
        stockBonusCheckedAt: Date?,
        stockBonusFreshnessSeconds: TimeInterval = NextUpSchedule.stockBonusFreshnessSeconds,
        now: Date,
        calendar: Calendar = .current
    ) -> [Date] {
        [now] + boardTransitionDates(
            events: events,
            cooldownEnds: cooldownEnds,
            serverClock: serverClock,
            stockBonusCheckedAt: stockBonusCheckedAt,
            stockBonusFreshnessSeconds: stockBonusFreshnessSeconds,
            now: now,
            calendar: calendar
        )
    }

    /// Future hour-boundary dates (`> now`) at which `TornFormatter.coarseDuration` changes
    /// while remaining time is `>= 86_400` seconds. Bounded by `maxEntries` because local
    /// midnight and API polls refresh the board before the window is exhausted.
    static func coarseRowTransitionDates(
        fireAt: Int,
        serverClock: ServerClock,
        now: Date,
        maxEntries: Int = 25
    ) -> [Date] {
        CountdownSchedule.coarseTransitionDates(
            targetTimestamp: fireAt,
            serverClock: serverClock,
            now: now,
            maxEntries: maxEntries
        )
    }

    /// Full explicit schedule for a multi-day (`>= 86_400s`) upcoming row leaf.
    static func coarseRowScheduleDates(
        fireAt: Int,
        serverClock: ServerClock,
        now: Date,
        maxEntries: Int = 25
    ) -> [Date] {
        [now] + coarseRowTransitionDates(
            fireAt: fireAt,
            serverClock: serverClock,
            now: now,
            maxEntries: maxEntries
        )
    }
}

/// Concrete action triggered when a user clicks an upcoming row in `NextUpSection`.
enum NextUpAction: Equatable {
    case selectTab(AppTab)
    case openURL(URL)
}

/// Pure route resolver for every `NextActionCategory` in `NextUpSection`.
///
/// Module-backed categories switch to their in-app `AppTab` when `AppNavigationState` is
/// available and fall back to a verified `TornLink` URL otherwise. Torn-only categories open
/// their corresponding Torn page in the browser.
enum NextUpDestination: Equatable {
    case tab(AppTab, fallbackURL: URL, pageName: String)
    case web(URL, pageName: String)

    static func resolve(
        for category: NextActionCategory,
        boosterTarget: BoosterCooldownTarget = .boosters,
        npcID: Int? = nil
    ) -> NextUpDestination? {
        switch category {
        case .travel:
            return .tab(.travel, fallbackURL: TornLink.travelAgency, pageName: "Torn Travel Agency")
        case .npcLoot:
            // Same page as the loot notification; without an NPC there is nothing to open.
            guard let npcID else { return nil }
            return .web(TornLink.attack(npcID), pageName: "Torn Attack")
        case .organizedCrime:
            return .tab(.faction, fallbackURL: TornLink.factionCrimes, pageName: "Torn Faction Crimes")
        case .cityBank:
            return .tab(.money, fallbackURL: TornLink.bank, pageName: "Torn City Bank")
        case .stockBonus:
            return .tab(.stocks, fallbackURL: TornLink.stocks, pageName: "Torn Stocks")
        case .propertyRent:
            return .tab(.properties, fallbackURL: TornLink.properties, pageName: "Torn Properties")
        case .chain:
            return .tab(.faction, fallbackURL: TornLink.factionWars, pageName: "Torn Faction")
        case .energy, .happy:
            return .web(TornLink.gym, pageName: "Torn Gym")
        case .nerve, .virus:
            return .web(TornLink.crimes, pageName: "Torn Crimes")
        case .life, .hospital:
            return .web(TornLink.hospital, pageName: "Torn Hospital")
        case .jail:
            return .web(TornLink.jail, pageName: "Torn Jail")
        case .drug:
            return .web(TornLink.drugItems, pageName: "Torn Drugs")
        case .medical:
            return .web(TornLink.medicalItems, pageName: "Torn Medical Items")
        case .booster:
            let pageName = boosterTarget == .alcohol ? "Torn Alcohol" : "Torn Boosters"
            return .web(boosterTarget.itemsURL, pageName: pageName)
        case .education:
            return .web(TornLink.education, pageName: "Torn Education")
        case .racing:
            return .web(TornLink.racing, pageName: "Torn Racing")
        case .refills:
            return .web(TornLink.points, pageName: "Torn Points")
        }
    }

    /// Torn web URL used directly for `.web` destinations or as a fallback when navigation is absent.
    var fallbackURL: URL {
        switch self {
        case .tab(_, let fallbackURL, _): return fallbackURL
        case .web(let url, _): return url
        }
    }

    /// In-app tab for module-backed categories, or `nil` for Torn-only categories.
    var tab: AppTab? {
        switch self {
        case .tab(let tab, _, _): return tab
        case .web: return nil
        }
    }

    /// Concrete click action given whether `AppNavigationState` is present in the environment.
    func action(hasNavigation: Bool) -> NextUpAction {
        switch self {
        case .tab(let tab, _, _) where hasNavigation:
            return .selectTab(tab)
        case .tab(_, let fallbackURL, _):
            return .openURL(fallbackURL)
        case .web(let url, _):
            return .openURL(url)
        }
    }

    /// Trailing destination cue matching the effective click action.
    func cue(hasNavigation: Bool) -> CountdownRow.DestinationCue {
        switch action(hasNavigation: hasNavigation) {
        case .selectTab: return .inAppTab
        case .openURL: return .externalLink
        }
    }

    /// VoiceOver hint matching the effective click action.
    func accessibilityHint(hasNavigation: Bool) -> String {
        switch self {
        case .tab(let tab, _, _) where hasNavigation:
            return "Opens \(tab.rawValue) tab in MacTorn"
        case .tab(_, _, let pageName), .web(_, let pageName):
            return "Opens \(pageName) in your browser"
        }
    }
}

/// The board itself: what can be done right now, then everything that is counting down,
/// soonest first. The outer board wakes only at discrete transition boundaries; each
/// countdown row leaf (and `ChainView`) owns its own precision-matched timeline.
struct NextUpSection: View {
    @Environment(AppState.self) private var appState
    @Environment(PreferencesStore.self) private var preferences
    @Environment(AppNavigationState.self) private var navigation: AppNavigationState?
    @State private var timeZoneRevision = 0

    struct ReadyAction: Identifiable, Equatable {
        let id: String
        let title: String
        let spoken: String
        let url: URL
    }

    private var stockBonusCheckedAt: Date? {
        guard appState.companion.enabled.contains(.stocks),
              appState.companion.errors["user.stocksv2"] == nil,
              appState.companion.stocks.contains(where: { $0.bonus.available }) else {
            return nil
        }
        return appState.companion.fetchedAt["user.stocksv2"]
    }

    var body: some View {
        let _ = timeZoneRevision
        let anchorNow = appState.time.now
        let initialEvents = appState.nextEvents(now: anchorNow)
        let scheduleDates = NextUpSchedule.boardScheduleDates(
            events: initialEvents,
            cooldownEnds: appState.player.cooldownEnds,
            serverClock: appState.player.serverClock,
            stockBonusCheckedAt: stockBonusCheckedAt,
            now: anchorNow
        )

        TimelineView(.explicit(scheduleDates)) { context in
            let now = context.date
            let events = now == anchorNow ? initialEvents : appState.nextEvents(now: now)
            let ready = readyActions(events: events, now: now)
            let chain = appState.liveChain.flatMap { ChainView.mode(for: $0) == .hidden ? nil : $0 }
            // The chain has its own row (it also knows the hit count), so its bare
            // "Chain timeout" event is left out of the generic list.
            let upcoming = events.filter { !$0.isReady && $0.category != .chain }

            VStack(alignment: .leading, spacing: 18) {
                if !ready.isEmpty {
                    readySection(ready)
                }
                if chain != nil || !upcoming.isEmpty {
                    BoardSection("Next up", note: "soonest first") {
                        if let chain {
                            ChainView(chain: chain, serverClock: appState.player.serverClock)
                        }
                        let onSelectTab: ((AppTab) -> Void)? = navigation.map { nav in
                            { nav.select($0) }
                        }
                        ForEach(Array(upcoming.enumerated()), id: \.element.id) { index, event in
                            NextUpRow(
                                event: event,
                                serverClock: appState.player.serverClock,
                                detail: event.category == .propertyRent ? nil : Self.when(
                                    appState.player.serverClock.localDate(forServerTimestamp: event.fireAt),
                                    from: now
                                ),
                                staticProgress: staticProgress(for: event),
                                travelBounds: travelBounds(for: event),
                                anchorDate: now,
                                destination: NextUpDestination.resolve(
                                    for: event.category,
                                    boosterTarget: preferences.boosterCooldownTarget,
                                    npcID: event.targetNPCID
                                ),
                                onSelectTab: onSelectTab
                            )
                            .uiTestID(ready.isEmpty && chain == nil && index == 0 ? "uitest.nextAction" : "nextUp.\(event.id)")
                        }
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            timeZoneRevision &+= 1
        }
    }

    // MARK: - Ready now

    private func readySection(_ actions: [ReadyAction]) -> some View {
        BoardSection("Ready now") {
            VStack(alignment: .leading, spacing: 6) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                    ForEach(Array(actions.enumerated()), id: \.element.id) { index, action in
                        Button(action.title) { BrowserManager.shared.open(action.url) }
                            .buttonStyle(.board(.ready))
                            .accessibilityLabel(action.spoken)
                            .accessibilityHint("Opens Torn in your browser")
                            .uiTestID(index == 0 ? "uitest.nextAction" : "ready.\(action.id)")
                    }
                }
                if let unclaimed = appState.player.refills?.unclaimed, !unclaimed.isEmpty,
                   actions.contains(where: { $0.id == "refills" }) {
                    Text("Refills not claimed today: \(unclaimed.joined(separator: ", "))")
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                }
            }
            .padding(.top, Board.Space.s)
        }
    }

    private func readyActions(events: [NextEvent], now: Date) -> [ReadyAction] {
        Self.readyActions(
            events: events,
            player: appState.player,
            hiddenCategories: appState.hiddenNextActionCategories,
            boosterTarget: preferences.boosterCooldownTarget,
            now: now
        )
    }

    @MainActor
    static func readyActions(
        events: [NextEvent],
        player: PlayerState,
        hiddenCategories: Set<NextActionCategory>,
        boosterTarget: BoosterCooldownTarget = .boosters,
        now: Date
    ) -> [ReadyAction] {
        // The three cooldowns are shown whenever they are over, whatever is hidden from the
        // timeline: a hidden category drops its countdown row, never the way to act on it.
        var actions: [ReadyAction] = []

        if events.contains(where: { $0.category == .refills && $0.isReady }) {
            actions.append(ReadyAction(id: "refills", title: "Refills", spoken: "Claim refills",
                                       url: TornLink.points))
        }
        if isOver(\.drugEndsAt, \.drug, player: player, now: now) {
            actions.append(ReadyAction(id: "drug", title: "Drug", spoken: "Use Drug",
                                       url: TornLink.drugItems))
        }
        if isOver(\.medicalEndsAt, \.medical, player: player, now: now) {
            actions.append(ReadyAction(id: "medical", title: "Medical", spoken: "Use Medical",
                                       url: TornLink.medicalItems))
        }
        if isOver(\.boosterEndsAt, \.booster, player: player, now: now) {
            actions.append(ReadyAction(id: "booster", title: boosterTarget.title.replacingOccurrences(of: "Boosters", with: "Booster"),
                                       spoken: "Use \(boosterTarget == .alcohol ? "Alcohol" : "Booster")",
                                       url: boosterTarget.itemsURL))
        }
        if events.contains(where: { $0.category == .stockBonus && $0.isReady }) {
            actions.append(ReadyAction(id: "stockBonus", title: "Stock bonus", spoken: "Collect stock bonus",
                                       url: TornLink.stocks))
        }
        if events.contains(where: { $0.category == .cityBank && $0.isReady }) {
            actions.append(ReadyAction(id: "cityBank", title: "City Bank", spoken: "Open City Bank",
                                       url: TornLink.bank))
        }
        if isEducationReady(player: player, hiddenCategories: hiddenCategories, now: now) {
            actions.append(ReadyAction(id: "education", title: "Education", spoken: "Start education course",
                                       url: TornLink.education))
        }
        if !hiddenCategories.contains(.racing),
           events.contains(where: { $0.category == .racing && $0.isReady })
           || isRacingReady(player: player, now: now) {
            actions.append(ReadyAction(id: "racing", title: "Racing", spoken: "Open Torn Racing",
                                       url: TornLink.racing))
        }
        return actions
    }

    @MainActor
    private static func isRacingReady(player: PlayerState, now: Date) -> Bool {
        guard let activeRace = player.racing?.activeRace else { return false }
        return activeRace.hasFinished(at: player.serverClock.serverNow(now))
    }

    @MainActor
    private static func isEducationReady(
        player: PlayerState,
        hiddenCategories: Set<NextActionCategory>,
        now: Date
    ) -> Bool {
        guard let education = player.education, !hiddenCategories.contains(.education) else {
            return false
        }
        if let until = education.current?.until, until > player.serverClock.serverUnix(now) {
            return false
        }
        return true
    }

    /// A cooldown is over when its end is in Torn's past. The absolute end is preferred;
    /// the seconds-left snapshot is the fallback when no end could be computed.
    @MainActor
    private static func isOver(
        _ end: KeyPath<CooldownEnds, Int>,
        _ left: KeyPath<Cooldowns, Int>,
        player: PlayerState,
        now: Date
    ) -> Bool {
        if let ends = player.cooldownEnds {
            let endsAt = ends[keyPath: end]
            return endsAt <= 0 || endsAt <= player.serverClock.serverUnix(now)
        }
        if let cooldowns = player.data?.cooldowns {
            return cooldowns[keyPath: left] <= 0
        }
        return false
    }

    // MARK: - Next up

    /// Static progress for bar rows; `.travel` computes live flight progress inside `NextUpRow`.
    private func staticProgress(for event: NextEvent) -> Double? {
        let bars = appState.player.data?.bars
        switch event.category {
        case .energy: return bars.map { NumericSafety.progress(current: $0.energy.current, maximum: $0.energy.maximum) }
        case .nerve: return bars.map { NumericSafety.progress(current: $0.nerve.current, maximum: $0.nerve.maximum) }
        case .happy: return bars.map { NumericSafety.progress(current: $0.happy.current, maximum: $0.happy.maximum) }
        case .life: return bars.map { NumericSafety.progress(current: $0.life.current, maximum: $0.life.maximum) }
        default: return nil
        }
    }

    private func travelBounds(for event: NextEvent) -> (arrival: Int, departure: Int)? {
        guard event.category == .travel,
              let travel = appState.player.data?.travel,
              let arrival = travel.timestamp,
              let departure = travel.departed else {
            return nil
        }
        return (arrival: arrival, departure: departure)
    }

    private static let shortTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    private static let weekdayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEE"
        return formatter
    }()

    private struct DayWindow {
        let todayStart: Date
        let tomorrowStart: Date
        let dayAfterStart: Date
        let timeZoneID: String
    }

    @MainActor private static var cachedDayWindow: DayWindow?

    @MainActor
    private static func dayWindow(for now: Date) -> DayWindow {
        let timeZone = TimeZone.current
        let tzID = timeZone.identifier
        if let window = cachedDayWindow,
           window.timeZoneID == tzID,
           now >= window.todayStart,
           now < window.tomorrowStart {
            return window
        }
        shortTimeFormatter.timeZone = timeZone
        weekdayFormatter.timeZone = timeZone
        let calendar = Calendar.current
        let todayStart = calendar.startOfDay(for: now)
        let tomorrowStart = calendar.date(byAdding: .day, value: 1, to: todayStart) ?? todayStart.addingTimeInterval(86_400)
        let dayAfterStart = calendar.date(byAdding: .day, value: 2, to: todayStart) ?? tomorrowStart.addingTimeInterval(86_400)
        let window = DayWindow(todayStart: todayStart, tomorrowStart: tomorrowStart, dayAfterStart: dayAfterStart, timeZoneID: tzID)
        cachedDayWindow = window
        return window
    }

    /// "at 13:44" today, "Friday at 14:10" otherwise — the wall-clock moment on this Mac.
    @MainActor
    static func when(_ date: Date, from now: Date) -> String {
        let window = dayWindow(for: now)
        let time = shortTimeFormatter.string(from: date)
        if date >= window.todayStart && date < window.tomorrowStart { return "at \(time)" }
        if date >= window.tomorrowStart && date < window.dayAfterStart { return "tomorrow at \(time)" }
        return "\(weekdayFormatter.string(from: date)) at \(time)"
    }
}

/// Leaf view for a single upcoming countdown row. Owns its own precision-matched `TimelineView`
/// (1Hz below 24 hours, exact hour boundaries at or above 24 hours) and receives its precomputed
/// wall-clock `detail` string from `NextUpSection`.
private struct NextUpRow: View {
    let event: NextEvent
    let serverClock: ServerClock
    let detail: String?
    let staticProgress: Double?
    let travelBounds: (arrival: Int, departure: Int)?
    let anchorDate: Date
    let destination: NextUpDestination?
    let onSelectTab: ((AppTab) -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let initialRemaining = max(0, event.fireAt - serverClock.serverUnix(anchorDate))
        if NextUpSchedule.rowCadence(remainingSeconds: initialRemaining) == .perSecond {
            TimelineView(.periodic(from: anchorDate, by: 1.0)) { context in
                rowContent(remaining: max(0, event.fireAt - serverClock.serverUnix(context.date)))
            }
        } else {
            let scheduleDates = NextUpSchedule.coarseRowScheduleDates(
                fireAt: event.fireAt,
                serverClock: serverClock,
                now: anchorDate
            )
            TimelineView(.explicit(scheduleDates)) { context in
                rowContent(remaining: max(0, event.fireAt - serverClock.serverUnix(context.date)))
            }
        }
    }

    @ViewBuilder
    private func rowContent(remaining: Int) -> some View {
        let hasNavigation = onSelectTab != nil
        let value = formattedValue(for: remaining)
        let row = CountdownRow(
            tone: tone(for: remaining),
            title: event.title,
            detail: detail,
            value: value,
            progress: progress(for: remaining),
            destinationCue: destination?.cue(hasNavigation: hasNavigation)
        )
        if let destination {
            destinationButton(row, to: destination, remaining: remaining)
        } else {
            row
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityLabel(for: remaining))
        }
    }

    private func destinationButton(
        _ row: CountdownRow,
        to destination: NextUpDestination,
        remaining: Int
    ) -> some View {
        Button {
            activate(destination)
        } label: {
            row
                .background(
                    isHovered ? Board.well : Color.clear,
                    in: RoundedRectangle(cornerRadius: Board.Radius.small)
                )
                .overlay {
                    if isFocused {
                        RoundedRectangle(cornerRadius: Board.Radius.small)
                            .strokeBorder(Board.accent, lineWidth: 1)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($isFocused)
        .onHover { hovering in
            if reduceMotion {
                isHovered = hovering
            } else {
                withAnimation(.easeOut(duration: 0.12)) {
                    isHovered = hovering
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel(for: remaining))
        .accessibilityHint(destination.accessibilityHint(hasNavigation: onSelectTab != nil))
    }

    private func activate(_ destination: NextUpDestination) {
        switch destination.action(hasNavigation: onSelectTab != nil) {
        case .selectTab(let tab):
            onSelectTab?(tab)
        case .openURL(let url):
            BrowserManager.shared.open(url)
        }
    }

    private func formattedValue(for remaining: Int) -> String {
        if event.category == .propertyRent {
            let days = propertyRentDaysLeft(for: remaining)
            return "\(days)d left"
        }
        return remaining < NextUpSchedule.coarseThresholdSeconds
            ? TornFormatter.clock(remaining)
            : TornFormatter.coarseDuration(remaining)
    }

    private func accessibilityLabel(for remaining: Int) -> String {
        if event.category == .propertyRent {
            let days = propertyRentDaysLeft(for: remaining)
            return "\(event.title), \(days == 1 ? "1 day" : "\(days) days") left"
        }
        return "\(event.title), in \(TornFormatter.spokenDuration(remaining))"
    }

    private func propertyRentDaysLeft(for remaining: Int) -> Int {
        max(1, (remaining + 43_200) / 86_400)
    }

    private func tone(for remaining: Int) -> Board.Tone {
        switch event.category {
        case .hospital, .jail: return .alert
        case .propertyRent: return remaining <= 86_400 ? .alert : .counting
        default: return remaining >= NextUpSchedule.coarseThresholdSeconds ? .idle : .counting
        }
    }

    private func progress(for remaining: Int) -> Double? {
        if let bounds = travelBounds {
            return Travel.flightProgress(arrival: bounds.arrival, departure: bounds.departure, remainingSeconds: remaining)
        }
        return staticProgress
    }
}
