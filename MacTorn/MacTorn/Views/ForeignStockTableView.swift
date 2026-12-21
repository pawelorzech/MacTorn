import SwiftUI

/// Renders the filtered foreign stock profit table, orphaned watch rules, and inline
/// watch rule toggles/editors for `ForeignStockPanel`.
struct ForeignStockTableView: View {
    @Environment(AppState.self) private var app

    let coordinator: ForeignStockRowCoordinator
    let flightMethod: TornDestination.FlightMethod
    let selectedSort: ForeignStockSort
    let watchedOnly: Bool
    @Binding var expandedWatchRuleID: String?
    let onRemoveWatchRule: (ForeignStockWatchRule) -> Void

    private var isRestockDeliveryMuted: Bool {
        app.foreignStockAlertDeliveryState.isMuted
    }

    var body: some View {
        let orphanedRules = coordinator.orphanedWatchRules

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
                        Text(TornFormatter.formatSignedMoney(primaryProfit, suffix: primarySuffix))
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
                                if isRestockDeliveryMuted {
                                    Text("Muted")
                                        .foregroundStyle(Board.inkSecondary)
                                        .lineLimit(1)
                                } else {
                                    Text("Alert ≥ \(TornFormatter.formatNumber(watchRule.minimumQuantity))")
                                        .foregroundStyle(Board.Tone.counting.ink)
                                        .lineLimit(1)
                                }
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
                            Text(TornFormatter.formatSignedMoney(secondaryProfit, suffix: secondarySuffix))
                                .foregroundStyle(Self.profitColor(secondaryProfit))
                        } else if let perItem = row.profitPerItem {
                            Text(TornFormatter.formatSignedMoney(perItem, suffix: "/ea"))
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
                                if isRestockDeliveryMuted {
                                    Text("Muted")
                                        .foregroundStyle(Board.inkSecondary)
                                        .lineLimit(1)
                                } else {
                                    Text("Alert ≥ \(TornFormatter.formatNumber(rule.minimumQuantity))")
                                        .foregroundStyle(Board.Tone.counting.ink)
                                        .lineLimit(1)
                                }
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
                        + watchAccessibilityFragment(for: rule)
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
            let isEffectivelyActive = watchRule.enabled && !isRestockDeliveryMuted
            iconName = isEffectivelyActive ? "bell.fill" : "bell.slash"
            iconColor = isEffectivelyActive ? Board.Tone.counting.ink : Board.inkSecondary
            if !watchRule.enabled {
                label = "Edit paused restock alert for \(entry.name) in \(entry.country.rawValue)"
                helpText = "Edit paused restock alert"
            } else if isRestockDeliveryMuted {
                label = "Edit muted restock alert for \(entry.name) in \(entry.country.rawValue)"
                helpText = "Edit muted restock alert"
            } else {
                label = "Edit restock alert for \(entry.name) in \(entry.country.rawValue)"
                helpText = "Edit restock alert"
            }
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
        let isEffectivelyActive = rule.enabled && !isRestockDeliveryMuted
        let label: String
        let helpText: String
        if !rule.enabled {
            label = "Edit paused restock alert for \(rule.itemName) in \(rule.country.rawValue)"
            helpText = "Edit paused restock alert"
        } else if isRestockDeliveryMuted {
            label = "Edit muted restock alert for \(rule.itemName) in \(rule.country.rawValue)"
            helpText = "Edit muted restock alert"
        } else {
            label = "Edit restock alert for \(rule.itemName) in \(rule.country.rawValue)"
            helpText = "Edit restock alert"
        }

        return Button {
            expandedWatchRuleID = expandedWatchRuleID == rule.id ? nil : rule.id
        } label: {
            Image(systemName: isEffectivelyActive ? "bell.fill" : "bell.slash")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isEffectivelyActive ? Board.Tone.counting.ink : Board.inkSecondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(helpText)
    }

    private func watchRuleEditor(for rule: ForeignStockWatchRule) -> some View {
        ForeignStockWatchRuleEditor(
            rule: rule,
            travelCapacity: app.foreignStocks.travelCapacity,
            onUpdateQuantity: { newQuantity in
                app.foreignStocks.updateWatchRule(id: rule.id, minimumQuantity: newQuantity)
            },
            onUpdateEnabled: { newEnabled in
                app.foreignStocks.updateWatchRule(id: rule.id, enabled: newEnabled)
            },
            onRemove: {
                onRemoveWatchRule(rule)
            }
        )
        .id(rule.id)
    }

    // MARK: - Formatting & Accessibility

    private func watchAccessibilityFragment(for rule: ForeignStockWatchRule) -> String {
        guard rule.enabled else { return "restock alert paused" }
        if isRestockDeliveryMuted {
            return "restock alert muted, threshold \(rule.minimumQuantity)"
        }
        return "watching for at least \(rule.minimumQuantity)"
    }

    private func footnote(for snapshot: ForeignStockSnapshot) -> String {
        let capacity = app.foreignStocks.travelCapacity
        let method = flightMethod.rawValue.lowercased()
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
        let tripPart = row.profitPerTrip.map { ", trip profit \(TornFormatter.formatSignedMoney($0, suffix: ""))" } ?? ""
        let hourPart = row.profitPerHour.map { ", \(TornFormatter.formatSignedMoney($0, suffix: " per hour"))" } ?? ""
        let watchPart = watchRule.map { ", \(watchAccessibilityFragment(for: $0))" } ?? ""
        return "\(entry.name) in \(entry.country.rawValue), \(stockPart), buy \(TornFormatter.formatMoney(entry.buyPrice)), \(marketPart)\(tripPart)\(hourPart)\(watchPart), updated \(ageText)"
    }

    private static func profitColor(_ amount: Int?) -> Color {
        guard let amount else { return Board.inkSecondary }
        if amount > 0 { return Board.Tone.ready.ink }
        if amount < 0 { return Board.Tone.alert.ink }
        return Board.ink
    }
}
