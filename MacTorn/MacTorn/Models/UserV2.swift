import Foundation

// MARK: - Organized Crime 2.0 (player's own OC via v2 /user?selections=organizedcrime)
//
// Torn migrated every faction to Organized Crimes 2.0 (~Feb 2025). The old v1
// `faction/?selections=crimes` selection now only returns frozen OC-1.0 history (0 active) and its
// `initiated` field flipped from Bool to Int, so the player's own current OC is read from the v2
// endpoint instead. Shape verified against a live API response 2026-07-03.
struct OrganizedCrime2: Codable, Equatable, Identifiable {
    let id: Int
    let name: String
    let difficulty: Int?
    let status: String?          // e.g. "Planning", "Recruiting", "Successful"
    let createdAt: Int?
    let readyAt: Int?            // epoch when the OC becomes executable
    let expiredAt: Int?
    let executedAt: Int?
    let slots: [OCSlot]?

    enum CodingKeys: String, CodingKey {
        case id, name, difficulty, status, slots
        case createdAt = "created_at"
        case readyAt = "ready_at"
        case expiredAt = "expired_at"
        case executedAt = "executed_at"
    }

    init(id: Int, name: String, difficulty: Int? = nil, status: String? = nil,
         createdAt: Int? = nil, readyAt: Int? = nil, expiredAt: Int? = nil,
         executedAt: Int? = nil, slots: [OCSlot]? = nil) {
        self.id = id; self.name = name; self.difficulty = difficulty; self.status = status
        self.createdAt = createdAt; self.readyAt = readyAt; self.expiredAt = expiredAt
        self.executedAt = executedAt; self.slots = slots
    }

    /// True once the OC has reached its ready time and hasn't been executed yet.
    /// `readyAt` is an absolute **server** timestamp, so `now` must be Torn's now
    /// (`AppState.serverNow`).
    func isReady(at now: Date) -> Bool {
        guard executedAt == nil, let readyAt, readyAt > 0 else { return false }
        return readyAt <= Int(now.timeIntervalSince1970)
    }

    var filledSlots: Int { slots?.filter { $0.user != nil }.count ?? 0 }
    var totalSlots: Int { slots?.count ?? 0 }

    /// The signed-in player's assigned slot, if they hold one.
    func mySlot(playerId: Int) -> OCSlot? {
        slots?.first { $0.user?.id == playerId }
    }

    /// The signed-in player's progress (0–100) in their slot, if they hold one.
    func myProgress(playerId: Int) -> Double? {
        mySlot(playerId: playerId)?.user?.progress
    }

    /// The signed-in player's missing item requirement when their slot requires an item
    /// that is not currently available (`isAvailable == false`).
    func missingItemRequirement(playerId: Int) -> OCItemRequirement? {
        guard let requirement = mySlot(playerId: playerId)?.itemRequirement,
              requirement.isAvailable == false else {
            return nil
        }
        return requirement
    }
}

struct OCItemRequirement: Codable, Equatable, Sendable {
    let id: Int?
    let isReusable: Bool?
    let isAvailable: Bool?

    enum CodingKeys: String, CodingKey {
        case id
        case isReusable = "is_reusable"
        case isAvailable = "is_available"
    }

    init(id: Int? = nil, isReusable: Bool? = nil, isAvailable: Bool? = nil) {
        self.id = id
        self.isReusable = isReusable
        self.isAvailable = isAvailable
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try? container.decodeIfPresent(Int.self, forKey: .id)
        isReusable = try? container.decodeIfPresent(Bool.self, forKey: .isReusable)
        isAvailable = try? container.decodeIfPresent(Bool.self, forKey: .isAvailable)
    }

    /// Human-readable consumption label ("Reusable" or "Consumed") when known.
    var usageLabel: String? {
        guard let isReusable else { return nil }
        return isReusable ? "Reusable" : "Consumed"
    }

    /// Human-readable item name with optional consumption label (e.g. "Lockpick (Consumed)").
    func displayLabel(itemName: (Int) -> String) -> String {
        let name = id.flatMap { $0 > 0 ? itemName($0) : nil } ?? "Required item"
        if let usage = usageLabel {
            return "\(name) (\(usage))"
        }
        return name
    }
}

