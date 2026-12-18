import SwiftUI

/// Live foreign stock table with capacity-based profit estimates, filter/sort controls,
/// and per-country update ages. Shown in the Travel tab only when the user opts in via
/// Settings › Modules.
struct ForeignStockPanel: View {
    @Environment(AppState.self) private var app
    @Binding var flightMethodRawValue: String

    @State private var selectedCountry: TornDestination?
    @State private var search = ""
    @State private var selectedItemType: ForeignStockItemType = .all
    @State private var inStockOnly = false
    @State private var watchedOnly = false
    @State private var selectedSort: ForeignStockSort = .profitPerHour
    @State private var expandedWatchRuleID: String?
    @State private var coordinator = ForeignStockRowCoordinator()

    private struct DiscreteInputs: Equatable {
        let snapshotVersion: UInt
        let capacity: Int
        let flightMethodRawValue: String
        let selectedCountry: TornDestination?
        let selectedItemType: ForeignStockItemType
        let inStockOnly: Bool
        let watchedOnly: Bool
        let watchedRulesVersion: UInt
        let selectedSort: ForeignStockSort
        let usingCompanionShops: Bool
        let catalogLookupsVersion: UInt
        let watchlistPricesVersion: UInt
    }

    private var discreteInputs: DiscreteInputs {
        let usingCompanionShops = !app.companion.shops.isEmpty
        return DiscreteInputs(
            snapshotVersion: app.foreignStocks.snapshotVersion,
            capacity: app.foreignStocks.travelCapacity,
            flightMethodRawValue: flightMethodRawValue,
            selectedCountry: selectedCountry,
            selectedItemType: selectedItemType,
            inStockOnly: inStockOnly,
            watchedOnly: watchedOnly,
            watchedRulesVersion: watchedOnly ? app.foreignStocks.watchRulesVersion : 0,
            selectedSort: selectedSort,
            usingCompanionShops: usingCompanionShops,
            catalogLookupsVersion: usingCompanionShops
                ? app.companion.shopLookupsVersion
                : app.itemCatalogLookupsVersion,
            watchlistPricesVersion: app.watchlist.lowestPricesVersion
        )
    }

    private var selectedFlightMethod: TornDestination.FlightMethod {
        TornDestination.FlightMethod(rawValue: flightMethodRawValue) ?? .standard
    }

    private var capacityBinding: Binding<Int> {
        Binding(
            get: { app.foreignStocks.travelCapacity },
            set: { app.foreignStocks.travelCapacity = $0 }
        )
    }

    var body: some View {
        BoardSection(title: "Foreign stocks", trailing: { freshnessControl }) {
            statusNotices
            controls
            contentBody
        }
        .onAppear {
            preselectDestination()
            app.ensureItemCatalogCacheHydratedIfNeeded()
            scheduleRows(debounced: false)
        }
        .onDisappear {
            coordinator.cancel()
        }
        .onChange(of: search) { _, _ in
            scheduleRows(debounced: true)
        }
        .onChange(of: discreteInputs) { _, _ in
            scheduleRows(debounced: false)
        }
        .task(id: app.foreignStocks.isEnabled) {
            guard app.foreignStocks.isEnabled else { return }
            while !Task.isCancelled && app.foreignStocks.isEnabled {
                await app.foreignStocks.refreshIfDue(isConnected: app.connectivity.isConnected)
                do {
                    try await Task.sleep(for: .seconds(ForeignStockStore.minimumRefreshCooldown))
                } catch {
                    break
                }
            }
        }
    }

    // MARK: - Header freshness & refresh

