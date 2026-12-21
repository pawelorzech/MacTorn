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

    private struct V1CompanyEntry: Decodable {
        let name: String?
        let jobpoints: Int
    }

    init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: RootKeys.self)
        let container = try root.nestedContainer(keyedBy: PayloadKeys.self, forKey: .jobpoints)
        let jobs = (try? container.decodeIfPresent([String: Int].self, forKey: .jobs)) ?? [:]

        var entries: [CompanyJobPointsEntry] = []
        if let v2List = try? container.decode([V2CompanyEntry].self, forKey: .companies) {
            entries = v2List.map {
                CompanyJobPointsEntry(
                    companyTypeId: $0.company.id,
                    companyTypeName: $0.company.name.sanitizedForDisplay(),
                    points: max(0, $0.points)
                )
            }
        } else if let v1Dict = try? container.decode([String: V1CompanyEntry].self, forKey: .companies) {
            entries = v1Dict.compactMap { key, value in
                guard let id = Int(key) else { return nil }
                let resolvedName = value.name ?? CompanyTypeCatalog.name(for: id) ?? "Company #\(id)"
                return CompanyJobPointsEntry(
                    companyTypeId: id,
                    companyTypeName: resolvedName.sanitizedForDisplay(),
                    points: max(0, value.jobpoints)
                )
            }
            .sorted { $0.companyTypeId < $1.companyTypeId }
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
    let rating: Int
    let directorId: Int
    let employeesHired: Int
    let employeesCapacity: Int
    let dailyIncome: Int
    let dailyCustomers: Int
    let weeklyIncome: Int
    let weeklyCustomers: Int
    let daysOld: Int

    var companyTypeName: String? {
        CompanyTypeCatalog.name(for: companyType)
    }
}

struct CompanyProfileResponse: Decodable, Sendable {
    let company: CompanyProfile

    private enum RootKeys: String, CodingKey {
        case company
    }

    private enum ProfileKeys: String, CodingKey {
        case id
        case uppercaseID = "ID"
        case name
        case companyType = "company_type"
        case rating
        case director
        case employeesHired = "employees_hired"
        case employeesCapacity = "employees_capacity"
        case dailyIncome = "daily_income"
        case dailyCustomers = "daily_customers"
        case weeklyIncome = "weekly_income"
        case weeklyCustomers = "weekly_customers"
        case daysOld = "days_old"
    }

