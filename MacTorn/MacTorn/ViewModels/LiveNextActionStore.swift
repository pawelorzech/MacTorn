import Foundation
import Observation

/// Owns the adaptive menu-bar live timer (`liveTimer`), Next Action preferences
/// (`menuBarNextEventEnabled`, `hiddenNextActionCategories`), and cached future
/// Next Action deadlines used by per-second ticks.
@MainActor
@Observable
final class LiveNextActionStore: AccountResettable {
    private static var hiddenNextActionKey: String { "hiddenNextActionCategories" }

    static let fastLiveTimerInterval: TimeInterval = LiveTimerCadence.oneSecond.interval
    static let coarseLiveTimerInterval: TimeInterval = LiveTimerCadence.coarse.interval

    var menuBarActiveChainEnabled: Bool {
        get { preferences.menuBarActiveChain }
        set { preferences.menuBarActiveChain = newValue }
    }

    var menuBarNextEventEnabled: Bool {
        get { preferences.menuBarNextEvent }
        set { preferences.menuBarNextEvent = newValue }
    }

    var hiddenNextActionCategories: Set<NextActionCategory> = [] {
        didSet {
            guard hiddenNextActionCategories != oldValue else { return }
            hiddenNextActionCategoriesVersion &+= 1
            saveHiddenNextActionCategories()
            if menuBarNextEventEnabled || liveTimer.isRunning {
                manageLiveTimer()
            }
        }
    }

    @ObservationIgnored var hiddenNextActionCategoriesVersion: UInt = 0
    @ObservationIgnored var cachedFutureNextEvents: [CachedNextEventDeadline] = []
    @ObservationIgnored var nextActionScheduleCacheKey: NextActionScheduleCacheKey?
    @ObservationIgnored var nextActionScheduleBuildCount: Int = 0
    @ObservationIgnored let liveTimer = RepeatingTimer()
    @ObservationIgnored private var liveTimerBatchDepth: Int = 0
    @ObservationIgnored private var liveTimerSyncPending: Bool = false

    @ObservationIgnored private let preferences: PreferencesStore
    @ObservationIgnored private var defaults: UserDefaults { preferences.defaults }
    @ObservationIgnored private let time: TimeSource
    @ObservationIgnored private let faction: FactionStore
    @ObservationIgnored private let notifications: NotificationSettingsStore
    @ObservationIgnored var playerProvider: @MainActor () -> PlayerState
    @ObservationIgnored var stockBonusReadyProvider: @MainActor (Date) -> Bool
    @ObservationIgnored var npcLootVersionProvider: @MainActor () -> UInt
    @ObservationIgnored var npcLootNextActionProvider: @MainActor (Int) -> NPCLootNextAction?
    @ObservationIgnored var calendarVersionProvider: @MainActor () -> UInt
    @ObservationIgnored var calendarEntriesProvider: @MainActor () -> [CalendarEntry]
    @ObservationIgnored var onHiddenCategoriesChanged: (() -> Void)?

    init(
        preferences: PreferencesStore,
        time: TimeSource,
        faction: FactionStore,
        notifications: NotificationSettingsStore,
        playerProvider: @escaping @MainActor () -> PlayerState,
        stockBonusReadyProvider: @escaping @MainActor (Date) -> Bool = { _ in false },
        npcLootVersionProvider: @escaping @MainActor () -> UInt = { 0 },
        npcLootNextActionProvider: @escaping @MainActor (Int) -> NPCLootNextAction? = { _ in nil },
        calendarVersionProvider: @escaping @MainActor () -> UInt = { 0 },
        calendarEntriesProvider: @escaping @MainActor () -> [CalendarEntry] = { [] }
    ) {
        self.preferences = preferences
        self.time = time
        self.faction = faction
        self.notifications = notifications
        self.playerProvider = playerProvider
        self.stockBonusReadyProvider = stockBonusReadyProvider
        self.npcLootVersionProvider = npcLootVersionProvider
        self.npcLootNextActionProvider = npcLootNextActionProvider
        self.calendarVersionProvider = calendarVersionProvider
        self.calendarEntriesProvider = calendarEntriesProvider
        loadHiddenNextActionCategories()
    }