struct OCSlot: Codable, Equatable {
    let position: String?
    let checkpointPassRate: Int?
    let user: OCSlotUser?
    let itemRequirement: OCItemRequirement?

    enum CodingKeys: String, CodingKey {
        case position, user
        case checkpointPassRate = "checkpoint_pass_rate"
        case itemRequirement = "item_requirement"
    }

    init(
        position: String? = nil,
        checkpointPassRate: Int? = nil,
        user: OCSlotUser? = nil,
        itemRequirement: OCItemRequirement? = nil
    ) {
        self.position = position
        self.checkpointPassRate = checkpointPassRate
        self.user = user
        self.itemRequirement = itemRequirement
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        position = try container.decodeIfPresent(String.self, forKey: .position)
        checkpointPassRate = try container.decodeIfPresent(Int.self, forKey: .checkpointPassRate)
        user = try container.decodeIfPresent(OCSlotUser.self, forKey: .user)
        itemRequirement = try? container.decodeIfPresent(OCItemRequirement.self, forKey: .itemRequirement)
    }
}

struct OCSlotUser: Codable, Equatable {
    let id: Int?
    let progress: Double?
    let joinedAt: Int?

    enum CodingKeys: String, CodingKey {
        case id, progress
        case joinedAt = "joined_at"
    }

    init(id: Int? = nil, progress: Double? = nil, joinedAt: Int? = nil) {
        self.id = id; self.progress = progress; self.joinedAt = joinedAt
    }
}

// MARK: - Daily Refills (v2 /user?selections=refills)
struct Refills: Codable, Equatable {
    let energy: Bool
    let nerve: Bool
    let token: Bool
    let specialCount: Int?

    enum CodingKeys: String, CodingKey {
        case energy, nerve, token
        case specialCount = "special_count"
    }

    init(energy: Bool = false, nerve: Bool = false, token: Bool = false, specialCount: Int? = nil) {
        self.energy = energy; self.nerve = nerve; self.token = token; self.specialCount = specialCount
    }

    /// Refills the player hasn't claimed yet today (the actionable nudge).
    var unclaimed: [String] {
        var out: [String] = []
        if !energy { out.append("Energy") }
        if !nerve { out.append("Nerve") }
        if !token { out.append("Token") }
        return out
    }
}

// MARK: - Notification counters (v2 /user?selections=notifications)

/// The four counters Torn's own header badges are built from.
///
/// The cheap way to know something is waiting: point-in-time, costs no rows, needs only a
/// Minimal-access key and rides the poll MacTorn already makes. The row-based `messages` selection
/// spends rows against the 50,000-a-day-per-category cap for the same single integer. Also carries
/// pending awards and an active competition.
struct TornNotifications: Codable, Equatable, Sendable {
    let messages: Int
    let events: Int
    let awards: Int
    let competition: Int

    init(messages: Int = 0, events: Int = 0, awards: Int = 0, competition: Int = 0) {
        self.messages = messages
        self.events = events
        self.awards = awards
        self.competition = competition
    }

    var total: Int { messages + events + awards + competition }
    var hasAny: Bool { total > 0 }
}

// MARK: - Virus programming (v2 /user/virus)

/// A virus being written, and the instant it finishes.
///
/// `nil` at the response level means no virus is being programmed. Torn gives an absolute
/// Unix timestamp rather than a duration, so the countdown is derived locally and the
/// endpoint only needs re-reading when it lapses — see `AppState.fetchVirusIfNeeded`.
struct VirusProgramming: Codable, Equatable, Sendable {
    let itemID: Int
    let name: String
    /// Absolute Unix timestamp the virus is finished at.
    let until: Int

    init(itemID: Int, name: String, until: Int) {
        self.itemID = itemID
        self.name = name
        self.until = until
    }

