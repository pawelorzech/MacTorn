import Foundation

extension TornEndpointRegistry {
    static let companion: [TornEndpoint] = [
        companionEndpoint("user.recruiting", path: "user/organizedcrimes", capability: "organizedcrimes", level: .minimal,
                          title: "Open OC slots", purpose: "Recruiting crimes and empty roles matching your CPR filter.", seconds: 300, faction: true),
        companionEndpoint("user.stocksv2", path: "user/stocks", capability: "stocks", level: .limited,
                          title: "Stock bonuses", purpose: "Holdings, cost basis and collectible stock bonuses.", seconds: 300),
        companionEndpoint("torn.stocksv2", path: "torn/stocks", capability: "stocks", level: .publicOnly,
                          title: "Stock prices and benefits", purpose: "Stock names, prices and benefit requirements.", seconds: 300, budget: .metadata),
        companionEndpoint("user.competition", path: "user/competition", capability: "competition", level: .publicOnly,
                          title: "Current competition", purpose: "Current event and your team, score and attacks.", seconds: 60),
        companionEndpoint("torn.elimination", path: "torn/elimination", capability: "elimination", level: .publicOnly,
                          title: "Elimination teams", purpose: "Team standings and attacks in the last completed minute; only during Elimination.", seconds: 60),
        companionEndpoint("torn.calendar", path: "torn/calendar", capability: "calendar", level: .publicOnly,
                          title: "Torn calendar", purpose: "Upcoming and running competitions and events.", seconds: 21600, budget: .metadata,
                          cadence: "At least 21600s between background reads"),
        companionEndpoint("user.calendar", path: "user/calendar", capability: "calendar", level: .minimal,
                          title: "Your calendar start time", purpose: "Your personal start time for non-fixed events; optional.", seconds: 21600,
                          cadence: "At least 21600s between background reads"),
        companionEndpoint("user.trades", path: "user/trades", capability: "trades", level: .limited,
                          title: "Active trades", purpose: "Ongoing exchanges and change alerts.", seconds: 120, query: ["cat": "ongoing"]),
        companionEndpoint("user.trade", path: "user/{param}/trade", capability: "trade", level: .limited,
                          title: "Trade details", purpose: "Items offered by each participant in a trade; loaded on demand.", seconds: 30),
        companionEndpoint("user.itemmarket", path: "user/itemmarket", capability: "itemmarket", level: .limited,
                          title: "Item Market listings", purpose: "Your active Item Market listings, quantities and pending revenue.", seconds: 120, budget: .market),
        TornEndpoint(
            id: "user.bazaar",
            name: "Bazaar listings",
            version: .v1,
            path: "https://api.torn.com/user/",
            selections: ["bazaar"],
            minimumAccessLevel: .limited,
            purpose: "Your open Bazaar listings, quantities and pending revenue.",
            cadence: "Opt-in; at least 120s between background reads",
            budget: .market,
            critical: false,
            minimumInterval: 120
        ),
        companionEndpoint("user.jobpoints", path: "user/jobpoints", capability: "jobpoints", level: .minimal,
                          title: "Job points", purpose: "Current job points across your company and city jobs.", seconds: 300),
        companionEndpoint("user.workstats", path: "user/workstats", capability: "workstats", level: .minimal,
                          title: "Work stats", purpose: "Manual labor, intelligence, and endurance for your job.", seconds: 300),
        companionEndpoint("company.profile", path: "company/profile", capability: "profile", level: .limited,
                          title: "Company profile", purpose: "Company rating, capacity, and daily income for directors.", seconds: 300,
                          company: true, companyAPIAccess: true),
        companionEndpoint("company.employees", path: "company/employees", capability: "employees", level: .limited,
                          title: "Company employees", purpose: "Employee inactivity, addiction penalties, and effectiveness before daily reset.", seconds: 300,
                          company: true, companyAPIAccess: true),
        companionEndpoint("company.stock", path: "company/stock", capability: "stock", level: .limited,
                          title: "Company stock", purpose: "Company supply inventory and daily sales for low-stock alerts.", seconds: 300,
                          company: true, companyAPIAccess: true),
    ] + WarfareCategory.allCases.map { category in
        companionEndpoint(category.endpointID, path: "faction/\(category.rawValue)", capability: category.rawValue,
                          level: .publicOnly, title: category.title, purpose: "Conflict history, loaded on demand with bounded pages.",
                          seconds: nil, query: category.query, rows: category.pageSize, budget: .faction)
    }

    private static func companionEndpoint(_ id: String, path: String, capability: String,
        level: TornKeyAccessLevel, title: String, purpose: String, seconds: TimeInterval?,
        query: [String: String] = [:], rows: Int? = nil, budget: TornBudgetCategory = .core,
        faction: Bool = false, company: Bool = false, companyAPIAccess: Bool = false,
        cadence: String? = nil) -> TornEndpoint {
        TornEndpoint(id: id, name: title, version: .v2, path: "https://api.torn.com/v2/\(path)",
                     extraQuery: query, minimumAccessLevel: level, purpose: purpose,
                     cadence: cadence ?? (seconds.map { "Opt-in; at least \(Int($0))s between background reads" } ?? "On demand"),
                     recordLimit: rows, budget: budget,
                     critical: false, requiredCapabilities: [capability], requiresFaction: faction,
                     requiresCompany: company, requiresCompanyAPIAccess: companyAPIAccess,
                     minimumInterval: seconds)
    }
}
