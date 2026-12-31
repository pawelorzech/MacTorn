import AppKit
import SwiftUI

// The optional modules, as they appear inside the tabs. Each renders nothing until it has
// been switched on in Settings › Modules; see `ModuleSwitches.swift` for the switches, the
// freshness button in each heading and the shared "why is this empty" notices.

// MARK: - Competition and calendar (Status)

struct CompetitionPanel: View {
    @Environment(AppState.self) private var app

    var body: some View {
        if app.companion.enabled.contains(.competition) {
            if let competition = app.companion.competition {
                BoardSection(title: competition.name, trailing: { ModuleFreshness(feature: .competition) }) {
                    ModuleIssues(feature: .competition)
                    competitionRows(competition)
                }
            } else {
                BoardSection(title: "Competition", trailing: { ModuleFreshness(feature: .competition) }) {
                    ModuleIssues(feature: .competition)
                    BoardEmptyState(title: "No active competition")
                }
            }
        }

        if !app.companion.calendarEntries.isEmpty {
            TornCalendarSection(
                entries: app.companion.calendarEntries,
                serverClock: app.player.serverClock
            )
        }
    }

    /// Formats an active calendar event's remaining duration, using `"ends in < 1m"` during
    /// the final 59 seconds so active rows never display `"ends in 0m"` before expiry.
    static func activeCountdownText(remainingSeconds: Int) -> String {
        let clamped = max(0, remainingSeconds)
        if clamped >= 60 {
            return "ends in \(TornFormatter.coarseDuration(clamped))"
        }
        if clamped > 0 {
            return "ends in < 1m"
        }
        return "ends in 0m"
    }

    /// Bounded, lazy `TimelineSchedule` for the Torn calendar section anchored to `ServerClock`.
    ///
    /// Wakes on exact `entry.start` and `entry.end` transitions plus coarse countdown boundaries
    /// (hourly while `>= 86_400s`, per-minute below `86_400s`, jumping from `< 60s` straight to
    /// the transition timestamp), matching `CountdownSchedule(.perMinute)`. Emits only the anchor
    /// date (zero future ticks) when `entries` is empty or all events have ended.
    struct CalendarSchedule: TimelineSchedule, Equatable {
        let entries: [CalendarEntry]
        let serverClock: ServerClock
        let limit: Int

        init(
            entries: [CalendarEntry],
            serverClock: ServerClock = .synchronized,
            limit: Int = 3
        ) {
            self.entries = entries
            self.serverClock = serverClock
            self.limit = limit
        }

        /// Returns the earliest next server Unix timestamp (`> currentUnix`) at which any active
        /// or visible upcoming calendar row changes its countdown bucket or transitions state,
        /// or `nil` when no active or upcoming calendar events remain.
        static func nextTickServerUnix(
            after currentUnix: Int,
            entries: [CalendarEntry],
            limit: Int = 3
        ) -> Int? {
            guard !entries.isEmpty else { return nil }
            let serverNow = Date(timeIntervalSince1970: TimeInterval(currentUnix))
            let (active, upcoming) = CalendarEntry.select(entries, now: serverNow, limit: limit)
            guard !active.isEmpty || !upcoming.isEmpty else { return nil }

            var earliest: Int?
            for entry in active {
                let endUnix = Int(entry.end.timeIntervalSince1970)
                if let candidate = CountdownSchedule.nextTickServerUnix(
                    after: currentUnix,
                    targetTimestamp: endUnix,
                    precision: .perMinute
                ) {
                    earliest = earliest.map { min($0, candidate) } ?? candidate
                }
            }
            for entry in upcoming {
                let startUnix = Int(entry.start.timeIntervalSince1970)
                if let candidate = CountdownSchedule.nextTickServerUnix(
                    after: currentUnix,
                    targetTimestamp: startUnix,
                    precision: .perMinute
                ) {
                    earliest = earliest.map { min($0, candidate) } ?? candidate
                }
            }
            return earliest
        }

        func entries(from startDate: Date, mode: TimelineScheduleMode) -> Entries {
            Entries(
                startDate: startDate,
                entries: entries,
                serverClock: serverClock,
                limit: limit
            )
        }

        struct Entries: Sequence, IteratorProtocol {
            private let startDate: Date
            private let entries: [CalendarEntry]
            private let serverClock: ServerClock
            private let limit: Int

            private var emittedAnchor = false
            private var currentUnix: Int

            init(
                startDate: Date,
                entries: [CalendarEntry],
                serverClock: ServerClock,
                limit: Int
            ) {
                self.startDate = startDate
                self.entries = entries
                self.serverClock = serverClock
                self.limit = limit
                self.currentUnix = serverClock.serverUnix(startDate)
            }

            mutating func next() -> Date? {
                if !emittedAnchor {
                    emittedAnchor = true
                    return startDate
                }

                guard let nextUnix = CalendarSchedule.nextTickServerUnix(
                    after: currentUnix,
                    entries: entries,
                    limit: limit
                ), nextUnix > currentUnix else {
                    return nil
                }

                currentUnix = nextUnix
                return serverClock.localDate(forServerTimestamp: nextUnix)
            }
        }
    }

