import SwiftUI

/// Live foreign stock table with capacity-based profit estimates, filter/sort controls,
/// and per-country update ages. Shown in the Travel tab only when the user opts in via
/// Settings › Modules.
struct ForeignStockPanel: View {
    @Environment(AppState.self) private var app
    @Environment(AppNavigationState.self) private var navigation: AppNavigationState?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var flightMethod: TornDestination.FlightMethod

    @State private var selectedCountry: TornDestination?
    @State private var search = ""
    @State private var selectedItemType: ForeignStockItemType = .all
    @State private var inStockOnly = false
    @State private var watchedOnly = false
    @State private var selectedSort: ForeignStockSort = .profitPerHour
    @State private var showFilters = false
    @State private var expandedWatchRuleID: String?
    @State private var coordinator = ForeignStockRowCoordinator()
    @State private var undo = UndoController<RemovedForeignStockWatchRule>()

    private struct DiscreteInputs: Equatable {
        let snapshotVersion: UInt
        let capacity: Int
        let flightMethod: TornDestination.FlightMethod
        let selectedCountry: TornDestination?
        let selectedItemType: ForeignStockItemType
        let inStockOnly: Bool
        let watchedOnly: Bool
        let watchedRulesVersion: UInt
        let selectedSort: ForeignStockSort
        let catalogLookupsVersion: UInt
        let watchlistPricesVersion: UInt
    }

    private var discreteInputs: DiscreteInputs {
        DiscreteInputs(
            snapshotVersion: app.foreignStocks.snapshotVersion,
            capacity: app.foreignStocks.travelCapacity,
            flightMethod: flightMethod,
            selectedCountry: selectedCountry,
            selectedItemType: selectedItemType,
            inStockOnly: inStockOnly,
            watchedOnly: watchedOnly,
            watchedRulesVersion: watchedOnly ? app.foreignStocks.watchRulesVersion : 0,
            selectedSort: selectedSort,
            catalogLookupsVersion: app.referenceCatalog.itemCatalogLookupsVersion,
            watchlistPricesVersion: app.watchlist.lowestPricesVersion
        )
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
            PendingUndoBanner(controller: undo, message: \.message) {
                undoRemovedWatchRule()
            }
            .padding(.top, undo.pending == nil ? 0 : Board.Space.s)
            controls
            ForeignStockTableView(
                coordinator: coordinator,
                flightMethod: flightMethod,
                selectedSort: selectedSort,
                watchedOnly: watchedOnly,
                expandedWatchRuleID: $expandedWatchRuleID,
                onRemoveWatchRule: removeWatchRuleWithUndo
            )
        }
        .onAppear {
            preselectDestination()
            app.ensureItemCatalogCacheHydratedIfNeeded()
            scheduleRows(debounced: false)
        }
        .onDisappear {
            coordinator.cancel()
            undo.reset()
        }
        .onChange(of: search) { _, _ in
            scheduleRows(debounced: true)
        }
        .onChange(of: discreteInputs) { _, _ in
            scheduleRows(debounced: false)
        }
        .task(id: app.foreignStocks.isEnabled) {
            await app.foreignStocks.runPanelRefreshLoop(isConnected: { app.connectivity.isConnected })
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

        if app.foreignStocks.hasActiveWatchRules,
           app.foreignStockAlertDeliveryState.isMuted {
            mutedAlertNotice(for: app.foreignStockAlertDeliveryState)
                .padding(.top, Board.Space.s)
        }
    }

