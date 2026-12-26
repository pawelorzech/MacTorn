import Foundation

// MARK: - Company Type Catalog

/// Maps Torn's numeric `company_type` IDs to their display names.
enum CompanyTypeCatalog {
    static let namesByID: [Int: String] = [
        1: "Hair Salon",
        2: "Law Firm",
        3: "Flower Shop",
        4: "Car Dealership",
        5: "Clothing Store",
        6: "Gun Shop",
        7: "Game Shop",
        8: "Candle Shop",
        9: "Toy Shop",
        10: "Adult Novelties",
        11: "Cyber Cafe",
        12: "Grocery Store",
        13: "Theater",
        14: "Sweet Shop",
        15: "Cruise Line Agency",
        16: "Television Network",
        18: "Zoo",
        19: "Firework Stand",
        20: "Property Broker",
        21: "Furniture Store",
        22: "Gas Station",
        23: "Music Store",
        24: "Nightclub",
        25: "Pub",
        26: "Gents Strip Club",
        27: "Restaurant",
        28: "Oil Rig",
        29: "Fitness Center",
        30: "Mechanic Shop",
        31: "Amusement Park",
        32: "Lingerie Store",
        33: "Meat Warehouse",
        34: "Farm",
        35: "Software Corporation",
        36: "Ladies Strip Club",
        37: "Private Security Firm",
        38: "Mining Corporation",
        39: "Detective Agency",
        40: "Logistics Management",
    ]

    static func name(for id: Int) -> String? {
        namesByID[id]
    }
}

// MARK: - Job Points (`v2 /user/jobpoints`)

struct CompanyJobPointsEntry: Equatable, Identifiable, Sendable {
    let companyTypeId: Int
    let companyTypeName: String
    let points: Int

    var id: Int { companyTypeId }
}

struct UserJobPoints: Equatable, Sendable {
    let jobs: [String: Int]
    let companies: [CompanyJobPointsEntry]

    init(jobs: [String: Int] = [:], companies: [CompanyJobPointsEntry] = []) {
        self.jobs = jobs
        self.companies = companies
    }

    /// Job points for the given Torn company type ID (or matching company type name).
    func points(forCompanyType companyType: Int?, companyTypeName: String? = nil) -> Int? {
        if let companyType, let match = companies.first(where: { $0.companyTypeId == companyType }) {
            return match.points
        }
        if let companyTypeName {
            if let match = companies.first(where: {
                $0.companyTypeName.caseInsensitiveCompare(companyTypeName) == .orderedSame
            }) {
                return match.points
            }
        }
        return nil
    }
}

struct JobPointsResponse: Decodable, Sendable {
    let jobpoints: UserJobPoints

    private enum RootKeys: String, CodingKey {
        case jobpoints
    }

    private enum PayloadKeys: String, CodingKey {
        case jobs
        case companies
    }

    private struct V2CompanyEntry: Decodable {
        let company: CompanyRef
        let points: Int

        struct CompanyRef: Decodable {
            let id: Int
            let name: String
        }
    }

    init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: RootKeys.self)
        let container = try root.nestedContainer(keyedBy: PayloadKeys.self, forKey: .jobpoints)
        let jobs = try container.decodeIfPresent([String: Int].self, forKey: .jobs) ?? [:]
        let v2List = try container.decodeIfPresent([V2CompanyEntry].self, forKey: .companies) ?? []
        let entries = v2List.map {
            CompanyJobPointsEntry(
                companyTypeId: $0.company.id,
                companyTypeName: $0.company.name.sanitizedForDisplay(),
                points: max(0, $0.points)
            )
        }

        self.jobpoints = UserJobPoints(jobs: jobs, companies: entries)
    }
}

// MARK: - Work Stats (`v2 /user/workstats`)

struct UserWorkStats: Codable, Equatable, Sendable {
    let manualLabor: Int
    let intelligence: Int
    let endurance: Int

    init(manualLabor: Int, intelligence: Int, endurance: Int) {
        self.manualLabor = max(0, manualLabor)
        self.intelligence = max(0, intelligence)
        self.endurance = max(0, endurance)
    }

    enum CodingKeys: String, CodingKey {
        case manualLabor = "manual_labor"
        case intelligence
        case endurance
    }