    func resetForAccountChange() {
        liveTimer.stop()
        cachedFutureNextEvents.removeAll()
        nextActionScheduleCacheKey = nil
        liveTimerSyncPending = false
    }

    func manageLiveTimer() {
        let desiredCadence = performTick()
        applyLiveTimerCadence(desiredCadence, startIfStopped: true)
    }

    /// Coalesces poll-driven live timer syncs while a `fetchData()` batch is open;
    /// outside a batch, updates immediately.
    func scheduleLiveTimerUpdate() {
        if liveTimerBatchDepth > 0 {
            liveTimerSyncPending = true
            return
        }
        manageLiveTimer()
    }

    func beginLiveTimerBatch() {
        liveTimerBatchDepth += 1
    }

    func endLiveTimerBatch(flush: Bool = true) {
        guard liveTimerBatchDepth > 0 else { return }
        liveTimerBatchDepth -= 1
        guard liveTimerBatchDepth == 0 else { return }
        let shouldFlush = liveTimerSyncPending && flush
        liveTimerSyncPending = false
        if shouldFlush {
            manageLiveTimer()
        }
    }

    func tick() {
        let desiredCadence = performTick()
        applyLiveTimerCadence(desiredCadence, startIfStopped: false)
    }

    private func applyLiveTimerCadence(_ desired: LiveTimerCadence?, startIfStopped: Bool) {
        guard let desired else {
            if liveTimer.isRunning {
                liveTimer.stop()
            }
            return
        }
        if !liveTimer.isRunning {
            guard startIfStopped else { return }
            liveTimer.start(every: desired.interval, tolerance: desired.tolerance) { [weak self] in
                self?.tick()
            }
        } else if liveTimer.interval != desired.interval {
            liveTimer.start(every: desired.interval, tolerance: desired.tolerance) { [weak self] in
                self?.tick()
            }
        }
    }

    private func performTick() -> LiveTimerCadence? {
        let player = playerProvider()
        let localNow = time.now
        notifications.expireMuteIfNeeded(at: localNow)
        let now = player.serverClock.serverNow(localNow)
        let nowUnix = player.serverClock.serverUnix(localNow)
        let fetchTime = player.serverClock.serverNow(player.lastFetchTime)

        let chain = faction.liveChain
        let chainIsActive = chain?.isActive == true
        let chainRemaining = chainIsActive ? (chain?.timeoutRemaining(at: now) ?? 0) : 0

        let display: MenuBarDisplay
        let displayCadence: LiveTimerCadence?

        if let data = player.data {
            if let travel = data.travel, travel.isTraveling {
                let secs = travel.remainingSeconds(from: fetchTime, now: now)
                if secs != player.travelSecondsRemaining {
                    player.travelSecondsRemaining = secs
                }
                display = .traveling(destination: travel.destination, seconds: secs)
                displayCadence = secs > 0 ? .oneSecond : nil
            } else {
                if player.travelSecondsRemaining != 0 {
                    player.travelSecondsRemaining = 0
                }

                if let status = data.status, status.isInHospital {
                    let secs = status.timeRemaining(at: now)
                    if let travel = data.travel, travel.isAbroad {
                        display = .hospitalAbroad(destination: travel.destination, seconds: secs)
                    } else {
                        display = .hospitalAtHome(seconds: secs)
                    }
                    displayCadence = secs > 0 ? .oneSecond : nil
                } else if let status = data.status, status.isInJail {
                    let secs = status.timeRemaining(at: now)
                    display = .jail(seconds: secs)
                    displayCadence = secs > 0 ? .oneSecond : nil
                } else if preferences.menuBarActiveChain,
                          let chain,
                          chainIsActive,
                          chainRemaining > 0 {
                    display = .activeChain(
                        current: chain.current ?? 0,
                        maximum: chain.maximum ?? 0,
                        seconds: chainRemaining
                    )
                    displayCadence = .oneSecond
                } else if let ends = player.cooldownEnds,
                          let soonest = ends.soonestActive(at: now) {
                    display = .cooldown(kind: soonest.kind, seconds: soonest.seconds)
                    displayCadence = .oneSecond
                } else if let event = upcomingMenuBarEvent(at: nowUnix, localNow: localNow) {
                    let quantized = MenuBarDisplay.quantizedNextEventSeconds(event.eta)
                    display = .nextEvent(category: event.category, seconds: quantized)
                    displayCadence = event.eta >= MenuBarDisplay.coarseNextEventThreshold
                        ? .coarse
                        : .oneSecond
                } else {
                    display = .fallbackIcon
                    displayCadence = nil
                }
            }
        } else {
            if player.travelSecondsRemaining != 0 {
                player.travelSecondsRemaining = 0
            }
            display = .fallbackIcon
            displayCadence = nil
        }

        if display != player.menuBarDisplay {
            player.menuBarDisplay = display
        }

        let chainAlertsActive = notifications.alertPreferences.masterEnabled
            && notifications.alertPreferences.chainExpiringEnabled
            && !notifications.cachedEnabledChainThresholds.isEmpty

        if chainAlertsActive, chainIsActive || notifications.hasLatchedChainDanger {
            notifications.checkChainNotification(
                fromPoll: false,
                remaining: chainRemaining,
                isActive: chainIsActive
            )
        }

        let hasActiveChainWatch = chainAlertsActive && chainIsActive && chainRemaining > 0
        if hasActiveChainWatch {
            return .oneSecond
        }
        return displayCadence
    }