    init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: RootKeys.self)
        let c = try root.nestedContainer(keyedBy: ProfileKeys.self, forKey: .company)
        let id = try c.decodeIfPresent(Int.self, forKey: .id)
            ?? c.decodeIfPresent(Int.self, forKey: .uppercaseID)
            ?? 0
        let rawName = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        let companyType = try c.decodeIfPresent(Int.self, forKey: .companyType) ?? 0
        let rating = max(0, try c.decodeIfPresent(Int.self, forKey: .rating) ?? 0)
        let director = try c.decodeIfPresent(Int.self, forKey: .director) ?? 0
        let hired = max(0, try c.decodeIfPresent(Int.self, forKey: .employeesHired) ?? 0)
        let capacity = max(0, try c.decodeIfPresent(Int.self, forKey: .employeesCapacity) ?? 0)
        let dailyIncome = max(0, try c.decodeIfPresent(Int.self, forKey: .dailyIncome) ?? 0)
        let dailyCustomers = max(0, try c.decodeIfPresent(Int.self, forKey: .dailyCustomers) ?? 0)
        let weeklyIncome = max(0, try c.decodeIfPresent(Int.self, forKey: .weeklyIncome) ?? 0)
        let weeklyCustomers = max(0, try c.decodeIfPresent(Int.self, forKey: .weeklyCustomers) ?? 0)
        let daysOld = max(0, try c.decodeIfPresent(Int.self, forKey: .daysOld) ?? 0)

        self.company = CompanyProfile(
            id: id,
            name: rawName.strippedHTMLAndDecodedEntities.sanitizedForDisplay(),
            companyType: companyType,
            rating: rating,
            directorId: director,
            employeesHired: hired,
            employeesCapacity: capacity,
            dailyIncome: dailyIncome,
            dailyCustomers: dailyCustomers,
            weeklyIncome: weeklyIncome,
            weeklyCustomers: weeklyCustomers,
            daysOld: daysOld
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
        case companyEmployees = "company_employees"
        case employees
    }

    private struct RawEmployee: Decodable {
        let id: Int?
        let name: String?
        let position: String?
        let daysInCompany: Int?
        let wage: Int?
        let effectiveness: RawEffectiveness?
        let lastAction: RawLastAction?

        struct RawEffectiveness: Decodable {
            let total: Int?
            let addiction: Int?
            let inactivity: Int?
        }

        struct RawLastAction: Decodable {
            let status: String?
            let timestamp: Int?
            let relative: String?
        }

        enum CodingKeys: String, CodingKey {
            case id, name, position, wage, effectiveness
            case daysInCompany = "days_in_company"
            case lastAction = "last_action"
        }

        func materialize(fallbackID: Int) -> CompanyEmployee {
            let resolvedID = id ?? fallbackID
            let resolvedName = (name ?? "Employee #\(resolvedID)")
                .strippedHTMLAndDecodedEntities
                .sanitizedForDisplay()
            let resolvedPosition = (position ?? "Employee")
                .strippedHTMLAndDecodedEntities
                .sanitizedForDisplay()
            return CompanyEmployee(
                id: resolvedID,
                name: resolvedName,
                position: resolvedPosition,
                daysInCompany: max(0, daysInCompany ?? 0),
                wage: max(0, wage ?? 0),
                effectivenessTotal: effectiveness?.total,
                addictionPenalty: effectiveness?.addiction ?? 0,
                inactivityPenalty: effectiveness?.inactivity ?? 0,
                lastActionTimestamp: lastAction?.timestamp,
                lastActionStatus: lastAction?.status?.sanitizedForDisplay(),
                lastActionRelative: lastAction?.relative?.sanitizedForDisplay()
            )
        }
    }

    init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: RootKeys.self)
        if let dict = try? root.decode([String: RawEmployee].self, forKey: .companyEmployees) {
            employees = dict.compactMap { key, raw in
                guard let id = Int(key) else { return nil }
                return raw.materialize(fallbackID: id)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        } else if let list = try? root.decode([RawEmployee].self, forKey: .employees) {
            employees = list.enumerated().map { index, raw in
                raw.materialize(fallbackID: raw.id ?? index + 1)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        } else if let dict = try? root.decode([String: RawEmployee].self, forKey: .employees) {
            employees = dict.compactMap { key, raw in
                guard let id = Int(key) else { return nil }
                return raw.materialize(fallbackID: id)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        } else {
            employees = []
        }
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
        case companyStock = "company_stock"
        case stock
    }

    private struct RawStock: Decodable {
        let name: String?
        let cost: Int?
        let rrp: Int?
        let price: Int?
        let inStock: Int?
        let onOrder: Int?
        let soldAmount: Int?
        let soldWorth: Int?

        enum CodingKeys: String, CodingKey {
            case name, cost, rrp, price
            case inStock = "in_stock"
            case onOrder = "on_order"
            case soldAmount = "sold_amount"
            case soldWorth = "sold_worth"
        }

        func materialize(fallbackName: String) -> CompanyStockItem {
            let resolvedName = (name ?? fallbackName)
                .strippedHTMLAndDecodedEntities
                .sanitizedForDisplay()
            return CompanyStockItem(
                name: resolvedName,
                cost: max(0, cost ?? 0),
                rrp: max(0, rrp ?? 0),
                price: max(0, price ?? 0),
                inStock: max(0, inStock ?? 0),
                onOrder: max(0, onOrder ?? 0),
                soldAmount: max(0, soldAmount ?? 0),
                soldWorth: max(0, soldWorth ?? 0)
            )
        }
    }

    init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: RootKeys.self)
        if let dict = try? root.decode([String: RawStock].self, forKey: .companyStock) {
            stock = dict.map { key, raw in
                raw.materialize(fallbackName: key)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        } else if let list = try? root.decode([RawStock].self, forKey: .stock) {
            stock = list.enumerated().map { index, raw in
                raw.materialize(fallbackName: "Stock #\(index + 1)")
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        } else if let dict = try? root.decode([String: RawStock].self, forKey: .stock) {
            stock = dict.map { key, raw in
                raw.materialize(fallbackName: key)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        } else {
            stock = []
        }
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

    /// Formatted `HH:MM:SS` countdown string for the daily reset timer.
    static func formattedCountdown(at now: Date) -> String {
        let total = secondsUntilReset(at: now)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        return String(format: "%02d:%02d:%02d", hours, minutes, seconds)
    }

    /// True when `now` falls inside the pre-reset alert window (`leadMinutes` before 18:00 TCT).
    static func isWithinPreResetWindow(at now: Date, leadMinutes: Int) -> Bool {
        let clampedLead = max(1, leadMinutes)
        let remaining = secondsUntilReset(at: now)
        return remaining > 0 && remaining <= clampedLead * 60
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
