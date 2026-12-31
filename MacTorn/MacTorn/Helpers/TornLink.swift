import Foundation

/// The torn.com pages MacTorn links to. Torn moves pages now and then (the item market
/// left `imarket.php` for `page.php?sid=ItemMarket`), so each destination is spelled once.
enum TornLink {
    static let home = page("")
    static let items = page("item.php")
    static let drugItems = page("item.php#drugs-items")
    static let medicalItems = page("item.php#medical-items")
    static let boosterItems = page("item.php#boosters-items")
    static let alcoholItems = page("item.php#alcohol-items")
    static let points = page("page.php?sid=points")
    static let itemMarket = page("page.php?sid=ItemMarket")
    static let travelAgency = page("travelagency.php")
    static let stocks = page("page.php?sid=stocks")
    static let bounties = page("bounties.php")
    static let hospital = page("hospitalview.php")
    static let jail = page("jailview.php")
    static let gym = page("gym.php")
    static let crimes = page("crimes.php")
    static let computer = page("pc.php")
    static let missions = page("missions.php")
    static let racing = page("page.php?sid=racing")
    static let company = page("companies.php")
    static let bazaar = page("bazaar.php")
    static let bank = page("bank.php")
    static let properties = page("properties.php")
    static let education = page("education.php")
    static let casino = page("casino.php")
    static let forums = page("forums.php")
    static let messages = page("messages.php")
    static let events = page("events.php")
    static let calendar = page("calendar.php")
    static let trades = page("trade.php")
    static let faction = page("factions.php?step=your")
    static let factionNews = factionTab("main")
    static let factionWars = factionTab("wars")
    static let factionCrimes = factionTab("crimes")
    static let factionArmoury = factionTab("armoury")
    static let factionArmouryDrugs = factionArmouryTab("drugs")
    static let factionArmouryPoints = factionArmouryTab("points")
    static let factionArmouryUtilities = factionArmouryTab("utilities")

    private static let fragmentQueryValueAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    static func createAPIKey(
        title: String = "MacTorn",
        accessLevel: TornKeyAccessLevel = TornEndpointRegistry.requiredAccessLevel
    ) -> URL {
        let encodedTitle = title.addingPercentEncoding(withAllowedCharacters: fragmentQueryValueAllowed) ?? ""
        return page("preferences.php#tab=api?&step=addNewKey&title=\(encodedTitle)&type=\(accessLevel.rawValue)")
    }

    static func itemMarket(itemID: Int) -> URL {
        page("page.php?sid=ItemMarket#/market/view=item&itemID=\(itemID)")
    }

    static func profile(_ playerID: Int) -> URL { page("profiles.php?XID=\(playerID)") }

    static func attack(_ playerID: Int) -> URL { page("loader.php?sid=attack&user2ID=\(playerID)") }

    static func factionProfile(_ factionID: Int) -> URL { page("factions.php?step=profile&ID=\(factionID)") }

    static func forumThread(_ threadID: Int) -> URL { page("forums.php#/p=threads&t=\(threadID)") }

    static func trade(_ tradeID: Int) -> URL { page("trade.php#step=view&ID=\(tradeID)") }

    static func factionTab(_ tab: String) -> URL { page("factions.php?step=your#/tab=\(tab)") }

    static func factionArmouryTab(_ sub: String) -> URL {
        page("factions.php?step=your#/tab=armoury&start=0&sub=\(sub)")
    }

    static func page(_ path: String) -> URL {
        URL(string: "https://www.torn.com/\(path)")!
    }
}