    private func upcomingMenuBarEvent(at serverNowUnix: Int, localNow: Date) -> (category: NextActionCategory, eta: Int)? {
        guard menuBarNextEventEnabled else { return nil }
        ensureFutureNextEventsCache(localNow: localNow)
        for deadline in cachedFutureNextEvents {
            let eta = deadline.fireAt - serverNowUnix
            if eta > 0 {
                return (deadline.category, eta)
            }
        }
        return nil
    }

    private func ensureFutureNextEventsCache(localNow: Date) {
        let player = playerProvider()
        let key = NextActionScheduleCacheKey(
            playerID: ObjectIdentifier(player),
            playerInputsVersion: player.nextActionInputsVersion,
            factionInputsVersion: faction.chainInputsVersion,
            factionWarsVersion: faction.warsInputsVersion,
            hiddenCategoriesVersion: hiddenNextActionCategoriesVersion,
            npcLootVersion: npcLootVersionProvider(),
            calendarVersion: calendarVersionProvider(),
            propertyRentLeadDays: notifications.alertPreferences.effectivePropertyRentLeadDays,
            propertyRentIncludeTenants: notifications.alertPreferences.propertyRentIncludeTenants
        )
        guard nextActionScheduleCacheKey != key else { return }

        // Torn reports rent in whole days, so there is no to-the-second deadline to count down to.
        let events = NextActionEngine().events(
            from: makeNextActionSnapshot(now: localNow),
            hidden: hiddenNextActionCategories.union([.propertyRent])
        )
        cachedFutureNextEvents = events.compactMap { event in
            event.eta > 0 ? CachedNextEventDeadline(category: event.category, fireAt: event.fireAt) : nil
        }
        nextActionScheduleCacheKey = key
        nextActionScheduleBuildCount += 1
    }

    func loadHiddenNextActionCategories() {
        guard let raw = defaults.stringArray(forKey: Self.hiddenNextActionKey) else { return }
        hiddenNextActionCategories = Set(raw.compactMap(NextActionCategory.init(rawValue:)))
    }

    func saveHiddenNextActionCategories() {
        defaults.set(hiddenNextActionCategories.map(\.rawValue), forKey: Self.hiddenNextActionKey)
        onHiddenCategoriesChanged?()
    }

