import Foundation
import Observation

/// Everything MacTorn knows about the signed-in player that came from Torn. An account
/// change replaces the whole object, so a field added here can never leak across
/// accounts.
@MainActor
@Observable
final class PlayerState {
    var data: TornResponse? {
        didSet {
            if data?.scheduleInputs != oldValue?.scheduleInputs {
                nextActionInputsVersion &+= 1
            }
        }
    }
    var lastUpdated: Date? {
        didSet {
            if lastUpdated != nil, !hasLoadedSnapshot {
                hasLoadedSnapshot = true
            }
        }
    }
    /// Latches `true` when the first snapshot arrives for this account and resets only
    /// when `PlayerState` is replaced on an account switch. Evaluating this before
    /// `appState.isLoading` keeps steady-state polls from registering root observation
    /// dependencies on `isLoading` or `lastUpdated`.
    private(set) var hasLoadedSnapshot: Bool = false
    var moneyData: MoneyData? {
        didSet {
            if moneyData?.cityBankAmount != oldValue?.cityBankAmount
                || moneyData?.cityBankTimeLeft != oldValue?.cityBankTimeLeft {
                nextActionInputsVersion &+= 1
            }
        }
    }
    var networthData: NetworthData?
    var dailyNetworthBaseline: DailyNetworthBaseline?
    var battleStats: BattleStats?
    var recentAttacks: [AttackResult]?
    var activityEvents: [TornEvent] = []
    var unreadMessages: Int = 0
    var propertiesData: [PropertyInfo]? {
        didSet {
            if propertiesData != oldValue {
                nextActionInputsVersion &+= 1
            }
        }
    }
    var stocksData: [StockHolding] = []
    var organizedCrime: OrganizedCrime2? {
        didSet {
            if organizedCrime != oldValue {
                nextActionInputsVersion &+= 1
            }
        }
    }
    var organizedCrimeUnavailableReason: String?
    /// True once Torn has answered for the OC section. Until then a `nil` crime means
    /// "unknown" (nothing fetched yet, or the key cannot read it), not "none joined".
    var organizedCrimeAnswered = false
    var refills: Refills?
    var education: EducationStatus? {
        didSet {
            if education != oldValue {
                nextActionInputsVersion &+= 1
            }
        }
    }
    var bountiesOnMe: [Bounty] = []
    var bountiesDataTimestamp: Date?
    var bountiesFetchedAt: Date?
    var bountiesCacheDelay: TimeInterval?
    /// Unread messages / events / awards / competition, from the point-in-time
    /// `notifications` selection. Cheap enough to refresh on every poll.
    var notificationCounts: TornNotifications?
    /// The virus currently being written, if any. Read rarely — see `fetchVirusIfNeeded`.
    var virus: VirusProgramming? {
        didSet {
            if virus != oldValue {
                nextActionInputsVersion &+= 1
            }
        }
    }
    /// Active race finish timestamp and idle state from `/v2/user/races`. `nil` until fetched.
    var racing: RacingStatus? {
        didSet {
            if racing != oldValue {
                nextActionInputsVersion &+= 1
            }
        }
    }
    @ObservationIgnored var lastRacingFinishPolledEpoch: String?
    /// Active mission contracts, giver limits, and rewards from `/v2/user/missions`. `nil` until fetched.
    var missions: UserMissions? {
        didSet {
            if missions != oldValue {
                nextActionInputsVersion &+= 1
            }
        }
    }
    @ObservationIgnored var lastMissionExpiryPolledEpoch: String?
    /// Cumulative drug usage and rehabilitation history from `/v2/user/personalstats?cat=drugs`.
    /// Stored on `PlayerState` so account switches clear it automatically.
    var personalDrugStats: PersonalDrugStats?
    var lastFetchTime: Date = Date() {
        didSet {
            if lastFetchTime != oldValue, hasRelativeScheduleDeadlines {
                nextActionInputsVersion &+= 1
            }
        }
    }
    /// Mac↔Torn clock skew, re-derived from `server_time` on every successful snapshot. Every countdown
    /// in the app (travel, hospital, jail, chain, OC, cooldowns, bars) is measured through this, so the
    /// whole window agrees on one clock. Absent or implausible anchors leave it `.synchronized`, i.e. the
    /// plain local clock.
    var serverClock: ServerClock = .synchronized {
        didSet {
            if serverClock != oldValue {
                nextActionInputsVersion &+= 1
            }
        }
    }
    /// Absolute end-timestamps for active cooldowns, derived at fetch time from
    /// the server's response timestamp. The single source of truth that keeps
    /// the menu-bar and Status tab cooldown countdowns matching torn.com.
    var cooldownEnds: CooldownEnds? {
        didSet {
            if cooldownEnds != oldValue {
                nextActionInputsVersion &+= 1
            }
        }
    }
    var travelSecondsRemaining: Int = 0
    var menuBarDisplay: MenuBarDisplay = .fallbackIcon
    @ObservationIgnored var previousTravel: Travel?
    /// Monotonic counter bumped whenever any player field that feeds timed Next Action
    /// deadlines changes, allowing `AppState` to cache sorted deadlines across ticks.
    @ObservationIgnored private(set) var nextActionInputsVersion: UInt = 0

    /// True when any Next Action deadline is anchored relative to `lastFetchTime`
    /// (regenerating bar `fulltime`, relative-only travel `timeLeft`, or active City Bank timer).
    private var hasRelativeScheduleDeadlines: Bool {
        if let bars = data?.bars {
            for bar in [bars.energy, bars.nerve, bars.happy, bars.life] {
                if bar.current < bar.maximum, let full = bar.fulltime, full > 0 {
                    return true
                }
            }
        }
        if let travel = data?.travel, travel.isTraveling,
           !(travel.timestamp.map { $0 > 0 } ?? false),
           let timeLeft = travel.timeLeft, timeLeft > 0 {
            return true
        }
        if let money = moneyData,
           money.cityBankAmount > 0,
           let timeLeft = money.cityBankTimeLeft, timeLeft > 0 {
            return true
        }
        return false
    }
}