    private enum CodingKeys: String, CodingKey { case item, until }
    private enum ItemKeys: String, CodingKey { case id, name }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let item = try container.nestedContainer(keyedBy: ItemKeys.self, forKey: .item)
        itemID = try item.decode(Int.self, forKey: .id)
        name = try item.decode(String.self, forKey: .name)
        until = try container.decode(Int.self, forKey: .until)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        var item = container.nestedContainer(keyedBy: ItemKeys.self, forKey: .item)
        try item.encode(itemID, forKey: .id)
        try item.encode(name, forKey: .name)
        try container.encode(until, forKey: .until)
    }

    /// Seconds left, measured against the Torn-side clock the caller supplies. Never negative: a
    /// finished virus reads as zero.
    func secondsRemaining(at serverNow: Date) -> Int {
        NumericSafety.secondsRemaining(until: until, at: serverNow)
    }

    func isReady(at serverNow: Date) -> Bool { Int(serverNow.timeIntervalSince1970) >= until }
}

// MARK: - Racing (v2 /user/races)

/// An active Torn race the player is currently participating in.
struct ActiveRace: Codable, Equatable, Sendable {
    let id: Int
    let title: String?
    /// Absolute Unix timestamp when the race finishes (`schedule.end`), if known.
    let finishesAt: Int?

    init(id: Int, title: String? = nil, finishesAt: Int? = nil) {
        self.id = id
        self.title = title
        self.finishesAt = finishesAt
    }

    /// Seconds left, measured against the Torn-side clock the caller supplies. Never negative.
    func secondsRemaining(at serverNow: Date) -> Int {
        guard let finishesAt, finishesAt > 0 else { return 0 }
        return NumericSafety.secondsRemaining(until: finishesAt, at: serverNow)
    }

    /// True once a known finish timestamp has been reached on the server clock.
    func hasFinished(at serverNow: Date) -> Bool {
        guard let finishesAt, finishesAt > 0 else { return false }
        return Int(serverNow.timeIntervalSince1970) >= finishesAt
    }
}

/// Snapshot of the player's current racing state from `/v2/user/races`.
/// `nil` on `PlayerState` means racing has not been fetched (or the key lacks access);
/// a non-nil value with `activeRace == nil` means the player is idle (not in a race).
struct RacingStatus: Codable, Equatable, Sendable {
    let activeRace: ActiveRace?

    init(activeRace: ActiveRace? = nil) {
        self.activeRace = activeRace
    }

    var isIdle: Bool { activeRace == nil }

    /// Whether the player is idle at `serverNow` (no active race, or the known finish time has passed).
    func isIdle(at serverNow: Date) -> Bool {
        guard let activeRace else { return true }
        return activeRace.hasFinished(at: serverNow)
    }
}

// MARK: - Missions (v2 /user/missions)

/// A single Torn mission contract offered by a mission giver (e.g. Duke).
struct MissionContract: Codable, Equatable, Sendable {
    let title: String
    let difficulty: String?
    let status: String
    let createdAt: Int?
    let startedAt: Int?
    let expiresAt: Int?
    let completedAt: Int?

    enum CodingKeys: String, CodingKey {
        case title, difficulty, status
        case createdAt = "created_at"
        case startedAt = "started_at"
        case expiresAt = "expires_at"
        case completedAt = "completed_at"
    }

    init(
        title: String,
        difficulty: String? = nil,
        status: String,
        createdAt: Int? = nil,
        startedAt: Int? = nil,
        expiresAt: Int? = nil,
        completedAt: Int? = nil
    ) {
        self.title = title
        self.difficulty = difficulty
        self.status = status
        self.createdAt = createdAt
        self.startedAt = startedAt
        self.expiresAt = expiresAt
        self.completedAt = completedAt
    }

    var normalizedStatus: String { status.lowercased() }
    var isAccepted: Bool { normalizedStatus == "accepted" }
    var isAvailable: Bool { normalizedStatus == "available" }
    var isOpen: Bool { isAccepted || isAvailable }
}

/// A Torn mission giver and their contracts from `/v2/user/missions`.
struct MissionGiver: Codable, Equatable, Identifiable, Sendable {
    let id: Int
    let name: String
    let contracts: [MissionContract]

    init(id: Int, name: String, contracts: [MissionContract] = []) {
        self.id = id
        self.name = name
        self.contracts = contracts
    }