    @ViewBuilder
    private var freshnessControl: some View {
        let now = app.time.now
        let cooldown = app.foreignStocks.secondsUntilNextRefresh(at: now)
        let canRefresh = app.connectivity.isConnected && cooldown == 0

        if app.foreignStocks.isLoading {
            ProgressView()
                .controlSize(.mini)
                .accessibilityLabel("Loading live foreign stocks")
        } else {
            Button {
                app.foreignStocks.refreshManually(isConnected: app.connectivity.isConnected)
            } label: {
                HStack(spacing: 4) {
                    if let snapshot = app.foreignStocks.snapshot {
                        Text("\(snapshot.provider.displayName) · \(TornFormatter.relativeDate(snapshot.fetchedAt, relativeTo: now, abbreviated: true))")
                    } else {
                        Text("Refresh")
                    }
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 9, weight: .semibold))
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canRefresh)
            .accessibilityLabel("Refresh live foreign stocks")
            .help(cooldown > 0 ? "Refresh available in \(cooldown)s" : "Refresh live foreign stocks")
        }
    }

    // MARK: - Notices

    @ViewBuilder
    private var statusNotices: some View {
        if !app.connectivity.isConnected {
            BoardNotice(
                tone: .counting,
                message: "No internet connection",
                detail: app.foreignStocks.snapshot == nil
                    ? "Live foreign stocks load when you reconnect."
                    : "Showing the last valid stock snapshot."
            )
            .padding(.top, Board.Space.s)
        } else if let notice = app.foreignStocks.statusNotice {
            BoardNotice(tone: .counting, message: notice)
                .padding(.top, Board.Space.s)
        }
    }

    // MARK: - Controls

    private var controls: some View {
        VStack(alignment: .leading, spacing: Board.Space.s) {
            HStack(spacing: Board.Space.s) {
                Stepper(
                    value: capacityBinding,
                    in: ForeignStockLimits.minCapacity...ForeignStockLimits.maxCapacity
                ) {
                    Text("Capacity: \(app.foreignStocks.travelCapacity)")
                        .font(.boardCaption.weight(.medium))
                        .foregroundStyle(Board.ink)
                        .lineLimit(1)
                }
                .controlSize(.small)
                .accessibilityLabel("Travel item capacity")
                .accessibilityValue("\(app.foreignStocks.travelCapacity) items")

                Spacer(minLength: 4)

                Picker("Flight method", selection: $flightMethodRawValue) {
                    ForEach(TornDestination.FlightMethod.allCases, id: \.self) { method in
                        Text(method.rawValue).tag(method.rawValue)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
                .accessibilityLabel("Flight method for profit per hour")
            }

            TextField("Filter item or country", text: $search)
                .textFieldStyle(.board)
                .accessibilityLabel("Filter foreign stock items")

            HStack(spacing: 6) {
                Picker("Country", selection: $selectedCountry) {
                    Text("All countries").tag(TornDestination?.none)
                    ForEach(TornDestination.allCases) { destination in
                        Text(destination.rawValue).tag(Optional(destination))
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .accessibilityLabel("Country filter")

                Picker("Type", selection: $selectedItemType) {
                    ForEach(ForeignStockItemType.allCases) { itemType in
                        Text(itemType.rawValue).tag(itemType)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .accessibilityLabel("Item type filter")
            }

            HStack(spacing: 6) {
                Toggle("In stock only", isOn: $inStockOnly)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.boardDetail)
                    .foregroundStyle(Board.ink)
                    .lineLimit(1)

                Toggle("Watched only", isOn: $watchedOnly)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.boardDetail)
                    .foregroundStyle(Board.ink)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Picker("Sort by", selection: $selectedSort) {
                    ForEach(ForeignStockSort.allCases) { sort in
                        Text(sort.rawValue).tag(sort)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
                .accessibilityLabel("Sort foreign stocks")
            }
        }
        .padding(.top, 10)
        .padding(.bottom, Board.Space.s)
    }

    // MARK: - Table

    @ViewBuilder
    private var contentBody: some View {
        let orphanedRules = ForeignStockCatalog.orphanedWatchRules(
            from: app.foreignStocks.watchRules,
            snapshot: app.foreignStocks.snapshot,
            catalogTypes: activeCatalogLookups.types,
            query: currentFilterQuery
        )

        if let snapshot = app.foreignStocks.snapshot {
            let rows = coordinator.rows
            let totalCount = rows.count + orphanedRules.count
            if rows.isEmpty && orphanedRules.isEmpty && !coordinator.hasComputedRows && coordinator.isComputing {
                BoardEmptyState(
                    title: "Loading live foreign stocks…",
                    detail: "Fetching current quantities from community feeds."
                )
            } else if totalCount == 0 {
                BoardEmptyState(
                    title: watchedOnly && app.foreignStocks.watchRules.isEmpty
                        ? "No watched foreign stocks"
                        : "No foreign stocks match",
                    detail: watchedOnly && app.foreignStocks.watchRules.isEmpty
                        ? "Click the bell on any item to get notified when it restocks."
                        : "Try widening your search, type, or filter settings."
                )
            } else {
                let nowUnix = Int(app.time.now.timeIntervalSince1970)
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        Text("\(TornFormatter.formatNumber(totalCount)) \(totalCount == 1 ? "item" : "items")")
                        Spacer(minLength: 0)
                        Text(selectedSort == .profitPerTrip ? "Profit / trip" : "Profit / hr")
                    }
                    .font(.boardDetail)
                    .foregroundStyle(Board.inkSecondary)
                    .padding(.bottom, 4)
                    .accessibilityHidden(true)

                    Board.hairline.frame(height: 1)

                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { row in
                            stockRow(row, nowUnix: nowUnix)
                        }
                        ForEach(orphanedRules) { rule in
                            orphanedWatchRuleRow(rule)
                        }
                    }

                    Text(footnote(for: snapshot))
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, Board.Space.s)
                }
            }
        } else if !orphanedRules.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text("\(TornFormatter.formatNumber(orphanedRules.count)) \(orphanedRules.count == 1 ? "item" : "items")")
                    Spacer(minLength: 0)
                }
                .font(.boardDetail)
                .foregroundStyle(Board.inkSecondary)
                .padding(.bottom, 4)
                .accessibilityHidden(true)

                Board.hairline.frame(height: 1)

                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(orphanedRules) { rule in
                        orphanedWatchRuleRow(rule)
                    }
                }
            }
        } else if app.foreignStocks.isLoading {
            BoardEmptyState(
                title: "Loading live foreign stocks…",
                detail: "Fetching current quantities from community feeds."
            )
        } else {
            BoardEmptyState(
                title: "Live stock data unavailable",
                detail: "Tap Refresh to try loading from community stock feeds again."
            )
        }
    }

    private func stockRow(_ row: ForeignStockProfitRow, nowUnix: Int) -> some View {
        let entry = row.entry
        let ageText = TornFormatter.timeAgo(since: entry.updatedAt, now: nowUnix) ?? "—"
        let primaryProfit = selectedSort == .profitPerTrip ? row.profitPerTrip : row.profitPerHour
        let primarySuffix = selectedSort == .profitPerTrip ? "/trip" : "/hr"
        let secondaryProfit = selectedSort == .profitPerTrip ? row.profitPerHour : row.profitPerTrip
        let secondarySuffix = selectedSort == .profitPerTrip ? "/hr" : "/trip"
        let watchRule = app.foreignStocks.watchRule(for: entry)
        let isWatched = watchRule != nil
        let isExpanded = isWatched && expandedWatchRuleID == entry.id

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(entry.country.flag)
                            .font(.boardCaption)
                            .accessibilityHidden(true)
                        Text(entry.name)
                            .font(.boardStrong)
                            .foregroundStyle(Board.ink)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(Self.formatSignedMoney(primaryProfit, suffix: primarySuffix))
                            .font(.figureValue)
                            .foregroundStyle(Self.profitColor(primaryProfit))
                            .lineLimit(1)
                            .fixedSize()
                    }

                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(entry.country.rawValue)
                            .foregroundStyle(Board.inkSecondary)
                            .lineLimit(1)
                        Text("·")
                            .foregroundStyle(Board.inkSecondary)
                            .accessibilityHidden(true)
                        Text(entry.quantity > 0 ? "Qty \(TornFormatter.formatNumber(entry.quantity))" : "Out")
                            .foregroundStyle(entry.quantity > 0 ? Board.ink : Board.Tone.alert.ink)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if let watchRule, !isExpanded {
                            if watchRule.enabled {
                                Text("Alert ≥ \(TornFormatter.formatNumber(watchRule.minimumQuantity))")
                                    .foregroundStyle(Board.Tone.counting.ink)
                                    .lineLimit(1)
                            } else {
                                Text("Paused")
                                    .foregroundStyle(Board.inkSecondary)
                                    .lineLimit(1)
                            }
                        } else {
                            Text(ageText)
                                .foregroundStyle(Board.inkSecondary)
                                .lineLimit(1)
                        }
                    }
                    .font(.boardDetail)

                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("Buy \(TornFormatter.formatMoney(entry.buyPrice))")
                        Text("·")
                            .accessibilityHidden(true)
                        if let market = row.marketPrice {
                            Text("Mkt \(TornFormatter.formatMoney(market))")
                        } else {
                            Text("Mkt —")
                        }
                        Spacer(minLength: 4)
                        if let secondaryProfit {
                            Text(Self.formatSignedMoney(secondaryProfit, suffix: secondarySuffix))
                                .foregroundStyle(Self.profitColor(secondaryProfit))
                        } else if let perItem = row.profitPerItem {
                            Text(Self.formatSignedMoney(perItem, suffix: "/ea"))
                                .foregroundStyle(Self.profitColor(perItem))
                        }
                    }
                    .font(.boardDetail)
                    .foregroundStyle(Board.inkSecondary)
                    .lineLimit(1)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilitySummary(for: row, ageText: ageText, watchRule: watchRule))

                watchToggleButton(for: entry, watchRule: watchRule)
            }
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)

            if let watchRule, isExpanded {
                watchRuleEditor(for: watchRule)
            }

            Board.hairline.frame(height: 1)
        }
    }

    private func orphanedWatchRuleRow(_ rule: ForeignStockWatchRule) -> some View {
        let isExpanded = expandedWatchRuleID == rule.id

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(rule.country.flag)
                            .font(.boardCaption)
                            .accessibilityHidden(true)
                        Text(rule.itemName)
                            .font(.boardStrong)
                            .foregroundStyle(Board.ink)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text("—")
                            .font(.figureValue)
                            .foregroundStyle(Board.inkSecondary)
                            .lineLimit(1)
                            .fixedSize()
                    }

                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(rule.country.rawValue)
                            .foregroundStyle(Board.inkSecondary)
                            .lineLimit(1)
                        Text("·")
                            .foregroundStyle(Board.inkSecondary)
                            .accessibilityHidden(true)
                        Text("Not in feed")
                            .foregroundStyle(Board.Tone.alert.ink)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if !isExpanded {
                            if rule.enabled {
                                Text("Alert ≥ \(TornFormatter.formatNumber(rule.minimumQuantity))")
                                    .foregroundStyle(Board.Tone.counting.ink)
                                    .lineLimit(1)
                            } else {
                                Text("Paused")
                                    .foregroundStyle(Board.inkSecondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .font(.boardDetail)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    "\(rule.itemName) in \(rule.country.rawValue), not in current feed, "
                        + (rule.enabled ? "watching for at least \(rule.minimumQuantity)" : "restock alert paused")
                )

                watchRuleToggleButton(for: rule)
            }
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)

            if isExpanded {
                watchRuleEditor(for: rule)
            }

            Board.hairline.frame(height: 1)
        }
    }

    private func watchToggleButton(for entry: ForeignStockEntry, watchRule: ForeignStockWatchRule?) -> some View {
        let iconName: String
        let iconColor: Color
        let label: String
        let helpText: String
        if let watchRule {
            iconName = watchRule.enabled ? "bell.fill" : "bell.slash"
            iconColor = watchRule.enabled ? Board.Tone.counting.ink : Board.inkSecondary
            label = watchRule.enabled
                ? "Edit restock alert for \(entry.name) in \(entry.country.rawValue)"
                : "Edit paused restock alert for \(entry.name) in \(entry.country.rawValue)"
            helpText = watchRule.enabled ? "Edit restock alert" : "Edit paused restock alert"
        } else {
            iconName = "bell"
            iconColor = Board.inkSecondary
            label = "Watch \(entry.name) in \(entry.country.rawValue)"
            helpText = "Watch for restocks"
        }

        return Button {
            if watchRule != nil {
                expandedWatchRuleID = expandedWatchRuleID == entry.id ? nil : entry.id
            } else {
                app.foreignStocks.addWatchRule(for: entry)
                expandedWatchRuleID = entry.id
            }
        } label: {
            Image(systemName: iconName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(iconColor)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(helpText)
    }

    private func watchRuleToggleButton(for rule: ForeignStockWatchRule) -> some View {
        Button {
            expandedWatchRuleID = expandedWatchRuleID == rule.id ? nil : rule.id
        } label: {
            Image(systemName: rule.enabled ? "bell.fill" : "bell.slash")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(rule.enabled ? Board.Tone.counting.ink : Board.inkSecondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            rule.enabled
                ? "Edit restock alert for \(rule.itemName) in \(rule.country.rawValue)"
                : "Edit paused restock alert for \(rule.itemName) in \(rule.country.rawValue)"
        )
        .help(rule.enabled ? "Edit restock alert" : "Edit paused restock alert")
    }

    private func watchRuleEditor(for rule: ForeignStockWatchRule) -> some View {
        let minQuantityBinding = Binding<Int>(
            get: { app.foreignStocks.watchRule(id: rule.id)?.minimumQuantity ?? rule.minimumQuantity },
            set: { app.foreignStocks.updateWatchRule(id: rule.id, minimumQuantity: $0) }
        )
        let enabledBinding = Binding<Bool>(
            get: { app.foreignStocks.watchRule(id: rule.id)?.enabled ?? rule.enabled },
            set: { app.foreignStocks.updateWatchRule(id: rule.id, enabled: $0) }
        )

        return VStack(spacing: 0) {
            Board.hairline.frame(height: 1)
            HStack(spacing: Board.Space.s) {
                HStack(spacing: Board.Space.s) {
                    Text("Alert when Qty ≥")
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                        .lineLimit(1)

                    Text(TornFormatter.formatNumber(rule.minimumQuantity))
                        .font(.figureValue)
                        .foregroundStyle(Board.ink)
                        .lineLimit(1)

                    Stepper(
                        "",
                        value: minQuantityBinding,
                        in: ForeignStockLimits.minWatchQuantity...ForeignStockLimits.maxQuantity
                    )
                    .labelsHidden()
                    .controlSize(.small)
                    .accessibilityLabel("Minimum stock quantity for \(rule.itemName)")
                    .accessibilityValue("\(rule.minimumQuantity)")
                }
                .opacity(rule.enabled ? 1 : 0.55)

                Spacer(minLength: 4)

                Toggle("", isOn: enabledBinding)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                    .accessibilityLabel("Enable restock alert for \(rule.itemName) in \(rule.country.rawValue)")
                    .help(rule.enabled ? "Pause restock alert" : "Resume restock alert")

                Button("Remove") {
                    app.foreignStocks.removeWatchRule(id: rule.id)
                    if expandedWatchRuleID == rule.id {
                        expandedWatchRuleID = nil
                    }
                }
                .buttonStyle(.plain)
                .font(.boardDetail.weight(.medium))
                .foregroundStyle(Board.inkSecondary)
                .accessibilityLabel("Remove watch rule for \(rule.itemName) in \(rule.country.rawValue)")
            }
            .padding(.horizontal, Board.Space.s)
            .padding(.vertical, 6)
            .background(Board.well)
        }
    }

    // MARK: - Helpers

    private var activeCatalogLookups: ItemCatalogLookups {
        !app.companion.shops.isEmpty ? app.companion.shopLookups : app.itemCatalogLookups
    }

    private var currentFilterQuery: ForeignStockFilterQuery {
        ForeignStockFilterQuery(
            capacity: app.foreignStocks.travelCapacity,
            flightMethod: selectedFlightMethod,
            country: selectedCountry,
            search: search,
            itemType: selectedItemType,
            inStockOnly: inStockOnly,
            sort: selectedSort,
            watchedOnly: watchedOnly,
            watchedRuleIDs: watchedOnly ? app.foreignStocks.watchedRuleIDs : []
        )
    }

    private func scheduleRows(debounced: Bool) {
        let usingCompanionShops = !app.companion.shops.isEmpty
        let catalogLookups = activeCatalogLookups
        let tokens = ForeignStockRowCoordinator.VersionTokens(
            snapshotVersion: app.foreignStocks.snapshotVersion,
            usingCompanionShops: usingCompanionShops,
            catalogLookupsVersion: usingCompanionShops
                ? app.companion.shopLookupsVersion
                : app.itemCatalogLookupsVersion,
            watchlistPricesVersion: app.watchlist.lowestPricesVersion
        )
        coordinator.schedule(
            snapshot: app.foreignStocks.snapshot,
            catalogLookups: catalogLookups,
            watchlistPrices: app.watchlist.lowestPricesByItemID,
            query: currentFilterQuery,
            versionTokens: tokens,
            debounced: debounced
        )
    }

    private func preselectDestination() {
        guard selectedCountry == nil,
              let travel = app.player.data?.travel,
              travel.isTraveling || travel.isAbroad,
              let destinationName = travel.destination,
              let destination = TornDestination(rawValue: destinationName) else { return }
        selectedCountry = destination
    }

    private func footnote(for snapshot: ForeignStockSnapshot) -> String {
        let capacity = app.foreignStocks.travelCapacity
        let method = selectedFlightMethod.rawValue.lowercased()
        return "Source: \(snapshot.provider.displayName). Profit assumes \(capacity) \(capacity == 1 ? "item" : "items") and \(method) round-trip times using watchlist or catalog market prices."
    }

    private func accessibilitySummary(
        for row: ForeignStockProfitRow,
        ageText: String,
        watchRule: ForeignStockWatchRule?
    ) -> String {
        let entry = row.entry
        let stockPart = entry.quantity > 0 ? "\(entry.quantity) in stock" : "out of stock"
        let marketPart = row.marketPrice.map { "market \(TornFormatter.formatMoney($0))" } ?? "market price unavailable"
        let tripPart = row.profitPerTrip.map { ", trip profit \(Self.formatSignedMoney($0, suffix: ""))" } ?? ""
        let hourPart = row.profitPerHour.map { ", \(Self.formatSignedMoney($0, suffix: " per hour"))" } ?? ""
        let watchPart = watchRule.map {
            $0.enabled ? ", watching for at least \($0.minimumQuantity)" : ", restock alert paused"
        } ?? ""
        return "\(entry.name) in \(entry.country.rawValue), \(stockPart), buy \(TornFormatter.formatMoney(entry.buyPrice)), \(marketPart)\(tripPart)\(hourPart)\(watchPart), updated \(ageText)"
    }

    private static func formatSignedMoney(_ amount: Int?, suffix: String) -> String {
        guard let amount else { return "—" }
        let prefix = amount > 0 ? "+" : ""
        return "\(prefix)\(TornFormatter.formatMoney(amount))\(suffix)"
    }

    private static func profitColor(_ amount: Int?) -> Color {
        guard let amount else { return Board.inkSecondary }
        if amount > 0 { return Board.Tone.ready.ink }
        if amount < 0 { return Board.Tone.alert.ink }
        return Board.ink
    }
}