    private func mutedAlertNotice(for state: ForeignStockAlertDeliveryState) -> some View {
        let detail: String
        let enableAccessibilityLabel: String
        switch state {
        case .masterNotificationsDisabled:
            detail = "All notifications are turned off in Settings."
            enableAccessibilityLabel = "Turn on all notifications"
        case .restockAlertsDisabled:
            detail = "Foreign stock restock alerts are turned off in Settings."
            enableAccessibilityLabel = "Turn on foreign stock restock alerts"
        case .active:
            detail = ""
            enableAccessibilityLabel = "Turn on"
        }

        return BoardNotice(
            tone: .idle,
            message: "Restock alerts are muted",
            detail: detail
        ) {
            VStack(alignment: .trailing, spacing: 4) {
                Button("Turn on") {
                    app.enableMutedRestockAlerts(for: state)
                }
                .buttonStyle(.boardInline)
                .accessibilityLabel(enableAccessibilityLabel)

                if let navigation {
                    Button("Settings") {
                        navigation.showSettings(.notifications)
                    }
                    .buttonStyle(.boardInline)
                    .accessibilityLabel("Open notification settings")
                }
            }
        }
    }

    // MARK: - Controls

    private var activeSecondaryFilterCount: Int {
        var count = 0
        if selectedCountry != nil { count += 1 }
        if selectedItemType != .all { count += 1 }
        if inStockOnly { count += 1 }
        if watchedOnly { count += 1 }
        return count
    }

    private var filterToggleLabel: String {
        activeSecondaryFilterCount > 0 ? "Filters (\(activeSecondaryFilterCount))" : "Filters"
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: Board.Space.s) {
            HStack(spacing: 6) {
                TextField("Filter item or country", text: $search)
                    .textFieldStyle(.board)
                    .accessibilityLabel("Filter foreign stock items")

                Button {
                    withAnimation(reduceMotion ? nil : .default) {
                        showFilters.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 11, weight: .medium))
                            .accessibilityHidden(true)
                        Text(filterToggleLabel)
                        Image(systemName: showFilters ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .accessibilityHidden(true)
                    }
                }
                .buttonStyle(.board)
                .fixedSize()
                .accessibilityLabel(
                    activeSecondaryFilterCount > 0
                        ? "Filters, \(activeSecondaryFilterCount) active"
                        : "Filters"
                )
                .accessibilityValue(showFilters ? "Expanded" : "Collapsed")
                .accessibilityHint(
                    showFilters
                        ? "Hides secondary foreign stock filters"
                        : "Shows capacity, country, type, stock, and sort filters"
                )
            }

            if showFilters {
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
                    }
                }
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.top, 10)
        .padding(.bottom, Board.Space.s)
    }

    // MARK: - Watch Rule Undo & Row Scheduling

    private func removeWatchRuleWithUndo(_ rule: ForeignStockWatchRule) {
        guard let index = app.foreignStocks.watchRules.firstIndex(where: { $0.id == rule.id }) else {
            return
        }
        let removed = app.foreignStocks.watchRules[index]
        undo.schedule(
            RemovedForeignStockWatchRule(rule: removed, index: index),
            reduceMotion: reduceMotion
        ) {
            app.foreignStocks.removeWatchRule(id: removed.id)
            if expandedWatchRuleID == removed.id {
                expandedWatchRuleID = nil
            }
        }
    }

    private func undoRemovedWatchRule() {
        undo.undo(reduceMotion: reduceMotion) { removed in
            app.foreignStocks.restoreWatchRule(removed.rule, at: removed.index)
        }
    }

    private var activeCatalogLookups: ItemCatalogLookups {
        app.referenceCatalog.itemCatalogLookups
    }

    private var currentFilterQuery: ForeignStockFilterQuery {
        ForeignStockFilterQuery(
            capacity: app.foreignStocks.travelCapacity,
            flightMethod: flightMethod,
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
        let catalogLookups = activeCatalogLookups
        let tokens = ForeignStockRowCoordinator.VersionTokens(
            snapshotVersion: app.foreignStocks.snapshotVersion,
            catalogLookupsVersion: app.referenceCatalog.itemCatalogLookupsVersion,
            watchlistPricesVersion: app.watchlist.lowestPricesVersion,
            watchRulesVersion: watchedOnly ? app.foreignStocks.watchRulesVersion : 0
        )
        coordinator.schedule(
            snapshot: app.foreignStocks.snapshot,
            catalogLookups: catalogLookups,
            watchlistPrices: app.watchlist.lowestPricesByItemID,
            watchRules: watchedOnly ? app.foreignStocks.watchRules : [],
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
}