    /// Open contracts (`Available` or `Accepted`) that count toward Torn's per-giver cap.
    var openContracts: [MissionContract] {
        contracts.filter(\.isOpen)
    }

    var isAtContractLimit: Bool {
        openContracts.count >= UserMissions.maxContractsPerGiver
    }
}

/// Optional item/ammo metadata nested inside a Mission Reward offer.
struct MissionRewardDetails: Codable, Equatable, Sendable {
    let id: Int?
    let name: String?
    let amount: Int?

    init(id: Int? = nil, name: String? = nil, amount: Int? = nil) {
        self.id = id
        self.name = name
        self.amount = amount
    }
}

/// A Mission Reward item currently available in the mission reward shop.
struct MissionReward: Codable, Equatable, Sendable {
    let type: String?
    let details: MissionRewardDetails?
    let cost: Int?
    let expiresAt: Int?

    enum CodingKeys: String, CodingKey {
        case type, details, cost
        case expiresAt = "expires_at"
    }

    init(
        type: String? = nil,
        details: MissionRewardDetails? = nil,
        cost: Int? = nil,
        expiresAt: Int? = nil
    ) {
        self.type = type
        self.details = details
        self.cost = cost
        self.expiresAt = expiresAt
    }

    var displayName: String {
        if let name = details?.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        if let type = type?.trimmingCharacters(in: .whitespacesAndNewlines), !type.isEmpty {
            return type
        }
        return "Mission Reward"
    }

    /// Stable identifier for alert deduplication across refreshes.
    var dedupID: String {
        if let itemID = details?.id {
            return "item.\(itemID)"
        }
        return "\(type ?? "reward").\(displayName)"
    }
}

/// Snapshot of the player's missions from `/v2/user/missions`.
struct UserMissions: Codable, Equatable, Sendable {
    /// Maximum open (`Available` + `Accepted`) contracts a mission giver holds before
    /// stopping new daily contract offers.
    static let maxContractsPerGiver = 3
    /// Window (24 hours) in which an expiring Mission Reward surfaces in Ready now and alerts.
    static let rewardExpiryWindowSeconds = 86_400
    /// Threshold (6 hours) below which a mission countdown row uses `.alert` tone.
    static let urgentExpiryThresholdSeconds = 21_600

    let credits: Int
    let givers: [MissionGiver]
    let rewards: [MissionReward]

    init(credits: Int = 0, givers: [MissionGiver] = [], rewards: [MissionReward] = []) {
        self.credits = credits
        self.givers = givers
        self.rewards = rewards
    }

    /// Active accepted contracts with a future `expiresAt`, sorted soonest first.
    func acceptedContracts(at nowUnix: Int) -> [(giver: MissionGiver, contract: MissionContract, expiresAt: Int)] {
        givers.flatMap { giver in
            giver.contracts.compactMap { contract -> (giver: MissionGiver, contract: MissionContract, expiresAt: Int)? in
                guard contract.isAccepted, let expiresAt = contract.expiresAt, expiresAt > nowUnix else {
                    return nil
                }
                return (giver: giver, contract: contract, expiresAt: expiresAt)
            }
        }.sorted { lhs, rhs in
            if lhs.expiresAt != rhs.expiresAt { return lhs.expiresAt < rhs.expiresAt }
            if lhs.giver.id != rhs.giver.id { return lhs.giver.id < rhs.giver.id }
            return lhs.contract.title < rhs.contract.title
        }
    }

    /// Soonest accepted contract still counting down at `nowUnix`.
    func soonestAcceptedContract(at nowUnix: Int) -> (giver: MissionGiver, contract: MissionContract, expiresAt: Int)? {
        acceptedContracts(at: nowUnix).first
    }

    /// Givers that have reached the open contract limit (`>= 3`).
    var giversAtContractLimit: [MissionGiver] {
        givers.filter(\.isAtContractLimit)
    }