    @ViewBuilder
    private func competitionRows(_ competition: CompetitionV2) -> some View {
        if let team = competition.team { ValueRow(label: "Your team", value: team, isFigure: false) }
        if competition.name != "Easter Egg Hunt", let score = competition.score {
            ValueRow(label: "Your score", value: TornFormatter.formatNumber(score))
        }
        if let attacks = competition.attacks { ValueRow(label: "Your attacks", value: TornFormatter.formatNumber(attacks)) }
        if let status = competition.status { ValueRow(label: "Your side", value: status.capitalized, isFigure: false) }
        if let hp = competition.hp {
            ValueRow(label: "HP", value: "\(TornFormatter.formatNumber(hp.current)) / \(TornFormatter.formatNumber(hp.maximum))")
        }
        if let treats = competition.treatsCollected { ValueRow(label: "Treats collected", value: TornFormatter.formatNumber(treats)) }
        if let basket = competition.basket { ValueRow(label: "Basket", value: basket.name, isFigure: false) }
        if competition.name == "Easter Egg Hunt", let eggs = competition.score, let total = competition.total {
            ValueRow(label: "Eggs found", value: "\(TornFormatter.formatNumber(eggs)) / \(TornFormatter.formatNumber(total))")
        }
        if competition.isElimination {
            let teamNames = Dictionary(app.companion.teams.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
            ForEach(app.companion.teams) { team in
                BoardRow {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline) {
                            Text("\(team.position). \(team.name)\(team.id == competition.teamId ? " (your team)" : "")")
                                .font(.boardStrong)
                                .foregroundStyle(team.eliminated ? Board.inkSecondary : Board.ink)
                            Spacer(minLength: Board.Space.s)
                            Text(TornFormatter.formatNumber(team.score))
                                .font(.figureValue)
                                .foregroundStyle(Board.ink)
                        }
                        Text("\(team.participantsLeft) players, \(team.lives) lives\(team.eliminated ? ", eliminated" : "")")
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                        ForEach(Array(team.attackingSummary.enumerated()), id: \.offset) { _, attack in
                            let opponent = teamNames[attack.teamId] ?? "Team \(attack.teamId)"
                            Text("Attacking \(opponent): \(attack.attacks)")
                                .font(.boardDetail)
                                .foregroundStyle(Board.inkSecondary)
                        }
                    }
                }
            }
            Text("Team attacks cover the last completed minute.")
                .font(.boardDetail)
                .foregroundStyle(Board.inkSecondary)
                .padding(.top, 6)
        }
        if app.companion.notAvailable["torn.elimination"] == 32 {
            Text("Elimination attacks are closed until the next attacking period.")
                .font(.boardDetail)
                .foregroundStyle(Board.inkSecondary)
                .padding(.top, 6)
        }
    }
}

private struct TornCalendarSection: View {
    let entries: [CalendarEntry]
    let serverClock: ServerClock

    var body: some View {
        TimelineView(
            CompetitionPanel.CalendarSchedule(
                entries: entries,
                serverClock: serverClock
            )
        ) { context in
            let serverNow = serverClock.serverNow(context.date)
            let serverUnix = serverClock.serverUnix(context.date)
            let (active, upcoming) = CalendarEntry.select(entries, now: serverNow)

            if !active.isEmpty || !upcoming.isEmpty {
                BoardSection(title: "Torn calendar", trailing: {
                    Text("TCT")
                        .font(.boardCaption)
                        .foregroundStyle(Board.inkSecondary)
                }) {
                    ForEach(Array(active.enumerated()), id: \.offset) { _, entry in
                        let remainingSeconds = NumericSafety.remaining(
                            until: Int(entry.end.timeIntervalSince1970),
                            now: serverUnix
                        ) ?? 0
                        CalendarEventRow(
                            entry: entry,
                            countdown: CompetitionPanel.activeCountdownText(remainingSeconds: remainingSeconds),
                            isActive: true
                        )
                    }
                    ForEach(Array(upcoming.enumerated()), id: \.offset) { _, entry in
                        CalendarEventRow(
                            entry: entry,
                            countdown: TornFormatter.relativeDate(entry.start, relativeTo: serverNow),
                            isActive: false
                        )
                    }
                }
            }
        }
    }
}

private struct CalendarEventRow: View {
    let entry: CalendarEntry
    let countdown: String
    let isActive: Bool

    private var subtitle: String {
        let description = entry.trimmedDescription
        let personalWindow = "Personal TCT \(entry.personalTCTWindow)"
        return description.isEmpty ? personalWindow : "\(description) · \(personalWindow)"
    }

    private var accessibilityLabel: String {
        let state = isActive ? "Active calendar event" : "Upcoming calendar event"
        let description = entry.trimmedDescription
        var parts = ["\(state): \(entry.title)", countdown]
        if !description.isEmpty {
            parts.append(description)
        }
        parts.append("Personal TCT \(entry.personalTCTWindow)")
        return parts.joined(separator: ", ")
    }