    var total: Int {
        manualLabor + intelligence + endurance
    }

    /// Compact representation for tight 3-column stat rows (e.g. `62.4k`, `1.2M`, `850`).
    static func formatCompact(_ value: Int) -> String {
        let clamped = max(0, value)
        if clamped >= 1_000_000 {
            return String(format: "%.1fM", Double(clamped) / 1_000_000.0)
        }
        if clamped >= 1_000 {
            return String(format: "%.1fk", Double(clamped) / 1_000.0)
        }
        return TornFormatter.formatNumber(clamped)
    }
}

struct WorkStatsResponse: Decodable, Sendable {
    let workstats: UserWorkStats

    private enum RootKeys: String, CodingKey {
        case workstats
        case manualLabor = "manual_labor"
        case intelligence
        case endurance
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: RootKeys.self)
        if let nested = try container.decodeIfPresent(UserWorkStats.self, forKey: .workstats) {
            workstats = nested
        } else {
            let man = try container.decode(Int.self, forKey: .manualLabor)
            let intStat = try container.decode(Int.self, forKey: .intelligence)
            let end = try container.decode(Int.self, forKey: .endurance)
            workstats = UserWorkStats(manualLabor: man, intelligence: intStat, endurance: end)
        }
    }
}

// MARK: - Company Profile (`v2 /company/profile`)

struct CompanyProfile: Equatable, Sendable {
    let id: Int
    let name: String
    let companyType: Int
    private let rawCompanyTypeName: String?
    let rating: Int
    let directorId: Int
    let employeesHired: Int
    let employeesCapacity: Int
    let dailyIncome: Int
    let dailyCustomers: Int
    let weeklyIncome: Int
    let weeklyCustomers: Int
    let daysOld: Int

    init(
        id: Int,
        name: String,
        companyType: Int,
        companyTypeName: String? = nil,
        rating: Int,
        directorId: Int,
        employeesHired: Int,
        employeesCapacity: Int,
        dailyIncome: Int,
        dailyCustomers: Int,
        weeklyIncome: Int,
        weeklyCustomers: Int,
        daysOld: Int
    ) {
        self.id = id
        self.name = name
        self.companyType = companyType
        self.rawCompanyTypeName = companyTypeName
        self.rating = rating
        self.directorId = directorId
        self.employeesHired = employeesHired
        self.employeesCapacity = employeesCapacity
        self.dailyIncome = dailyIncome
        self.dailyCustomers = dailyCustomers
        self.weeklyIncome = weeklyIncome
        self.weeklyCustomers = weeklyCustomers
        self.daysOld = daysOld
    }

    var companyTypeName: String? {
        if let rawCompanyTypeName, !rawCompanyTypeName.isEmpty {
            return rawCompanyTypeName
        }
        return CompanyTypeCatalog.name(for: companyType)
    }
}

struct CompanyProfileResponse: Decodable, Sendable {
    let company: CompanyProfile

    private enum RootKeys: String, CodingKey {
        case profile
    }

    private struct RawProfile: Decodable {
        let id: Int
        let name: String
        let daysOld: Int
        let type: RawType
        let rating: Int
        let director: RawDirector
        let employees: RawEmployees
        let income: RawMetrics
        let customers: RawMetrics

        struct RawType: Decodable {
            let id: Int
            let name: String
        }

        struct RawDirector: Decodable {
            let id: Int
        }

        struct RawEmployees: Decodable {
            let hired: Int
            let capacity: Int
        }

        struct RawMetrics: Decodable {
            let daily: Int
            let weekly: Int
        }

        enum CodingKeys: String, CodingKey {
            case id, name, type, rating, director, employees, income, customers
            case daysOld = "days_old"
        }
    }

    init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: RootKeys.self)
        let raw = try root.decode(RawProfile.self, forKey: .profile)

        self.company = CompanyProfile(
            id: raw.id,
            name: raw.name.strippedHTMLAndDecodedEntities.sanitizedForDisplay(),
            companyType: raw.type.id,
            companyTypeName: raw.type.name.strippedHTMLAndDecodedEntities.sanitizedForDisplay(),
            rating: max(0, raw.rating),
            directorId: raw.director.id,
            employeesHired: max(0, raw.employees.hired),
            employeesCapacity: max(0, raw.employees.capacity),
            dailyIncome: max(0, raw.income.daily),
            dailyCustomers: max(0, raw.customers.daily),
            weeklyIncome: max(0, raw.income.weekly),
            weeklyCustomers: max(0, raw.customers.weekly),
            daysOld: max(0, raw.daysOld)
        )
    }
}

