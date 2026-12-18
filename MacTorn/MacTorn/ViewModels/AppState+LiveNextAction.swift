import Foundation

/// A cached future Next Action deadline sorted ascending by `(fireAt, category.order)`.
struct CachedNextEventDeadline: Equatable {
    let category: NextActionCategory
    let fireAt: Int
}

/// Identifies the input state from which `cachedFutureNextEvents` was built.
struct NextActionScheduleCacheKey: Equatable {
    let playerID: ObjectIdentifier
    let playerInputsVersion: UInt
    let factionInputsVersion: UInt
    let hiddenCategoriesVersion: UInt
}

/// Adaptive cadence for `AppState.liveTimer`.
enum LiveTimerCadence: Equatable, Sendable {
    case oneSecond
    case coarse

    var interval: TimeInterval {
        switch self {
        case .oneSecond: return 1.0
        case .coarse: return 60.0
        }
    }

    var tolerance: TimeInterval {
        switch self {
        case .oneSecond: return 0.1
        case .coarse: return 1.0
        }
    }
}

extension AppState {
    private static var hiddenNextActionKey: String { "hiddenNextActionCategories" }

    static let fastLiveTimerInterval: TimeInterval = LiveTimerCadence.oneSecond.interval
    static let fastLiveTimerTolerance: TimeInterval = LiveTimerCadence.oneSecond.tolerance
    static let coarseLiveTimerInterval: TimeInterval = LiveTimerCadence.coarse.interval
    static let coarseLiveTimerTolerance: TimeInterval = LiveTimerCadence.coarse.tolerance

    func manageLiveTimer() {
        let desiredCadence = performTick()
        applyLiveTimerCadence(desiredCadence, startIfStopped: true)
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

    // Every countdown below reads `serverNow` / `serverFetchTime` (Torn's clock, not the Mac's):
    // `travel.timestamp`, `status.until` and `CooldownEnds.endsAt` are absolute server timestamps, so
    // comparing them against a local `Date()` would leak the machine's skew into the menu bar.
    //
    // Evaluates travel remaining, `MenuBarDisplay`, chain notifications, and required timer cadence
    // in a single pass so `upcomingMenuBarEvent` and chain watch state are never computed twice.
    private func performTick() -> LiveTimerCadence? {
        let localNow = time.now
        let now = player.serverClock.serverNow(localNow)
        let nowUnix = player.serverClock.serverUnix(localNow)
        let fetchTime = serverFetchTime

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

        let chain = liveChain
        let chainIsActive = chain?.isActive == true
        let chainRemaining = chainIsActive ? (chain?.timeoutRemaining(at: now) ?? 0) : 0
        let chainAlertsActive = alertPreferences.masterEnabled
            && alertPreferences.chainExpiringEnabled
            && !cachedEnabledChainThresholds.isEmpty

        if chainAlertsActive, chainIsActive || hasLatchedChainDanger {
            checkChainNotification(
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

    /// The event the menu bar may show when nothing else is counting down: opt-in, default off.
    /// Ready-now states (refills, eta 0) are not countdowns, so they never reach the bar.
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

    /// Rebuilds `cachedFutureNextEvents` only when underlying player/faction schedule inputs
    /// or `hiddenNextActionCategories` have changed.
    private func ensureFutureNextEventsCache(localNow: Date) {
        let key = NextActionScheduleCacheKey(
            playerID: ObjectIdentifier(player),
            playerInputsVersion: player.nextActionInputsVersion,
            factionInputsVersion: faction.chainInputsVersion,
            hiddenCategoriesVersion: hiddenNextActionCategoriesVersion
        )
        guard nextActionScheduleCacheKey != key else { return }

        let events = NextActionEngine().events(
            from: makeNextActionSnapshot(now: localNow),
            hidden: hiddenNextActionCategories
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
        publishWidgets()
    }

    /// Builds the timeline input. `now` is a *local* instant (the shared clock's); it is converted to
    /// Torn's clock here, and every timestamp in the snapshot is likewise server-absolute, so the whole
    /// timeline runs on one clock.
    func makeNextActionSnapshot(now: Date? = nil) -> NextActionSnapshot {
        let now = now ?? time.now
        let nowUnix = player.serverClock.serverUnix(now)
        var snapshot = NextActionSnapshot(now: nowUnix)

        if let bars = player.data?.bars {
            snapshot.energyFullAt = barFullAt(bars.energy)
            snapshot.nerveFullAt = barFullAt(bars.nerve)
            snapshot.happyFullAt = barFullAt(bars.happy)
            snapshot.lifeFullAt = barFullAt(bars.life)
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
                // `time_left` counts from the instant the *server* built the response, so
                // it is anchored on the server's reading of the fetch, not the Mac's.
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
        if let chain = liveChain, chain.isActive, let timeout = chain.timeout, timeout > 0 {
            snapshot.chainTimeoutAt = timeout
        }
        if companion.enabled.contains(.stocks), companion.errors["user.stocksv2"] == nil,
           let checked = companion.fetchedAt["user.stocksv2"], time.now.timeIntervalSince(checked) < 600 {
            snapshot.stockBonusReady = companion.stocks.contains { $0.bonus.available }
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
        return snapshot
    }

    /// Server-absolute Unix timestamp when the active City Bank investment matures,
    /// anchored on Torn's server clock using `lastFetchTime`. Returns `nil` when there
    /// is no funded investment, `time_left` is unknown or already matured (`0`), or
    /// `time_left` overflows timestamp arithmetic.
    func cityBankMaturesAt() -> Int? {
        guard let money = player.moneyData,
              money.cityBankAmount > 0,
              let timeLeft = money.cityBankTimeLeft,
              timeLeft > 0 else { return nil }
        return player.serverClock.serverTimestamp(fetchedAt: player.lastFetchTime, plus: timeLeft)
    }

    /// `fulltime` is a duration relative to the response, exactly like travel's `time_left`
    /// — so it moves onto the server clock with the fetch anchor. Shifting the timeline's
    /// `now` onto Torn's clock without moving these anchors too would knock the whole skew
    /// off every bar ETA.
    private func barFullAt(_ bar: Bar) -> Int? {
        guard bar.current < bar.maximum, let full = bar.fulltime, full > 0 else { return nil }
        return player.serverClock.serverTimestamp(fetchedAt: player.lastFetchTime, plus: full)
    }

    func nextEvents(now: Date? = nil) -> [NextEvent] {
        NextActionEngine().events(from: makeNextActionSnapshot(now: now), hidden: hiddenNextActionCategories)
    }
}