    var body: some View {
        InteractiveBoardRow(
            destinationCue: .externalLink,
            verticalPadding: 7,
            accessibilityLabel: accessibilityLabel,
            accessibilityHint: "Opens Torn Calendar in your browser",
            action: { BrowserManager.shared.open(TornLink.calendar) }
        ) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: Board.Space.s) {
                    Text(entry.title)
                        .font(isActive ? .boardStrong : .boardBody)
                        .foregroundStyle(Board.ink)
                        .lineLimit(1)
                    Spacer(minLength: Board.Space.s)
                    Text(countdown)
                        .font(.boardDetail)
                        .monospacedDigit()
                        .foregroundStyle(isActive ? Board.Tone.counting.ink : Board.inkSecondary)
                        .lineLimit(1)
                }
                Text(subtitle)
                    .font(.boardDetail)
                    .foregroundStyle(Board.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Shop prices (Travel)

/// A lookup, not a list: Torn sells hundreds of items, so nothing is shown until the player
/// says what they are after — an item name, a country, or both.
struct ShopPricesPanel: View {
    @Environment(AppState.self) private var app
    @Environment(\.openMacTornSettings) private var openSettings
    @State private var country = ShopPricesPanel.anyCountry
    @State private var search = ""

    private static let anyCountry = "All countries"
    private static let rowCap = 12

    private var countries: [String] {
        [Self.anyCountry] + app.companion.shopCountries
    }

    private func shops(for item: ShopItem) -> [ShopItem.Shop] {
        country == Self.anyCountry ? item.value.shops : item.value.shops.filter { $0.country == country }
    }

    private var hasFilter: Bool {
        country != Self.anyCountry || !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        if app.companion.enabled.contains(.shops) {
            BoardSection(title: "Shop prices", trailing: { ModuleFreshness(feature: .shops) }) {
                ModuleIssues(feature: .shops)

                HStack(spacing: 6) {
                    TextField("Find an item", text: $search)
                        .textFieldStyle(.board)
                        .accessibilityLabel("Find an item")
                    Picker("Country", selection: $country) {
                        ForEach(countries, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 118)
                    .accessibilityLabel("Country")
                }
                .padding(.top, 10)
                .padding(.bottom, Board.Space.s)

                if app.companion.shops.isEmpty {
                    BoardEmptyState(title: "No shop data yet",
                                    detail: "It loads the next time this module refreshes.")
                } else if !hasFilter {
                    BoardEmptyState(title: "\(TornFormatter.formatNumber(app.companion.shops.count)) items in Torn's shops",
                                    detail: "Type a name or pick a country to see what is sold there and for how much.")
                } else {
                    let selectedCountry = country == Self.anyCountry ? nil : country
                    let currentMatches = app.companion.searchShops(
                        query: search,
                        country: selectedCountry,
                        limit: Self.rowCap
                    )
                    if currentMatches.totalCount == 0 {
                        BoardEmptyState(title: "Nothing sold matches that")
                    } else {
                        results(currentMatches)
                    }
                }

                if !app.foreignStocks.isEnabled {
                    BoardNotice(
                        tone: .idle,
                        message: "Live foreign stock counts are off",
                        detail: "Enable opt-in community feeds in Settings for live quantities and trip profit."
                    ) {
                        Button("Settings") { openSettings(.modules) }
                            .buttonStyle(.boardInline)
                    }
                    .padding(.top, Board.Space.s)
                }
            }
            .onAppear(perform: preselectDestination)
        }
    }

    /// Flying to or standing in a country: open on that country's shops, since that is the
    /// question the trip raises.
    private func preselectDestination() {
        guard country == Self.anyCountry, let travel = app.player.data?.travel,
              travel.isTraveling || travel.isAbroad, let destination = travel.destination,
              app.companion.shopCountries.contains(destination) else { return }
        country = destination
    }

    private func results(_ matches: ShopSearchResult) -> some View {
        let watchedPrices = app.watchlist.lowestPricesByItemID
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text("Item")
                Spacer(minLength: 0)
                Text("Buy").frame(width: 62, alignment: .trailing)
                Text("Market").frame(width: 70, alignment: .trailing)
            }
            .font(.boardDetail)
            .foregroundStyle(Board.inkSecondary)
            .padding(.bottom, 4)
            .accessibilityHidden(true)

            Board.hairline.frame(height: 1)

            ForEach(matches.items) { item in
                row(item, watchedPrice: watchedPrices[item.id])
            }

            Text(footnote(totalCount: matches.totalCount))
                .font(.boardDetail)
                .foregroundStyle(Board.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, Board.Space.s)
        }
    }

    private func footnote(totalCount: Int) -> String {
        let shown = min(totalCount, Self.rowCap)
        let count = totalCount > shown ? "Showing \(shown) of \(totalCount); narrow the search to see the rest. " : ""
        return count + "Catalog prices. Shop stock and live profit aren't guaranteed."
    }

    private func row(_ item: ShopItem, watchedPrice: Int?) -> some View {
        let offers = shops(for: item)
        // The cheapest place to buy it among the shops in view; a shop with no buy price
        // only takes the item, it does not sell it.
        var cheapest: ShopItem.Shop?
        for offer in offers {
            guard let price = offer.buyPrice else { continue }
            if let current = cheapest?.buyPrice {
                if price < current { cheapest = offer }
            } else {
                cheapest = offer
            }
        }
        let shown = cheapest ?? offers[0]
        let market = watchedPrice ?? item.value.marketPrice
        let buy = cheapest?.buyPrice
        let more = offers.count - 1

        return BoardRow(verticalPadding: 7) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.name)
                        .font(.boardStrong)
                        .foregroundStyle(Board.ink)
                        .lineLimit(1)
                    Text("\(shown.shop), \(shown.country)" + (more > 0 ? " +\(more) more" : ""))
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Text(buy.map { "$\(TornFormatter.formatNumber($0))" } ?? "—")
                    .font(.figureValue)
                    .foregroundStyle(buy == nil ? Board.inkSecondary : Board.ink)
                    .frame(width: 62, alignment: .trailing)
                Text("$\(TornFormatter.formatNumber(market))")
                    .font(.figureValue)
                    .foregroundStyle(buy.map { market > $0 } == true ? Board.Tone.ready.ink : Board.ink)
                    .frame(width: 70, alignment: .trailing)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(item.name), \(shown.shop), \(shown.country). "
            + (buy.map { "Buy $\(TornFormatter.formatNumber($0))" } ?? "Not sold here")
            + ", \(watchedPrice == nil ? "catalog market value" : "last known market price") $\(TornFormatter.formatNumber(market))"
        )
    }
}

// MARK: - Seller Listings (Money)

struct SellerListingsPanel: View {
    @Environment(AppState.self) private var app
    @State private var isItemMarketExpanded = true
    @State private var isBazaarExpanded = false