// MARK: - Company Employees (`v2 /company/employees`)

struct CompanyEmployee: Equatable, Identifiable, Sendable {
    let id: Int
    let name: String
    let position: String
    let daysInCompany: Int
    let wage: Int
    let effectivenessTotal: Int?
    /// Negative integer representing addiction penalty (e.g. `-8`, `-12`), or `0`.
    let addictionPenalty: Int
    let inactivityPenalty: Int
    let lastActionTimestamp: Int?
    let lastActionStatus: String?
    let lastActionRelative: String?

    /// Absolute magnitude of addiction penalty (e.g. `-8` -> `8`).
    var addictionMagnitude: Int {
        abs(min(0, addictionPenalty))
    }

    /// Whole days since `lastActionTimestamp` relative to `now`, or `0` if unavailable.
    func inactiveDays(at now: Date) -> Int {
        guard let lastActionTimestamp, lastActionTimestamp > 0 else { return 0 }
        let elapsed = Int(now.timeIntervalSince1970) - lastActionTimestamp
        guard elapsed > 0 else { return 0 }
        return elapsed / 86_400
    }
}

struct CompanyEmployeesResponse: Decodable, Sendable {
    let employees: [CompanyEmployee]

    private enum RootKeys: String, CodingKey {
        case employees
    }

    private struct RawEmployee: Decodable {
        let id: Int
        let name: String
        let position: RawPosition
        let daysInCompany: Int
        let wage: Int?
        let effectiveness: RawEffectiveness?
        let lastAction: RawLastAction

        struct RawPosition: Decodable {
            let id: Int
            let name: String
        }

        struct RawEffectiveness: Decodable {
            let total: Int?
            let addiction: Int?
            let inactivity: Int?
        }

        struct RawLastAction: Decodable {
            let status: String
            let timestamp: Int
            let relative: String
        }

        enum CodingKeys: String, CodingKey {
            case id, name, position, wage, effectiveness
            case daysInCompany = "days_in_company"
            case lastAction = "last_action"
        }

        func materialize() -> CompanyEmployee {
            let resolvedName = name
                .strippedHTMLAndDecodedEntities
                .sanitizedForDisplay()
            let resolvedPosition = position.name
                .strippedHTMLAndDecodedEntities
                .sanitizedForDisplay()
            return CompanyEmployee(
                id: id,
                name: resolvedName,
                position: resolvedPosition,
                daysInCompany: max(0, daysInCompany),
                wage: max(0, wage ?? 0),
                effectivenessTotal: effectiveness?.total,
                addictionPenalty: effectiveness?.addiction ?? 0,
                inactivityPenalty: effectiveness?.inactivity ?? 0,
                lastActionTimestamp: lastAction.timestamp,
                lastActionStatus: lastAction.status.sanitizedForDisplay(),
                lastActionRelative: lastAction.relative.sanitizedForDisplay()
            )
        }
    }

    init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: RootKeys.self)
        let list = try root.decode([RawEmployee].self, forKey: .employees)
        employees = list
            .map { $0.materialize() }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

// MARK: - Company Stock (`v2 /company/stock`)

struct CompanyStockItem: Equatable, Identifiable, Sendable {
    let name: String
    let cost: Int
    let rrp: Int
    let price: Int
    let inStock: Int
    let onOrder: Int
    let soldAmount: Int
    let soldWorth: Int

    var id: String { name }

    /// Estimated days of inventory remaining at yesterday's sales pace, or `nil` when no sales pace is recorded.
    var daysRemaining: Double? {
        guard soldAmount > 0 else { return nil }
        return Double(inStock) / Double(soldAmount)
    }

    /// Stock health percentage relative to a 4-day healthy operating buffer (0…100).
    var healthPercentage: Int {
        if let days = daysRemaining {
            return min(100, max(0, Int((days / 4.0 * 100.0).rounded())))
        }
        return inStock > 0 ? 100 : 0
    }