    /// Mission Rewards expiring within `within` seconds of `nowUnix`, sorted soonest first.
    func expiringRewards(at nowUnix: Int, within seconds: Int = UserMissions.rewardExpiryWindowSeconds) -> [(reward: MissionReward, expiresAt: Int)] {
        rewards.compactMap { reward -> (reward: MissionReward, expiresAt: Int)? in
            guard let expiresAt = reward.expiresAt,
                  expiresAt > nowUnix,
                  expiresAt - nowUnix <= seconds else {
                return nil
            }
            return (reward: reward, expiresAt: expiresAt)
        }.sorted { lhs, rhs in
            if lhs.expiresAt != rhs.expiresAt { return lhs.expiresAt < rhs.expiresAt }
            return lhs.reward.dedupID < rhs.reward.dedupID
        }
    }

    /// Structured summary of why the `Missions` ready action is active at a given timestamp.
    struct ReadyReasons: Equatable, Sendable {
        struct ExpiringReward: Equatable, Sendable {
            let reward: MissionReward
            let expiresAt: Int
        }

        let giversAtContractLimit: [MissionGiver]
        let expiringRewards: [ExpiringReward]

        var isEmpty: Bool {
            giversAtContractLimit.isEmpty && expiringRewards.isEmpty
        }
    }

    /// Computes structured ready reasons at `nowUnix` (givers at contract limit and Mission
    /// Rewards expiring within 24 hours).
    func readyReasons(at nowUnix: Int) -> ReadyReasons {
        ReadyReasons(
            giversAtContractLimit: giversAtContractLimit,
            expiringRewards: expiringRewards(at: nowUnix).map {
                ReadyReasons.ExpiringReward(reward: $0.reward, expiresAt: $0.expiresAt)
            }
        )
    }

    /// True when the `Missions` ready button should appear in Ready now (giver at contract
    /// limit or a Mission Reward expiring within 24 hours).
    func isReadyForAction(at nowUnix: Int) -> Bool {
        !readyReasons(at: nowUnix).isEmpty
    }

    /// Stable epoch key representing any accepted contract or reward whose known expiry
    /// timestamp has passed (`<= nowUnix`), used to trigger a single immediate re-poll.
    func expiredEpoch(at nowUnix: Int) -> String? {
        var passedTimestamps: [Int] = []
        for giver in givers {
            for contract in giver.contracts where contract.isAccepted {
                if let expiresAt = contract.expiresAt, expiresAt > 0, expiresAt <= nowUnix {
                    passedTimestamps.append(expiresAt)
                }
            }
        }
        for reward in rewards {
            if let expiresAt = reward.expiresAt, expiresAt > 0, expiresAt <= nowUnix {
                passedTimestamps.append(expiresAt)
            }
        }
        guard !passedTimestamps.isEmpty else { return nil }
        return passedTimestamps.sorted().map(String.init).joined(separator: ",")
    }
}

// MARK: - Education (v2 /user?selections=education)
struct EducationStatus: Codable, Equatable {
    let complete: [Int]
    let current: CurrentEducation?

    init(complete: [Int] = [], current: CurrentEducation? = nil) {
        self.complete = complete; self.current = current
    }
}

struct CurrentEducation: Codable, Equatable {
    let id: Int?
    let until: Int?   // epoch when the current course completes
}

// MARK: - Bounty (v2 /user?selections=bounties)
struct Bounty: Codable, Equatable, Identifiable {
    let targetId: Int
    let targetName: String?
    let targetLevel: Int?
    let listerId: Int?
    let listerName: String?     // null when the bounty is anonymous
    let reward: Int
    let reason: String?
    let quantity: Int?
    let isAnonymous: Bool?
    let validUntil: Int?

    // The payload has no stable per-bounty id; a composite key is enough to
    // de-dup "bounty on you" notifications across polls.
    var id: String { "\(targetId)-\(reward)-\(listerId ?? 0)-\(validUntil ?? 0)" }

    enum CodingKeys: String, CodingKey {
        case targetId = "target_id"
        case targetName = "target_name"
        case targetLevel = "target_level"
        case listerId = "lister_id"
        case listerName = "lister_name"
        case reward, reason, quantity
        case isAnonymous = "is_anonymous"
        case validUntil = "valid_until"
    }
}