    var body: some View {
        if app.companion.enabled.contains(.listings) {
            let itemMarket = app.companion.itemMarketListings
            let bazaar = app.companion.bazaarListings
            let itemMarketStatus = app.companion.listingsSourceStatus(
                for: "user.itemmarket",
                denial: app.requester.denial("user.itemmarket")
            )
            let bazaarStatus = app.companion.listingsSourceStatus(
                for: "user.bazaar",
                denial: app.requester.denial("user.bazaar")
            )
            let summary = SellerListingsSummary(
                itemMarket: itemMarket,
                bazaar: bazaar,
                itemMarketStatus: itemMarketStatus,
                bazaarStatus: bazaarStatus
            )
            let itemMarketSummary = SellerListingsSummary.groupSummary(
                status: itemMarketStatus,
                count: summary.itemMarketCount,
                value: summary.itemMarketValue,
                isEmpty: itemMarket.isEmpty,
                emptyLabel: "None"
            )
            let bazaarSummary = SellerListingsSummary.groupSummary(
                status: bazaarStatus,
                count: summary.bazaarCount,
                value: summary.bazaarValue,
                isEmpty: bazaar.isEmpty,
                emptyLabel: "None"
            )

            BoardSection(title: "Seller listings", trailing: { ModuleFreshness(feature: .listings) }) {
                ModuleIssues(feature: .listings)

                BoardRow {
                    HStack(alignment: .firstTextBaseline, spacing: Board.Space.m) {
                        Text(summary.totalLabel)
                            .font(.boardBody)
                            .foregroundStyle(Board.ink)
                        Spacer(minLength: Board.Space.s)
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(summary.totalValueText)
                                .font(.figureValue)
                                .foregroundStyle(Board.ink)
                                .lineLimit(1)
                            Text(summary.totalDetailText)
                                .font(.boardDetail.monospacedDigit())
                                .foregroundStyle(Board.inkSecondary)
                                .lineLimit(1)
                        }
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    "\(summary.totalLabel): \(summary.totalValueText), \(summary.totalDetailText)"
                )
                .uiTestID("uitest.money.listings.total")

                CollapsibleBoardSection(
                    title: "Item Market",
                    summary: itemMarketSummary,
                    expandedSummary: itemMarketSummary,
                    isExpanded: $isItemMarketExpanded,
                    toggleTestID: "uitest.money.listings.itemMarket.toggle"
                ) {
                    if itemMarketStatus == .unavailable {
                        BoardEmptyState(
                            title: "Item Market unavailable",
                            detail: "Check your API key permissions or retry to load Item Market listings."
                        )
                    } else if itemMarketStatus == .notLoaded {
                        BoardEmptyState(
                            title: "Item Market not loaded",
                            detail: "Refresh to load your active Item Market listings."
                        )
                    } else if itemMarket.isEmpty {
                        BoardEmptyState(
                            title: "No Item Market listings",
                            detail: "Items you list on the Item Market will appear here."
                        )
                    } else {
                        ForEach(itemMarket) { listing in
                            SellerListingRow(
                                name: listing.item.name,
                                quantity: listing.amount,
                                unitPrice: listing.price,
                                lineTotal: listing.lineTotal,
                                destination: listing.tornURL,
                                destinationHint: "Opens Item Market in Torn"
                            )
                            .uiTestID("uitest.money.listings.itemMarket.\(listing.id)")
                        }
                    }
                }
                .padding(.top, Board.Space.xs)

                CollapsibleBoardSection(
                    title: "Bazaar",
                    summary: bazaarSummary,
                    expandedSummary: bazaarSummary,
                    isExpanded: $isBazaarExpanded,
                    toggleTestID: "uitest.money.listings.bazaar.toggle"
                ) {
                    if bazaarStatus == .unavailable {
                        BoardEmptyState(
                            title: "Bazaar unavailable",
                            detail: "Check your API key permissions or retry to load Bazaar listings."
                        )
                    } else if bazaarStatus == .notLoaded {
                        BoardEmptyState(
                            title: "Bazaar not loaded",
                            detail: "Refresh to load your Bazaar listings."
                        )
                    } else if bazaarStatus == .closed {
                        BoardEmptyState(
                            title: "Bazaar closed",
                            detail: "Your Bazaar is closed. Open it in Torn to sell items."
                        )
                    } else if bazaar.isEmpty {
                        BoardEmptyState(
                            title: "No Bazaar listings",
                            detail: "Your Bazaar is open with no listed items."
                        )
                    } else {
                        ForEach(bazaar) { listing in
                            SellerListingRow(
                                name: listing.name,
                                quantity: listing.quantity,
                                unitPrice: listing.price,
                                lineTotal: listing.lineTotal,
                                destination: listing.tornURL,
                                destinationHint: "Opens Bazaar in Torn"
                            )
                            .uiTestID("uitest.money.listings.bazaar.\(listing.itemId)")
                        }
                    }
                }
                .padding(.top, Board.Space.xs)
            }
        }
    }
}

private struct SellerListingRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    let name: String
    let quantity: Int
    let unitPrice: Int
    let lineTotal: Int?
    let destination: URL
    let destinationHint: String

    var body: some View {
        let formattedUnit = TornFormatter.formatMoney(unitPrice)
        let formattedTotal = TornFormatter.formatMoney(lineTotal)
        let formattedQty = TornFormatter.formatNumber(quantity)

        BoardRow(verticalPadding: 6) {
            Button {
                BrowserManager.shared.open(destination)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: Board.Space.m) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(name) × \(formattedQty)")
                            .font(.boardBody)
                            .foregroundStyle(Board.ink)
                            .lineLimit(1)
                        Text("\(formattedUnit) ea")
                            .font(.boardDetail.monospacedDigit())
                            .foregroundStyle(Board.inkSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: Board.Space.s)
                    Text(formattedTotal)
                        .font(.figureValue)
                        .foregroundStyle(Board.ink)
                        .lineLimit(1)
                }
                .padding(.horizontal, Board.Space.xs)
                .padding(.vertical, 2)
                .background(
                    isHovered ? Board.well : Color.clear,
                    in: RoundedRectangle(cornerRadius: Board.Radius.small)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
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
            .accessibilityLabel("\(name), quantity \(formattedQty), \(formattedUnit) each, total \(formattedTotal)")
            .accessibilityHint(destinationHint)
        }
    }
}

// MARK: - Trades (Money)