    /// True when stock is empty or below `minimumDays` of sales coverage.
    func isLow(minimumDays: Int) -> Bool {
        if inStock <= 0 { return true }
        guard let days = daysRemaining else { return false }
        return days < Double(max(1, minimumDays))
    }
}

struct CompanyStockResponse: Decodable, Sendable {
    let stock: [CompanyStockItem]

    private enum RootKeys: String, CodingKey {
        case stock
    }

    private struct RawStock: Decodable {
        let id: Int
        let name: String
        let cost: Int
        let rrp: Int
        let price: Int
        let inStock: Int
        let onOrder: Int
        let soldAmount: Int
        let soldWorth: Int

        enum CodingKeys: String, CodingKey {
            case id, name, cost, rrp, price
            case inStock = "in_stock"
            case onOrder = "on_order"
            case soldAmount = "sold_amount"
            case soldWorth = "sold_worth"
        }

        func materialize() -> CompanyStockItem {
            CompanyStockItem(
                name: name.strippedHTMLAndDecodedEntities.sanitizedForDisplay(),
                cost: max(0, cost),
                rrp: max(0, rrp),
                price: max(0, price),
                inStock: max(0, inStock),
                onOrder: max(0, onOrder),
                soldAmount: max(0, soldAmount),
                soldWorth: max(0, soldWorth)
            )
        }
    }

    init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: RootKeys.self)
        let list = try root.decode([RawStock].self, forKey: .stock)
        stock = list
            .map { $0.materialize() }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

// MARK: - 18:00 TCT Daily Reset Schedule

/// Pure UTC/TCT clock arithmetic for Torn's daily 18:00 TCT company tick.
enum CompanyResetSchedule {
    static let resetHourTCT = 18

    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    /// The next 18:00:00 TCT instant strictly after `now`.
    static func nextResetDate(after now: Date) -> Date {
        var components = utcCalendar.dateComponents([.year, .month, .day], from: now)
        components.hour = resetHourTCT
        components.minute = 0
        components.second = 0
        guard let todayReset = utcCalendar.date(from: components) else {
            return now.addingTimeInterval(86_400)
        }
        if now < todayReset {
            return todayReset
        }
        return utcCalendar.date(byAdding: .day, value: 1, to: todayReset)
            ?? todayReset.addingTimeInterval(86_400)
    }

    /// Seconds remaining until the next 18:00:00 TCT company tick.
    static func secondsUntilReset(at now: Date) -> Int {
        max(0, Int(nextResetDate(after: now).timeIntervalSince(now).rounded(.up)))
    }

    /// Formatted `HH:MM:SS` countdown string for a remaining-seconds count.
    static func formattedCountdown(remainingSeconds: Int) -> String {
        let total = max(0, remainingSeconds)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        return String(format: "%02d:%02d:%02d", hours, minutes, seconds)
    }

    /// Formatted `HH:MM:SS` countdown string for the daily reset timer.
    static func formattedCountdown(at now: Date) -> String {
        formattedCountdown(remainingSeconds: secondsUntilReset(at: now))
    }

    /// True when `remainingSeconds` falls inside the pre-reset alert window (`leadMinutes` before 18:00 TCT).
    static func isWithinPreResetWindow(remainingSeconds: Int, leadMinutes: Int) -> Bool {
        let clampedLead = max(1, leadMinutes)
        return remainingSeconds > 0 && remainingSeconds <= clampedLead * 60
    }

    /// True when `now` falls inside the pre-reset alert window (`leadMinutes` before 18:00 TCT).
    static func isWithinPreResetWindow(at now: Date, leadMinutes: Int) -> Bool {
        isWithinPreResetWindow(remainingSeconds: secondsUntilReset(at: now), leadMinutes: leadMinutes)
    }

    /// Stable daily cycle identifier keyed to the upcoming 18:00 TCT reset date (e.g. `"2026-12-21T18:00Z"`).
    /// Ensures pre-reset alerts fire at most once per company tick cycle.
    static func cycleKey(for now: Date) -> String {
        let reset = nextResetDate(after: now)
        let c = utcCalendar.dateComponents([.year, .month, .day], from: reset)
        let year = c.year ?? 0
        let month = c.month ?? 0
        let day = c.day ?? 0
        return String(format: "%04d-%02d-%02dT18:00Z", year, month, day)
    }
}