    /// Builds a minimal `NextActionSnapshot` containing only the 7 timer fields consumed by
    /// `TravelConflictEvaluator` (`energyFullAt`, `nerveFullAt`, `drugReadyAt`, `medicalReadyAt`,
    /// `boosterReadyAt`, `ocReadyAt`, `rankedWarStartAt`) so travel views avoid observing unrelated store properties.
    func makeTravelConflictSnapshot(now: Date? = nil) -> NextActionSnapshot {
        let player = playerProvider()
        let now = now ?? time.now
        let nowUnix = player.serverClock.serverUnix(now)
        var snapshot = NextActionSnapshot(now: nowUnix)

        if let bars = player.data?.bars {
            snapshot.energyFullAt = barFullAt(bars.energy, player: player)
            snapshot.nerveFullAt = barFullAt(bars.nerve, player: player)
        }
        if let cd = player.cooldownEnds {
            snapshot.drugReadyAt = cd.drugEndsAt > 0 ? cd.drugEndsAt : nil
            snapshot.medicalReadyAt = cd.medicalEndsAt > 0 ? cd.medicalEndsAt : nil
            snapshot.boosterReadyAt = cd.boosterEndsAt > 0 ? cd.boosterEndsAt : nil
        }
        if let ready = player.organizedCrime?.readyAt, ready > 0 {
            snapshot.ocReadyAt = ready
        }
        snapshot.rankedWarStartAt = upcomingRankedWarStartAt(nowUnix: nowUnix)
        return snapshot
    }

    func makeNextActionSnapshot(now: Date? = nil) -> NextActionSnapshot {
        let player = playerProvider()
        let now = now ?? time.now
        let nowUnix = player.serverClock.serverUnix(now)
        var snapshot = NextActionSnapshot(now: nowUnix)

        if let bars = player.data?.bars {
            snapshot.energyFullAt = barFullAt(bars.energy, player: player)
            snapshot.nerveFullAt = barFullAt(bars.nerve, player: player)
            snapshot.happyFullAt = barFullAt(bars.happy, player: player)
            snapshot.lifeFullAt = barFullAt(bars.life, player: player)
        }
        if let cd = player.cooldownEnds {
            snapshot.drugReadyAt = cd.drugEndsAt > 0 ? cd.drugEndsAt : nil
            snapshot.medicalReadyAt = cd.medicalEndsAt > 0 ? cd.medicalEndsAt : nil
            snapshot.boosterReadyAt = cd.boosterEndsAt > 0 ? cd.boosterEndsAt : nil
        }
        if let travel = player.data?.travel, travel.isTraveling {
            if let timestamp = travel.timestamp, timestamp > 0 {
                snapshot.travelArrivalAt = timestamp
            } else if let timeLeft = travel.timeLeft, timeLeft > 0 {
                snapshot.travelArrivalAt =
                    player.serverClock.serverTimestamp(fetchedAt: player.lastFetchTime, plus: timeLeft)
            }
        }
        if let status = player.data?.status {
            if status.isInHospital { snapshot.hospitalReleaseAt = status.until }
            if status.isInJail { snapshot.jailReleaseAt = status.until }
        }
        if let until = player.education?.current?.until, until > 0 {
            snapshot.educationEndsAt = until
        }
        if let ready = player.organizedCrime?.readyAt, ready > 0 {
            snapshot.ocReadyAt = ready
        }
        if let chain = faction.liveChain, chain.isActive, let timeout = chain.timeout, timeout > 0 {
            snapshot.chainTimeoutAt = timeout
        }
        snapshot.rankedWarStartAt = upcomingRankedWarStartAt(nowUnix: nowUnix)
        if stockBonusReadyProvider(time.now) {
            snapshot.stockBonusReady = true
        }
        if let refills = player.refills, !refills.unclaimed.isEmpty {
            snapshot.refillsAvailable = true
        }
        if let virus = player.virus, virus.until > 0 {
            snapshot.virusFinishesAt = virus.until
        }
        if let money = player.moneyData, money.cityBankAmount > 0, let timeLeft = money.cityBankTimeLeft {
            if timeLeft == 0 {
                snapshot.cityBankReady = true
            } else if let maturesAt = cityBankMaturesAt() {
                if maturesAt > nowUnix {
                    snapshot.cityBankMaturesAt = maturesAt
                } else {
                    snapshot.cityBankReady = true
                }
            }
        }
        // Idle (no race) deliberately adds no Next Up row: most players never race, so a permanent
        // "ready" entry would be noise. The opt-in `racingIdle` alert covers that case.
        if let active = player.racing?.activeRace, let finishesAt = active.finishesAt, finishesAt > 0 {
            if finishesAt > nowUnix {
                snapshot.raceFinishesAt = finishesAt
            } else {
                snapshot.racingReady = true
            }
        }
        if let lootAction = npcLootNextActionProvider(nowUnix), lootAction.fireAt > nowUnix {
            snapshot.npcLootAt = lootAction.fireAt
            snapshot.npcLootTitle = lootAction.title
            snapshot.npcLootTargetID = lootAction.targetNPCID
        }
        if let soonestLease = soonestExpiringPropertyLease(from: player.propertiesData),
           let daysLeft = soonestLease.rentDaysLeft {
            snapshot.propertyRentEndsAt = nowUnix + (daysLeft * 86_400)
            let prefix = soonestLease.leaseRole == .rentedToTenant ? "Tenant lease" : "Property rent"
            snapshot.propertyRentTitle = "\(prefix) · \(soonestLease.displayPropertyType)"
        }
        if let missions = player.missions {
            if let soonest = missions.soonestAcceptedContract(at: nowUnix) {
                snapshot.missionExpiresAt = soonest.expiresAt
                let trimmedTitle = soonest.contract.title.trimmingCharacters(in: .whitespacesAndNewlines)
                snapshot.missionTitle = trimmedTitle.isEmpty ? nil : "Mission: \(trimmedTitle)"
                let trimmedGiver = soonest.giver.name.trimmingCharacters(in: .whitespacesAndNewlines)
                snapshot.missionGiverName = trimmedGiver.isEmpty ? nil : trimmedGiver
            }
            if missions.isReadyForAction(at: nowUnix) {
                snapshot.missionReady = true
            }
        }
        let serverNowDate = Date(timeIntervalSince1970: TimeInterval(nowUnix))
        let calendarSelection = CalendarEntry.select(calendarEntriesProvider(), now: serverNowDate, limit: 1)
        if let activeEvent = calendarSelection.active.first {
            let endsAt = Int(activeEvent.end.timeIntervalSince1970)
            if endsAt > nowUnix {
                snapshot.calendarEventAt = endsAt
                snapshot.calendarEventTitle = "\(activeEvent.title) ends"
            }
        } else if let upcomingEvent = calendarSelection.upcoming.first {
            let startsAt = Int(upcomingEvent.start.timeIntervalSince1970)
            if startsAt > nowUnix {
                snapshot.calendarEventAt = startsAt
                snapshot.calendarEventTitle = upcomingEvent.title
            }
        }
        return snapshot
    }