struct TradesPanel: View {
    @Environment(AppState.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expandedTradeIDs: Set<Int> = []
    @State private var copiedTradeID: Int?
    @State private var copyResetTask: Task<Void, Never>?

    var body: some View {
        if app.companion.enabled.contains(.trades) {
            BoardSection(title: "Open trades", trailing: { ModuleFreshness(feature: .trades) }) {
                ModuleIssues(feature: .trades)
                if app.companion.trades.isEmpty {
                    BoardEmptyState(title: "No open trades")
                }
                ForEach(app.companion.trades) { trade in
                    let details = app.companion.tradeDetails[trade.id]
                    let isExpanded = details != nil && expandedTradeIDs.contains(trade.id)
                    let valuation: TradeValuation? = details.flatMap { items in
                        guard !items.isEmpty else { return nil }
                        return TradeValuation(
                            trade: trade,
                            items: items,
                            playerId: app.effectivePlayerId,
                            watchlistPrices: app.watchlist.lowestPricesByItemID,
                            catalogPrices: app.referenceCatalog.itemCatalogLookups.prices,
                            itemNames: app.referenceCatalog.itemCatalog
                        )
                    }
                    BoardRow {
                        VStack(alignment: .leading, spacing: 0) {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(alignment: .firstTextBaseline) {
                                    Text(trade.trader.name ?? "Player \(trade.trader.id)")
                                        .font(.boardStrong)
                                        .foregroundStyle(Board.ink)
                                    Spacer(minLength: Board.Space.s)
                                    if let expires = trade.expiresAt {
                                        (Text("expires in ") + Text(Date(timeIntervalSince1970: Double(expires)), style: .relative))
                                            .font(.boardDetail)
                                            .foregroundStyle(Board.inkSecondary)
                                            .monospacedDigit()
                                    }
                                }
                                let description = trade.description.strippedHTMLAndDecodedEntities
                                if !description.isEmpty {
                                    Text(description)
                                        .font(.boardCaption)
                                        .foregroundStyle(Board.inkSecondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                HStack(spacing: 6) {
                                    Button(primaryToggleLabel(hasDetails: details != nil, isExpanded: isExpanded)) {
                                        if details == nil {
                                            fetchTrade(trade.id, expandOnLoad: true)
                                        } else if isExpanded {
                                            expandedTradeIDs.remove(trade.id)
                                        } else {
                                            expandedTradeIDs.insert(trade.id)
                                        }
                                    }
                                    .buttonStyle(.boardFill)
                                    .disabled(details == nil && app.requester.isInFlight("user.trade"))

                                    Button("Review in Torn") { BrowserManager.shared.open(TornLink.trade(trade.id)) }
                                        .buttonStyle(.boardFill)
                                }
                            }

                            BoardDisclosure(isPresented: isExpanded) {
                                VStack(alignment: .leading, spacing: 6) {
                                    if let valuation {
                                        valuationBreakdown(valuation)
                                    } else if details != nil {
                                        Text("No items offered.")
                                            .font(.boardDetail)
                                            .foregroundStyle(Board.inkSecondary)
                                    }
                                    HStack(spacing: 6) {
                                        Button("Refresh items") {
                                            fetchTrade(trade.id, expandOnLoad: false)
                                        }
                                        .buttonStyle(.boardFill)
                                        .disabled(app.requester.isInFlight("user.trade"))

                                        if let valuation {
                                            copyReceiptButton(for: trade.id, receiptText: valuation.receiptText)
                                        }
                                    }
                                }
                                .padding(.top, 6)
                            }
                        }
                    }
                }
            }
            .onDisappear {
                copyResetTask?.cancel()
                copyResetTask = nil
                copiedTradeID = nil
            }
        }
    }

    private func primaryToggleLabel(hasDetails: Bool, isExpanded: Bool) -> String {
        guard hasDetails else { return "Show offered items" }
        return isExpanded ? "Hide items" : "Show items"
    }

    private func fetchTrade(_ tradeID: Int, expandOnLoad: Bool) {
        if app.referenceCatalog.itemCatalogLookups.prices.isEmpty {
            app.referenceCatalog.ensureItemCatalogCacheHydratedIfNeeded()
            app.referenceCatalog.triggerItemCatalogFetchIfNeeded()
        }
        Task { @MainActor in
            await app.companion.loadTrade(tradeID)
            if expandOnLoad, app.companion.tradeDetails[tradeID] != nil {
                expandedTradeIDs.insert(tradeID)
            }
        }
    }

    private func copyReceiptButton(for tradeID: Int, receiptText: String) -> some View {
        let isCopied = copiedTradeID == tradeID
        let style: BoardButtonStyle = isCopied ? .board(.ready) : .boardFill
        return Button {
            copyReceipt(receiptText, for: tradeID)
        } label: {
            Group {
                if isCopied {
                    Label("Copied", systemImage: "checkmark")
                        .transition(.opacity)
                } else {
                    Text("Copy receipt")
                        .transition(.opacity)
                }
            }
        }
        .buttonStyle(style)
        .animation(Board.Motion.disclosure(reduceMotion: reduceMotion), value: isCopied)
    }

    private func valuationBreakdown(_ valuation: TradeValuation) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Board.hairline.frame(height: 1)
            sideBreakdown(valuation.you)
            Board.hairline.frame(height: 1)
            sideBreakdown(valuation.partner)
            Board.hairline.frame(height: 1)
            netDifferenceRow(valuation)
            Board.hairline.frame(height: 1)
        }
        .padding(.top, 2)
    }

    private func sideBreakdown(_ side: TradeValuation.Side) -> some View {
        let isMutedTotal = side.hasOverflow || (side.hasUnpricedItems && !side.hasPricedItems)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: Board.Space.s) {
                Text(side.title)
                    .font(.boardDetail.weight(.semibold))
                    .foregroundStyle(Board.inkSecondary)
                Spacer(minLength: Board.Space.s)
                Text(side.formattedTotal)
                    .font(.figure(14))
                    .foregroundStyle(isMutedTotal ? Board.inkSecondary : Board.ink)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)

            if side.lines.isEmpty {
                Text("Nothing offered")
                    .font(.boardDetail)
                    .foregroundStyle(Board.inkSecondary)
            } else {
                ForEach(Array(side.lines.enumerated()), id: \.offset) { _, line in
                    HStack(alignment: .firstTextBaseline, spacing: Board.Space.s) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(line.primaryLabel)
                                .font(.boardCaption)
                                .foregroundStyle(Board.ink)
                                .lineLimit(1)
                            if let detailLabel = line.detailLabel {
                                Text(detailLabel)
                                    .font(.boardDetail)
                                    .foregroundStyle(Board.inkSecondary)
                                    .monospacedDigit()
                                    .lineLimit(1)
                            }
                        }
                        .layoutPriority(0)
                        Spacer(minLength: Board.Space.xs)
                        Text(line.formattedTotal)
                            .font(.figure(13, weight: .medium))
                            .foregroundStyle(line.isPriced ? Board.ink : Board.inkSecondary)
                            .lineLimit(1)
                            .layoutPriority(1)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .padding(.vertical, 6)
    }