// MARK: - Personal Drug Stats & Switzerland Rehab Estimator (v2 /user/personalstats?cat=drugs)

/// Cumulative drug usage and Switzerland rehabilitation history from `/v2/user/personalstats?cat=drugs`.
struct PersonalDrugStats: Codable, Equatable, Sendable {
    let rehabilitations: Int
    let rehabilitationFees: Int
    let xanax: Int
    let overdoses: Int

    init(
        rehabilitations: Int = 0,
        rehabilitationFees: Int = 0,
        xanax: Int = 0,
        overdoses: Int = 0
    ) {
        self.rehabilitations = max(0, rehabilitations)
        self.rehabilitationFees = max(0, rehabilitationFees)
        self.xanax = max(0, xanax)
        self.overdoses = max(0, overdoses)
    }
}

/// Safe Switzerland rehabilitation counts and fee estimate computed from live Switzerland
/// slider availability and cumulative lifetime rehabs.
struct SafeRehabPlan: Equatable, Sendable {
    /// Live maximum number of rehab sessions currently offered on Torn's Switzerland rehab slider.
    let totalAvailable: Int
    /// Recommended sessions to take now (`totalAvailable - leaveRehabs`).
    let recommendedRehabs: Int
    /// Sessions to leave un-rehabbed so daily addiction decay at 03:30 TCT clears the remainder
    /// without paying for an inefficient partial session.
    let leaveRehabs: Int
    /// Estimated total Switzerland rehab fee in dollars (`recommendedRehabs * $250,000`).
    let estimatedFee: Int
    /// Cumulative lifetime rehabilitations used for the effectiveness decay calculation.
    let lifetimeRehabs: Int

    /// Compact summary (e.g. `"Take 3 · Leave 1"` or `"Wait · Leave 1"`).
    var safeRehabsLabel: String {
        if recommendedRehabs == 0, leaveRehabs > 0 {
            return "Wait · Leave \(leaveRehabs)"
        }
        if leaveRehabs > 0 {
            return "Take \(recommendedRehabs) · Leave \(leaveRehabs)"
        }
        return "Take \(recommendedRehabs)"
    }
}

/// Combined personal addiction indicator, optional personal drug stats, and optional live-slider
/// Switzerland safe-rehab plan.
struct RehabEstimate: Equatable, Sendable {
    enum Source: Equatable, Sendable {
        /// Company effectiveness addiction penalty from the company roster (e.g. `-8`).
        /// Note: subject to faction/education/job modifiers, not raw internal addiction points.
        case companyPenalty(Int)
        /// Battle-stat addiction penalty tier parsed from `icon57`–`icon61`.
        /// Note: subject to modifiers, not raw internal addiction points.
        case statusIcon(AddictionTier)
    }

    let source: Source
    /// Cumulative drug stats from `/v2/user/personalstats?cat=drugs` when available.
    let personalDrugStats: PersonalDrugStats?
    /// Safe rehab recommendation computed only when BOTH `personalDrugStats` and a live
    /// Switzerland rehab slider maximum are available; `nil` for partial API-only data.
    let safePlan: SafeRehabPlan?

    var isCompanyPenalty: Bool {
        if case .companyPenalty = source { return true }
        return false
    }

    var addictionDisplayLabel: String {
        switch source {
        case .companyPenalty(let penalty):
            let magnitude = abs(min(0, penalty))
            return "-\(magnitude) company penalty"
        case .statusIcon(let tier):
            return tier.displayLabel
        }
    }

    var sourceDetailPrefix: String {
        switch source {
        case .companyPenalty:
            return "Company effectiveness penalty (with modifiers)"
        case .statusIcon:
            return "Battle-stat penalty icon (with modifiers)"
        }
    }
}