    private func soonestExpiringPropertyLease(from properties: [PropertyInfo]?) -> PropertyInfo? {
        guard let properties else { return nil }
        let leadDays = notifications.alertPreferences.effectivePropertyRentLeadDays
        let includeTenants = notifications.alertPreferences.propertyRentIncludeTenants
        return properties
            .filter { $0.isEligibleForRentAlert(leadDays: leadDays, includeTenants: includeTenants) }
            .min { lhs, rhs in
                let lhsDays = lhs.rentDaysLeft ?? Int.max
                let rhsDays = rhs.rentDaysLeft ?? Int.max
                if lhsDays != rhsDays { return lhsDays < rhsDays }
                let lhsOwn = lhs.leaseRole == .rentedByPlayer
                let rhsOwn = rhs.leaseRole == .rentedByPlayer
                if lhsOwn != rhsOwn { return lhsOwn }
                return lhs.id < rhs.id
            }
    }

    func cityBankMaturesAt() -> Int? {
        let player = playerProvider()
        guard let money = player.moneyData,
              money.cityBankAmount > 0,
              let timeLeft = money.cityBankTimeLeft,
              timeLeft > 0 else { return nil }
        return player.serverClock.serverTimestamp(fetchedAt: player.lastFetchTime, plus: timeLeft)
    }

    private func upcomingRankedWarStartAt(nowUnix: Int) -> Int? {
        RankedWar.soonestUpcoming(in: faction.wars, atServerUnix: nowUnix)?.start
    }

    private func barFullAt(_ bar: Bar, player: PlayerState) -> Int? {
        guard bar.current < bar.maximum, let full = bar.fulltime, full > 0 else { return nil }
        return player.serverClock.serverTimestamp(fetchedAt: player.lastFetchTime, plus: full)
    }

    func nextEvents(now: Date? = nil) -> [NextEvent] {
        NextActionEngine().events(from: makeNextActionSnapshot(now: now), hidden: hiddenNextActionCategories)
    }
}