    private func netDifferenceRow(_ valuation: TradeValuation) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Board.Space.s) {
            Text("Net difference")
                .font(.boardCaption.weight(.medium))
                .foregroundStyle(Board.ink)
            Spacer(minLength: Board.Space.s)
            Text(valuation.formattedNetDifference)
                .font(.figure(14))
                .foregroundStyle(netDifferenceColor(for: valuation))
                .lineLimit(1)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    private func netDifferenceColor(for valuation: TradeValuation) -> Color {
        guard !valuation.isPartial, let net = valuation.netDifference, net != 0 else {
            return Board.inkSecondary
        }
        return net > 0 ? Board.Tone.ready.ink : Board.Tone.alert.ink
    }

    private func copyReceipt(_ text: String, for tradeID: Int) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedTradeID = tradeID
        AccessibilityNotification.Announcement("Trade receipt copied to clipboard.").post()
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            if copiedTradeID == tradeID {
                copiedTradeID = nil
            }
            copyResetTask = nil
        }
    }
}

// MARK: - Stock bonuses (Stocks)

struct StockBonusPanel: View {
    @Environment(AppState.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let undo: UndoController<PendingStockAlertUndo>
    @State private var expandedStockId: Int?

    private func money(_ value: Double) -> String {
        guard let amount = NumericSafety.integerAmount(value) else { return "Unavailable" }
        return TornFormatter.formatMoney(amount)
    }

    private var totalMarketValue: Double? {
        guard !app.companion.stocks.isEmpty else { return nil }
        var total = 0.0
        for stock in app.companion.stocks {
            guard let price = livePrice(for: stock.id), price.isFinite, price >= 0 else { return nil }
            total += Double(stock.shares) * price
        }
        return total.isFinite ? total : nil
    }

    private var totalCostBasis: Double {
        app.companion.stocks.reduce(0) { $0 + $1.costBasis }
    }

    /// A holding without a cost basis would count entirely as profit.
    private var hasFullCostBasis: Bool {
        app.companion.stocks.allSatisfy { $0.costBasis > 0 }
    }

    private var totalProfitLoss: StockProfitLoss? {
        guard let totalMarketValue, hasFullCostBasis else { return nil }
        return StockProfitLoss.compute(marketValue: totalMarketValue, costBasis: totalCostBasis)
    }

    private func livePrice(for stockId: Int) -> Double? {
        app.companion.stockReferenceByID[stockId]?.market.price ?? app.stocksMetadata[stockId]?.currentPrice
    }

    var body: some View {
        if app.companion.enabled.contains(.stocks) {
            if !app.companion.stocks.isEmpty {
                BoardSection("Portfolio") {
                    ValueRow(
                        label: "Market value",
                        value: totalMarketValue.map(money) ?? "Unavailable"
                    )
                    if hasFullCostBasis && totalCostBasis > 0 {
                        ValueRow(label: "Cost basis", value: money(totalCostBasis))
                    }
                    if let totalProfitLoss {
                        ValueRow(
                            label: "Unrealized P/L",
                            value: totalProfitLoss.formatted,
                            tone: totalProfitLoss.boardTone
                        )
                    }
                }
            }

            let countNote = app.companion.stocks.count == 1 ? "1 stock" : "\(app.companion.stocks.count) stocks"
            BoardSection(title: "Holdings", trailing: {
                HStack(spacing: 6) {
                    if !app.companion.stocks.isEmpty {
                        Text(countNote)
                    }
                    ModuleFreshness(feature: .stocks)
                }
            }) {
                ModuleIssues(feature: .stocks)
                if app.companion.stocks.isEmpty {
                    BoardEmptyState(title: "No share blocks loaded")
                }
                ForEach(app.companion.stocks) { stock in
                    stockRow(stock)
                }
                if app.companion.stocks.contains(where: { $0.bonus.available }) {
                    Button("Collect in Torn") { BrowserManager.shared.open(TornLink.stocks) }
                        .buttonStyle(.board(.ready, fillsWidth: false))
                        .padding(.top, Board.Space.s)
                }
            }
        }
    }

    private func stockRow(_ stock: StockV2) -> some View {
        let reference = app.companion.stockReferenceByID[stock.id]
        let metadata = app.stocksMetadata[stock.id]
        let acronym = reference?.acronym ?? metadata?.acronym
        let name = reference?.name ?? metadata?.name ?? "Stock \(stock.id)"
        let price = livePrice(for: stock.id)
        let marketValue = price.map { Double(stock.shares) * $0 }
        let marketValueText = marketValue.map(money) ?? "Unavailable"
        let profitLoss = marketValue.flatMap { StockProfitLoss.compute(marketValue: $0, costBasis: stock.costBasis) }
        let plan = reference.flatMap { StockBenefitBlockPlan.compute(stock: stock, reference: $0, livePrice: price) }
        let rule = app.companion.stockPriceAlertRule(for: stock.id)
        let isExpanded = expandedStockId == stock.id
        let sharesText = "\(TornFormatter.formatNumber(stock.shares)) \(stock.shares == 1 ? "share" : "shares")"
        let priceText = price.map { "\(TornFormatter.formatStockPrice($0))/sh" } ?? "Unavailable"
        let detailPrefix = price != nil ? "\(sharesText) · \(priceText) · " : "\(sharesText) · "

        return VStack(spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .default) {
                    expandedStockId = expandedStockId == stock.id ? nil : stock.id
                }
            } label: {
                BoardRow {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .top, spacing: Board.Space.m) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                if let acronym {
                                    Text(acronym)
                                        .font(.boardStrong)
                                        .foregroundStyle(Board.ink)
                                    Text(name)
                                        .font(.boardCaption)
                                        .foregroundStyle(Board.inkSecondary)
                                        .lineLimit(1)
                                } else {
                                    Text(name)
                                        .font(.boardStrong)
                                        .foregroundStyle(Board.ink)
                                        .lineLimit(1)
                                }
                            }

                            Spacer(minLength: Board.Space.s)

                            VStack(alignment: .trailing, spacing: 2) {
                                Text(marketValueText)
                                    .font(.figureValue)
                                    .foregroundStyle(Board.ink)
                                    .lineLimit(1)
                                if let profitLoss {
                                    Text(profitLoss.formatted)
                                        .font(.boardDetail)
                                        .monospacedDigit()
                                        .foregroundStyle(profitLoss.boardTone?.ink ?? Board.inkSecondary)
                                        .lineLimit(1)
                                }
                                if let badge = rule?.compactTargetSummary,
                                   let spoken = rule?.spokenTargetSummary,
                                   !isExpanded {
                                    StockAlertBadge(summary: badge, spokenSummary: spoken)
                                        .padding(.top, 1)
                                }
                            }
                        }