/// Pure Switzerland rehabilitation estimator derived from documented Torn game mechanics:
/// - Fixed Switzerland rehab fee of `$250,000` per session.
/// - Natural daily addiction decay at `03:30 TCT` (https://wiki.torn.com/wiki/Drugs).
/// - Diminishing per-rehab effectiveness with cumulative lifetime rehabs (`1 / (1 + R / 1000)`),
///   which increases the number of sessions left for daily decay as lifetime rehabs grow.
/// - Exact safe rehab counts and trip fees require a live Switzerland slider maximum and are
///   never inferred from partial API-only penalty indicators.
enum RehabEstimator {
    /// Torn's fixed Switzerland rehabilitation cost per session.
    static let sessionFee = 250_000
    /// Daily natural drug addiction decay time per the official Torn wiki.
    static let dailyDecayTimeLabel = "03:30 TCT"
    /// Lifetime rehab count scale over which per-rehab effectiveness halves (`1 / (1 + R / 1000)`).
    static let decayScale = 1_000

    /// Number of rehab sessions to leave un-rehabbed for daily `03:30 TCT` addiction decay
    /// given a player's cumulative lifetime rehab count.
    ///
    /// Under inverse-linear rehab effectiveness degradation `E(R) = 1 / (1 + R / 1000)`,
    /// matching 1 base-rehab's worth of decay buffer requires `1 + R / 1000` sessions
    /// (e.g. 1 at 0–999 rehabs, 2 at 1,000, 6 at 5,000, 11 at 10,000, 26 at 25,000).
    static func recommendedLeaveCount(lifetimeRehabs: Int) -> Int {
        let rehabs = max(0, lifetimeRehabs)
        return 1 + (rehabs / decayScale)
    }

    /// Computes safe Switzerland rehab counts and `$250,000` fee estimates from a live
    /// Switzerland slider maximum and cumulative lifetime rehab count.
    static func calculateSafeRehabs(
        liveSliderMax: Int,
        lifetimeRehabs: Int
    ) -> SafeRehabPlan {
        let rehabs = max(0, lifetimeRehabs)
        guard liveSliderMax > 0 else {
            return SafeRehabPlan(
                totalAvailable: 0,
                recommendedRehabs: 0,
                leaveRehabs: 0,
                estimatedFee: 0,
                lifetimeRehabs: rehabs
            )
        }

        let targetLeave = recommendedLeaveCount(lifetimeRehabs: rehabs)
        let leaveRehabs = min(liveSliderMax, targetLeave)
        let recommendedRehabs = max(0, liveSliderMax - leaveRehabs)
        let (fee, overflow) = recommendedRehabs.multipliedReportingOverflow(by: sessionFee)
        let estimatedFee = overflow ? Int.max : fee

        return SafeRehabPlan(
            totalAvailable: liveSliderMax,
            recommendedRehabs: recommendedRehabs,
            leaveRehabs: leaveRehabs,
            estimatedFee: estimatedFee,
            lifetimeRehabs: rehabs
        )
    }

    /// Resolves the active addiction indicator (preferring company effectiveness penalty over
    /// status-icon battle-stat penalty tiers) and attaches a `SafeRehabPlan` ONLY when both
    /// `personalDrugStats` and a positive `liveSliderMax` are provided.
    /// Returns `nil` when there is no active addiction indicator.
    static func estimate(
        companyAddictionPenalty: Int? = nil,
        addictionTier: AddictionTier? = nil,
        personalDrugStats: PersonalDrugStats? = nil,
        liveSliderMax: Int? = nil
    ) -> RehabEstimate? {
        let source: RehabEstimate.Source

        if let penalty = companyAddictionPenalty {
            let magnitude = abs(min(0, penalty))
            if magnitude > 0 {
                source = .companyPenalty(-magnitude)
            } else if let tier = addictionTier {
                source = .statusIcon(tier)
            } else {
                return nil
            }
        } else if let tier = addictionTier {
            source = .statusIcon(tier)
        } else {
            return nil
        }

        let safePlan: SafeRehabPlan?
        if let stats = personalDrugStats, let sliderMax = liveSliderMax, sliderMax > 0 {
            safePlan = calculateSafeRehabs(
                liveSliderMax: sliderMax,
                lifetimeRehabs: stats.rehabilitations
            )
        } else {
            safePlan = nil
        }

        return RehabEstimate(
            source: source,
            personalDrugStats: personalDrugStats,
            safePlan: safePlan
        )
    }
}