                        (Text(detailPrefix).foregroundStyle(Board.inkSecondary)
                            + bonusStateText(stock, reference: reference, plan: plan))
                            .font(.boardDetail)
                            .monospacedDigit()
                            .fixedSize(horizontal: false, vertical: true)

                        if let plan, !plan.isMaxed, let progress = plan.progress {
                            ProgressLine(progress: progress, color: Board.Tone.counting.fill, height: 2)
                                .padding(.vertical, 3)
                        }

                        if let nextSummary = plan?.nextBlockSummary {
                            Text(nextSummary)
                                .font(.boardDetail)
                                .foregroundStyle(Board.inkSecondary)
                                .monospacedDigit()
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        if let reference {
                            Text("Bonus: \(reference.bonus.description)")
                                .font(.boardDetail)
                                .foregroundStyle(Board.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(stockRowAccessibilityLabel(
                acronym: acronym,
                name: name,
                sharesText: sharesText,
                priceText: price.map { "\(TornFormatter.formatStockPrice($0)) per share" } ?? "unavailable",
                marketValueText: marketValueText,
                profitLoss: profitLoss,
                stock: stock,
                reference: reference,
                plan: plan,
                spokenAlert: rule?.spokenTargetSummary
            ))
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityHint(isExpanded ? "Collapse price alert editor" : "Expand to set buy-below or sell-above price alerts")

            if isExpanded {
                StockPriceAlertEditor(
                    stockId: stock.id,
                    rule: rule,
                    onSave: { falls, reaches in
                        undo.invalidateIfMatching(stockId: stock.id, reduceMotion: reduceMotion)
                        app.companion.setStockPriceAlert(
                            stockId: stock.id,
                            acronym: acronym,
                            name: name,
                            priceFalls: falls,
                            priceReaches: reaches
                        )
                        withAnimation(reduceMotion ? nil : .default) {
                            expandedStockId = nil
                        }
                    },
                    onClear: {
                        if let rule, rule.hasAnyTarget {
                            let pending = PendingStockAlertUndo.targetsCleared(
                                rule: rule,
                                label: acronym ?? name
                            )
                            undo.schedule(
                                pending,
                                reduceMotion: reduceMotion,
                                announcement: pending.scheduleAnnouncement
                            ) {
                                app.companion.clearStockPriceTargets(stockId: stock.id)
                            }
                        }
                        withAnimation(reduceMotion ? nil : .default) {
                            expandedStockId = nil
                        }
                    }
                )
            }
        }
    }

    private func bonusStateText(
        _ stock: StockV2,
        reference: StockReferenceV2?,
        plan: StockBenefitBlockPlan?
    ) -> Text {
        if let plan {
            if plan.isPassive {
                if plan.isMaxed {
                    return Text("Passive, active (\(plan.tierBadgeText))")
                        .foregroundStyle(Board.Tone.ready.ink)
                }
                return Text(plan.tierBadgeText)
                    .foregroundStyle(Board.inkSecondary)
            }

            let tierText = Text(plan.tierBadgeText)
                .foregroundStyle(plan.isMaxed ? Board.Tone.ready.ink : Board.inkSecondary)
            if plan.currentBlocks == 0 {
                return tierText
            }
            let separator = Text(" · ").foregroundStyle(Board.inkSecondary)
            if stock.bonus.available {
                return tierText
                    + separator
                    + Text("Ready")
                        .fontWeight(.medium)
                        .foregroundStyle(Board.Tone.ready.ink)
            }
            return tierText
                + separator
                + Text("\(stock.bonus.progress) / \(stock.bonus.frequency) d")
                    .foregroundStyle(Board.inkSecondary)
        }

        if reference?.bonus.passive == true {
            return Text(stock.bonus.increment > 0 ? "Passive, active" : "Needs more shares")
                .foregroundStyle(stock.bonus.increment > 0 ? Board.Tone.ready.ink : Board.inkSecondary)
        } else if stock.bonus.available {
            return Text("Ready")
                .fontWeight(.medium)
                .foregroundStyle(Board.Tone.ready.ink)
        } else {
            return Text("\(stock.bonus.progress) / \(stock.bonus.frequency) d")
                .foregroundStyle(Board.inkSecondary)
        }
    }

    private func stockRowAccessibilityLabel(
        acronym: String?,
        name: String,
        sharesText: String,
        priceText: String,
        marketValueText: String,
        profitLoss: StockProfitLoss?,
        stock: StockV2,
        reference: StockReferenceV2?,
        plan: StockBenefitBlockPlan?,
        spokenAlert: String?
    ) -> String {
        let title = acronym.map { "\($0) \(name)" } ?? name
        var parts = [title, sharesText, "current price \(priceText)", "market value \(marketValueText)"]
        if let profitLoss {
            parts.append("unrealized P/L \(profitLoss.formatted)")
        }

        if let plan {
            parts.append(plan.accessibilityBlockSummary)
            if !plan.isPassive && plan.currentBlocks > 0 {
                if stock.bonus.available {
                    parts.append("bonus ready")
                } else {
                    parts.append("bonus progress \(stock.bonus.progress) of \(stock.bonus.frequency) days")
                }
            }
        } else if reference?.bonus.passive == true {
            parts.append(stock.bonus.increment > 0 ? "Passive, active" : "Needs more shares")
        } else if stock.bonus.available {
            parts.append("bonus ready, \(stock.bonus.increment) blocks")
        } else {
            parts.append("bonus progress \(stock.bonus.progress) of \(stock.bonus.frequency) days, \(stock.bonus.increment) blocks")
        }

        if let spokenAlert {
            parts.append("price alert \(spokenAlert)")
        }
        if let reference {
            parts.append("Bonus: \(reference.bonus.description)")
        }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Open OC slots (Faction)

struct RecruitingPanel: View {
    @Environment(AppState.self) private var app
    @Environment(\.openMacTornSettings) private var openSettings

    var body: some View {
        if app.companion.enabled.contains(.recruiting) {
            BoardSection(title: "Open OC slots", trailing: { ModuleFreshness(feature: .recruiting) }) {
                ModuleIssues(feature: .recruiting)
                if app.player.organizedCrime != nil {
                    BoardEmptyState(title: "You're already in an OC",
                                    detail: "Recruiting checks resume when you leave it.")
                } else if app.companion.eligibleSlots.isEmpty {
                    BoardEmptyState(
                        title: app.requester.isInFlight("user.recruiting") ? "Checking open slots"
                            : app.companion.fetchedAt["user.recruiting"] == nil ? "No recruiting data yet"
                            : "No open slot at \(app.companion.minimumCPR)% pass rate or better",
                        detail: "The minimum pass rate is set in Settings › Polling & Modules."
                    ) {
                        Button("Modules Settings") { openSettings(.modules) }
                            .buttonStyle(.boardInline)
                            .accessibilityLabel("Open Polling & Modules Settings")
                    }
                } else {
                    ForEach(app.companion.recruiting.filter { $0.status == "Recruiting" }) { crime in
                        let slots = crime.slots.filter { $0.user == nil && $0.checkpointPassRate >= app.companion.minimumCPR }
                        ForEach(Array(slots.enumerated()), id: \.offset) { _, slot in
                            ValueRow(
                                label: slot.positionInfo.label,
                                value: "\(slot.checkpointPassRate)%",
                                detail: Self.slotDetail(
                                    crimeName: crime.name,
                                    slot: slot,
                                    itemName: { app.itemName(for: $0) }
                                )
                            )
                            .accessibilityLabel(
                                Self.slotAccessibilityLabel(
                                    crimeName: crime.name,
                                    slot: slot,
                                    itemName: { app.itemName(for: $0) }
                                )
                            )
                        }
                    }
                    Button("Open organized crimes") { BrowserManager.shared.open(TornLink.factionCrimes) }
                        .buttonStyle(.board)
                        .padding(.top, Board.Space.s)
                }
            }
        }
    }

    static func slotDetail(
        crimeName: String,
        slot: RecruitingCrime.Slot,
        itemName: (Int) -> String
    ) -> String {
        guard let requirement = slot.itemRequirement else {
            return crimeName
        }
        return "\(crimeName) · Requires \(requirement.displayLabel(itemName: itemName))"
    }

    static func slotAccessibilityLabel(
        crimeName: String,
        slot: RecruitingCrime.Slot,
        itemName: (Int) -> String
    ) -> String {
        let base = "\(crimeName), \(slot.positionInfo.label), \(slot.checkpointPassRate) percent pass rate"
        guard let requirement = slot.itemRequirement else {
            return base
        }
        return "\(base), requires \(requirement.displayLabel(itemName: itemName))"
    }
}

// MARK: - Conflict history (Faction)

/// Torn-wide war records, loaded on request: they are large and nobody needs them polled.
struct WarfarePanel: View {
    @Environment(AppState.self) private var app
    @State private var category = WarfareCategory.ranked
    private var endpoint: String { "faction.\(category.rawValue)" }

    var body: some View {
        BoardSection("Conflict history") {
            HStack(spacing: 6) {
                Picker("Category", selection: $category) {
                    ForEach(WarfareCategory.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .controlSize(.small)
                .accessibilityLabel("Category")

                if app.requester.isInFlight(endpoint) {
                    ProgressView().controlSize(.small).frame(width: 28)
                }
                Button("Load") { Task { await app.companion.loadWarfare(category) } }
                    .buttonStyle(.board)
                    .disabled(app.requester.isInFlight(endpoint))
            }
            .padding(.top, 10)
            .padding(.bottom, Board.Space.s)

            if let error = app.companion.errors[endpoint] {
                BoardNotice(tone: .counting, message: error)
            }
            if let rows = app.companion.warfare[category] {
                if rows.isEmpty {
                    BoardEmptyState(title: "No records")
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { row in
                            BoardRow(verticalPadding: 7) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(alignment: .firstTextBaseline) {
                                        Text(row.title)
                                            .font(.boardStrong)
                                            .foregroundStyle(Board.ink)
                                        Spacer(minLength: Board.Space.s)
                                        if row.timestamp > 0 {
                                            Text(Date(timeIntervalSince1970: Double(row.timestamp)), style: .date)
                                                .font(.boardDetail)
                                                .foregroundStyle(Board.inkSecondary)
                                        }
                                    }
                                    Text(row.detail)
                                        .font(.boardCaption)
                                        .foregroundStyle(Board.inkSecondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                }
                if app.companion.nextWarPage[category] != nil {
                    Button("Load older") { Task { await app.companion.loadWarfare(category, more: true) } }
                        .buttonStyle(.board)
                        .disabled(app.requester.isInFlight(endpoint))
                        .padding(.top, Board.Space.s)
                }
            }
        }
    }
}
