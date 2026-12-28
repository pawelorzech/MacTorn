import SwiftUI

/// Live foreign stock table with capacity-based profit estimates, filter/sort controls,
/// and per-country update ages. Shown in the Travel tab only when the user opts in via
/// Settings › Modules.
struct ForeignStockPanel: View {
    @Environment(AppState.self) private var app
    @Environment(PreferencesStore.self) private var preferences
    @Environment(AppNavigationState.self) private var navigation: AppNavigationState?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var flightMethod: TornDestination.FlightMethod
    let undo: UndoController<RemovedForeignStockWatchRule>

    @State private var selectedCountry: TornDestination?
    @State private var search = ""
    @State private var showFilters = false
    @State private var expandedWatchRuleID: String?
    @State private var coordinator = ForeignStockRowCoordinator()

    private var selectedItemType: ForeignStockItemType { preferences.foreignStockFilters.itemType }
    private var inStockOnly: Bool { preferences.foreignStockFilters.inStockOnly }
    private var watchedOnly: Bool { preferences.foreignStockFilters.watchedOnly }
    private var fitsTimerWindow: Bool { preferences.foreignStockFilters.fitsTimerWindow }
    private var selectedSort: ForeignStockSort { preferences.foreignStockFilters.sort }

    enum TimerConflictState: Equatable {
        case unavailable
        case noActiveDeadlines
        case active([TornDestination: TravelConflictSummary])

        var summaries: [TornDestination: TravelConflictSummary] {
            switch self {
            case .active(let summaries):
                return summaries
            case .unavailable, .noActiveDeadlines:
                return [:]
            }
        }

        var isAvailable: Bool {
            self != .unavailable
        }

        var hasActiveDeadlines: Bool {
            if case .active = self { return true }
            return false
        }

        var toggleHelpText: String {
            switch self {
            case .active:
                return "Hide flights whose round trip overlaps an \(TravelConflictEvaluator.trackedTimerCompactScope) timer."
            case .noActiveDeadlines:
                return "No \(TravelConflictEvaluator.trackedTimerCompactScope) timers right now."
            case .unavailable:
                return "Timer filtering applies only while in Torn."
            }
        }

        var toggleAccessibilityHint: String {
            switch self {
            case .active:
                return "Hides destinations whose round-trip flight overlaps an \(TravelConflictEvaluator.trackedTimerSpokenScope) timer"
            case .noActiveDeadlines:
                return "No \(TravelConflictEvaluator.trackedTimerSpokenScope) timers right now"
            case .unavailable:
                return "Timer filtering applies only while in Torn"
            }
        }
    }

    private struct DiscreteInputs: Equatable {
        let snapshotVersion: UInt
        let capacity: Int
        let flightMethod: TornDestination.FlightMethod
        let selectedCountry: TornDestination?
        let selectedItemType: ForeignStockItemType
        let inStockOnly: Bool
        let watchedOnly: Bool
        let watchedRulesVersion: UInt
        let fitsTimerWindow: Bool
        let conflictingDestinations: Set<TornDestination>
        let selectedSort: ForeignStockSort
        let catalogLookupsVersion: UInt
        let watchlistPricesVersion: UInt
    }

    private var isPlayerInTorn: Bool {
        guard let travel = app.player.data?.travel else { return false }
        return !travel.isTraveling && !travel.isAbroad
    }

    private var timerConflictState: TimerConflictState {
        guard isPlayerInTorn else {
            return .unavailable
        }
        let snapshot = app.makeTravelConflictSnapshot(now: app.time.now)
        let hidden = app.hiddenNextActionCategories
        let activeDeadlines = TravelConflictEvaluator.activeDeadlines(in: snapshot, hidden: hidden)
        guard !activeDeadlines.isEmpty else {
            return .noActiveDeadlines
        }
        let summaries = TravelConflictEvaluator.summariesByDestination(
            method: flightMethod,
            activeDeadlines: activeDeadlines
        )
        return .active(summaries)
    }

    private var isTimerFilterActive: Bool {
        isPlayerInTorn && fitsTimerWindow
    }

    private func activeConflictingDestinations(for conflictState: TimerConflictState) -> Set<TornDestination> {
        guard isTimerFilterActive else { return [] }
        return Set(conflictState.summaries.keys)
    }

    private func discreteInputs(for conflictState: TimerConflictState) -> DiscreteInputs {
        DiscreteInputs(
            snapshotVersion: app.foreignStocks.snapshotVersion,
            capacity: app.foreignStocks.travelCapacity,
            flightMethod: flightMethod,
            selectedCountry: selectedCountry,
            selectedItemType: selectedItemType,
            inStockOnly: inStockOnly,
            watchedOnly: watchedOnly,
            watchedRulesVersion: watchedOnly ? app.foreignStocks.watchRulesVersion : 0,
            fitsTimerWindow: isTimerFilterActive,
            conflictingDestinations: activeConflictingDestinations(for: conflictState),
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
        let conflictState = timerConflictState
        BoardSection(title: "Foreign stocks", trailing: { freshnessControl }) {
            statusNotices
            controls(conflictState: conflictState)
            contentBody(conflictState: conflictState)
        }
        .onAppear {
            preselectDestination()
            app.ensureItemCatalogCacheHydratedIfNeeded()
            scheduleRows(debounced: false, conflictState: conflictState)
        }
        .onDisappear {
            coordinator.cancel()
            undo.reset()
        }
        .onChange(of: search) { _, _ in
            scheduleRows(debounced: true, conflictState: conflictState)
        }
        .onChange(of: discreteInputs(for: conflictState)) { _, _ in
            scheduleRows(debounced: false, conflictState: conflictState)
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
                    enableMutedRestockAlerts(for: state)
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

    private func enableMutedRestockAlerts(for state: ForeignStockAlertDeliveryState) {
        switch state {
        case .masterNotificationsDisabled:
            app.alertPreferences.masterEnabled = true
        case .restockAlertsDisabled:
            app.alertPreferences.foreignStockRestockEnabled = true
        case .active:
            break
        }
    }

    // MARK: - Controls

    static func secondaryFilterCount(
        selectedCountry: TornDestination?,
        selectedItemType: ForeignStockItemType,
        inStockOnly: Bool,
        watchedOnly: Bool,
        fitsTimerWindow: Bool,
        isTimerFilterAvailable: Bool
    ) -> Int {
        var count = 0
        if selectedCountry != nil { count += 1 }
        if selectedItemType != .all { count += 1 }
        if inStockOnly { count += 1 }
        if watchedOnly { count += 1 }
        if isTimerFilterAvailable && fitsTimerWindow { count += 1 }
        return count
    }

    static func filterToggleAccessibilityHint(isExpanded: Bool) -> String {
        isExpanded
            ? "Hides secondary foreign stock filters"
            : "Shows capacity, flight method, country, type, stock, timer window, and sort filters"
    }

    static func footnote(
        provider: ForeignStockProvider,
        capacity: Int,
        flightMethod: TornDestination.FlightMethod
    ) -> String {
        let method = flightMethod.rawValue.lowercased()
        return "Source: \(provider.displayName). Profit assumes \(capacity) \(capacity == 1 ? "item" : "items") and \(method) round-trip times using watchlist or catalog market prices."
    }

    static func clearingFilters(
        _ filters: ForeignStockFilterPreferences,
        isTimerFilterAvailable: Bool
    ) -> ForeignStockFilterPreferences {
        var updated = filters
        updated.itemType = .all
        updated.inStockOnly = false
        updated.watchedOnly = false
        if isTimerFilterAvailable {
            updated.fitsTimerWindow = false
        }
        return updated
    }

    private var activeSecondaryFilterCount: Int {
        Self.secondaryFilterCount(
            selectedCountry: selectedCountry,
            selectedItemType: selectedItemType,
            inStockOnly: inStockOnly,
            watchedOnly: watchedOnly,
            fitsTimerWindow: fitsTimerWindow,
            isTimerFilterAvailable: isPlayerInTorn
        )
    }

    private var hasSearchQuery: Bool {
        !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasNonTimerFilters: Bool {
        hasSearchQuery
            || selectedCountry != nil
            || selectedItemType != .all
            || inStockOnly
            || watchedOnly
    }

    private var hasAnyActiveFilter: Bool {
        hasNonTimerFilters || isTimerFilterActive
    }

    private func resetFilters() {
        search = ""
        clearAllFilters()
    }

    private var filterToggleLabel: String {
        activeSecondaryFilterCount > 0 ? "Filters (\(activeSecondaryFilterCount))" : "Filters"
    }

    private struct ActiveFilterChip: Identifiable {
        let id: String
        let title: String
        let accessibilityLabel: String
        let remove: () -> Void
    }

    private var activeFilterChips: [ActiveFilterChip] {
        var chips: [ActiveFilterChip] = []
        if let country = selectedCountry {
            chips.append(ActiveFilterChip(
                id: "country",
                title: country.rawValue,
                accessibilityLabel: "Remove \(country.rawValue) country filter",
                remove: { selectedCountry = nil }
            ))
        }
        if selectedItemType != .all {
            let title = selectedItemType.rawValue
            chips.append(ActiveFilterChip(
                id: "itemType",
                title: title,
                accessibilityLabel: "Remove \(title) filter",
                remove: { preferences.foreignStockFilters.itemType = .all }
            ))
        }
        if inStockOnly {
            chips.append(ActiveFilterChip(
                id: "inStockOnly",
                title: "In stock only",
                accessibilityLabel: "Remove In stock only filter",
                remove: { preferences.foreignStockFilters.inStockOnly = false }
            ))
        }
        if watchedOnly {
            chips.append(ActiveFilterChip(
                id: "watchedOnly",
                title: "Watched only",
                accessibilityLabel: "Remove Watched only filter",
                remove: { preferences.foreignStockFilters.watchedOnly = false }
            ))
        }
        if isTimerFilterActive {
            chips.append(ActiveFilterChip(
                id: "fitsTimerWindow",
                title: "Fits timer window",
                accessibilityLabel: "Remove Fits timer window filter",
                remove: { preferences.foreignStockFilters.fitsTimerWindow = false }
            ))
        }
        return chips
    }

    private func clearAllFilters() {
        selectedCountry = nil
        preferences.foreignStockFilters = Self.clearingFilters(
            preferences.foreignStockFilters,
            isTimerFilterAvailable: isPlayerInTorn
        )
    }

    private func timerFilterBinding(for conflictState: TimerConflictState) -> Binding<Bool> {
        Binding(
            get: { isTimerFilterActive },
            set: { newValue in
                guard conflictState.isAvailable else { return }
                preferences.foreignStockFilters.fitsTimerWindow = newValue
            }
        )
    }

    private func controls(conflictState: TimerConflictState) -> some View {
        @Bindable var preferences = preferences
        let chips = activeFilterChips

        return VStack(alignment: .leading, spacing: Board.Space.s) {
            HStack(spacing: 6) {
                TextField("Filter item or country", text: $search)
                    .textFieldStyle(.board)
                    .accessibilityLabel("Filter foreign stock items")

                Button {
                    withAnimation(Board.Motion.disclosure(reduceMotion: reduceMotion)) {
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
                .accessibilityHint(Self.filterToggleAccessibilityHint(isExpanded: showFilters))
            }

            if !chips.isEmpty {
                activeFilterChipsStrip(chips)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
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

                        Picker("Sort by", selection: $preferences.foreignStockFilters.sort) {
                            ForEach(ForeignStockSort.allCases) { sort in
                                Text(sort.rawValue).tag(sort)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .fixedSize()
                        .accessibilityLabel("Sort foreign stocks")
                    }

                    HStack(spacing: Board.Space.s) {
                        Text("Flight")
                            .font(.boardCaption.weight(.medium))
                            .foregroundStyle(Board.ink)
                            .lineLimit(1)
                            .accessibilityHidden(true)

                        Spacer(minLength: 4)

                        FlightMethodPicker(selection: $flightMethod)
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

                        Picker("Type", selection: $preferences.foreignStockFilters.itemType) {
                            ForEach(ForeignStockItemType.allCases) { itemType in
                                Text(itemType.rawValue).tag(itemType)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .accessibilityLabel("Item type filter")
                    }

                    HStack(spacing: 6) {
                        Toggle("In stock only", isOn: $preferences.foreignStockFilters.inStockOnly)
                            .toggleStyle(.checkbox)
                            .controlSize(.small)
                            .font(.boardDetail)
                            .foregroundStyle(Board.ink)
                            .lineLimit(1)

                        Toggle("Watched only", isOn: $preferences.foreignStockFilters.watchedOnly)
                            .toggleStyle(.checkbox)
                            .controlSize(.small)
                            .font(.boardDetail)
                            .foregroundStyle(Board.ink)
                            .lineLimit(1)
                    }

                    Toggle("Fits timer window", isOn: timerFilterBinding(for: conflictState))
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.boardDetail)
                        .foregroundStyle(conflictState.hasActiveDeadlines ? Board.ink : Board.inkSecondary)
                        .lineLimit(1)
                        .disabled(!conflictState.isAvailable)
                        .accessibilityHint(conflictState.toggleAccessibilityHint)
                        .help(conflictState.toggleHelpText)
                }
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(Board.Motion.disclosure(reduceMotion: reduceMotion), value: chips.map(\.id))
        .padding(.top, 10)
        .padding(.bottom, Board.Space.s)
    }

    private func activeFilterChipsStrip(_ chips: [ActiveFilterChip]) -> some View {
        WrappingChipLayout(horizontalSpacing: 6, verticalSpacing: 6) {
            ForEach(chips) { chip in
                FilterChip(title: chip.title) {
                    withAnimation(Board.Motion.disclosure(reduceMotion: reduceMotion)) {
                        chip.remove()
                    }
                }
                .accessibilityLabel(chip.accessibilityLabel)
                .accessibilityHint("Removes this active foreign stock filter")
                .help(chip.accessibilityLabel)
                .transition(.opacity)
            }

            if chips.count >= 2 {
                FilterChip(title: "Clear all", isRemovable: false) {
                    withAnimation(Board.Motion.disclosure(reduceMotion: reduceMotion)) {
                        clearAllFilters()
                    }
                }
                .accessibilityLabel("Clear all filters")
                .accessibilityHint("Removes all active foreign stock filters")
                .help("Clear all active filters")
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Table

    @ViewBuilder
    private func contentBody(conflictState: TimerConflictState) -> some View {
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
                if watchedOnly && app.foreignStocks.watchRules.isEmpty {
                    BoardEmptyState(
                        title: "No watched foreign stocks",
                        detail: "Click the bell on any item to get notified when it restocks."
                    )
                } else if coordinator.timerFilterHidesMatches {
                    BoardEmptyState(
                        title: "Active timers block matching flights",
                        detail: "Every matching destination overlaps an active timer. Turn off Fits timer window or widen your filters."
                    ) {
                        HStack(spacing: Board.Space.s) {
                            Button("Turn off timer filter") {
                                withAnimation(Board.Motion.disclosure(reduceMotion: reduceMotion)) {
                                    preferences.foreignStockFilters.fitsTimerWindow = false
                                }
                            }
                            .buttonStyle(.board)

                            if hasNonTimerFilters {
                                Button("Reset filters") {
                                    withAnimation(Board.Motion.disclosure(reduceMotion: reduceMotion)) {
                                        resetFilters()
                                    }
                                }
                                .buttonStyle(.boardInline)
                            }
                        }
                    }
                } else if hasAnyActiveFilter {
                    BoardEmptyState(
                        title: "No foreign stocks match",
                        detail: "Try widening your search, type, or filter settings."
                    ) {
                        Button("Reset filters") {
                            withAnimation(Board.Motion.disclosure(reduceMotion: reduceMotion)) {
                                resetFilters()
                            }
                        }
                        .buttonStyle(.boardInline)
                    }
                } else {
                    BoardEmptyState(
                        title: "No foreign stocks match",
                        detail: "Try widening your search, type, or filter settings."
                    )
                }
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
                            stockRow(
                                row,
                                nowUnix: nowUnix,
                                conflict: conflictState.summaries[row.entry.country]
                            )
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

    private func stockRow(
        _ row: ForeignStockProfitRow,
        nowUnix: Int,
        conflict: TravelConflictSummary?
    ) -> some View {
        let entry = row.entry
        let ageText = TornFormatter.timeAgo(since: entry.updatedAt, now: nowUnix) ?? "—"
        let primaryProfit = selectedSort == .profitPerTrip ? row.profitPerTrip : row.profitPerHour
        let primarySuffix = selectedSort == .profitPerTrip ? "/trip" : "/hr"
        let secondaryProfit = selectedSort == .profitPerTrip ? row.profitPerHour : row.profitPerTrip
        let secondarySuffix = selectedSort == .profitPerTrip ? "/hr" : "/trip"
        let watchRule = app.foreignStocks.watchRule(for: entry)
        let isWatched = watchRule != nil
        let isExpanded = isWatched && expandedWatchRuleID == entry.id
        let cashShortfall = isPlayerInTorn ? row.cashShortfall(cashOnHand: app.player.moneyData?.cash) : nil

        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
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
                            Text(Self.priceLineText(
                                buyPrice: entry.buyPrice,
                                totalBuyCost: row.totalBuyCost,
                                marketPrice: row.marketPrice
                            ))
                            .monospacedDigit()
                            .lineLimit(1)
                            .truncationMode(.tail)
                            Spacer(minLength: 4)
                            if let secondaryProfit {
                                Text(Self.formatSignedMoney(secondaryProfit, suffix: secondarySuffix))
                                    .foregroundStyle(Self.profitColor(secondaryProfit))
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .fixedSize()
                            } else if let perItem = row.profitPerItem {
                                Text(Self.formatSignedMoney(perItem, suffix: "/ea"))
                                    .foregroundStyle(Self.profitColor(perItem))
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                        }
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)

                        if let conflict {
                            Text(conflict.inlineLabel)
                                .font(.boardDetail)
                                .foregroundStyle(conflict.severity.boardTone.ink)
                                .monospacedDigit()
                                .lineLimit(1)
                                .help(conflict.tooltipSummary)
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(
                        Self.accessibilitySummary(
                            for: row,
                            ageText: ageText,
                            watchRule: watchRule,
                            isRestockDeliveryMuted: isRestockDeliveryMuted,
                            conflict: conflict,
                            cashShortfall: cashShortfall
                        )
                    )

                    watchToggleButton(for: entry, watchRule: watchRule)
                }

                if let cashShortfall {
                    HStack(alignment: .firstTextBaseline, spacing: Board.Space.s) {
                        Text(Self.cashShortfallText(shortfall: cashShortfall, capacity: row.capacity))
                            .font(.boardDetail)
                            .foregroundStyle(Board.Tone.counting.ink)
                            .monospacedDigit()
                            .lineLimit(1)
                            .accessibilityHidden(true)
                        Spacer(minLength: 4)
                        Button("Open Vault") {
                            openTorn(TornLink.properties)
                        }
                        .buttonStyle(.boardInline)
                        .accessibilityLabel("Open Vault for \(entry.name)")
                        .accessibilityHint("Opens Torn properties in your browser to withdraw cash")
                    }
                }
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
            withAnimation(Board.Motion.disclosure(reduceMotion: reduceMotion)) {
                if watchRule != nil {
                    expandedWatchRuleID = expandedWatchRuleID == entry.id ? nil : entry.id
                } else {
                    app.foreignStocks.addWatchRule(for: entry)
                    expandedWatchRuleID = entry.id
                }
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
            withAnimation(Board.Motion.disclosure(reduceMotion: reduceMotion)) {
                expandedWatchRuleID = expandedWatchRuleID == rule.id ? nil : rule.id
            }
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
                removeWatchRuleWithUndo(rule)
            }
        )
        .id(rule.id)
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
    }

    private func removeWatchRuleWithUndo(_ rule: ForeignStockWatchRule) {
        guard let index = app.foreignStocks.watchRules.firstIndex(where: { $0.id == rule.id }) else {
            return
        }
        let removed = app.foreignStocks.watchRules[index]
        let pending = RemovedForeignStockWatchRule(rule: removed, index: index)
        undo.schedule(
            pending,
            reduceMotion: reduceMotion,
            announcement: pending.scheduleAnnouncement
        ) {
            app.foreignStocks.removeWatchRule(id: removed.id)
            if expandedWatchRuleID == removed.id {
                expandedWatchRuleID = nil
            }
        }
    }

    // MARK: - Helpers

    private var isRestockDeliveryMuted: Bool {
        app.foreignStockAlertDeliveryState.isMuted
    }

    private func watchAccessibilityFragment(for rule: ForeignStockWatchRule) -> String {
        Self.watchAccessibilityFragment(for: rule, isRestockDeliveryMuted: isRestockDeliveryMuted)
    }

    private static func watchAccessibilityFragment(
        for rule: ForeignStockWatchRule,
        isRestockDeliveryMuted: Bool
    ) -> String {
        guard rule.enabled else { return "restock alert paused" }
        if isRestockDeliveryMuted {
            return "restock alert muted, threshold \(rule.minimumQuantity)"
        }
        return "watching for at least \(rule.minimumQuantity)"
    }

    private var activeCatalogLookups: ItemCatalogLookups {
        app.referenceCatalog.itemCatalogLookups
    }

    private func filterQuery(for conflictState: TimerConflictState) -> ForeignStockFilterQuery {
        ForeignStockFilterQuery(
            capacity: app.foreignStocks.travelCapacity,
            flightMethod: flightMethod,
            country: selectedCountry,
            search: search,
            itemType: selectedItemType,
            inStockOnly: inStockOnly,
            sort: selectedSort,
            watchedOnly: watchedOnly,
            watchedRuleIDs: watchedOnly ? app.foreignStocks.watchedRuleIDs : [],
            fitsTimerWindow: isTimerFilterActive,
            conflictingDestinations: activeConflictingDestinations(for: conflictState)
        )
    }

    private func scheduleRows(debounced: Bool, conflictState: TimerConflictState) {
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
            query: filterQuery(for: conflictState),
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
        Self.footnote(
            provider: snapshot.provider,
            capacity: app.foreignStocks.travelCapacity,
            flightMethod: flightMethod
        )
    }

    static func priceLineText(buyPrice: Int, totalBuyCost: Int?, marketPrice: Int?) -> String {
        var parts = ["Buy \(TornFormatter.formatMoney(buyPrice))"]
        if let totalBuyCost {
            parts.append("Load \(TornFormatter.formatMoney(totalBuyCost))")
        }
        if let marketPrice {
            parts.append("Mkt \(TornFormatter.formatMoney(marketPrice))")
        } else {
            parts.append("Mkt —")
        }
        return parts.joined(separator: " · ")
    }

    static func cashShortfallText(shortfall: Int, capacity: Int) -> String {
        let unit = capacity == 1 ? "item" : "items"
        return "Short \(TornFormatter.formatMoney(shortfall)) for \(TornFormatter.formatNumber(capacity)) \(unit)"
    }

    static func accessibilitySummary(
        for row: ForeignStockProfitRow,
        ageText: String,
        watchRule: ForeignStockWatchRule?,
        isRestockDeliveryMuted: Bool = false,
        conflict: TravelConflictSummary?,
        cashShortfall: Int? = nil
    ) -> String {
        let entry = row.entry
        let stockPart = entry.quantity > 0 ? "\(entry.quantity) in stock" : "out of stock"
        let loadPart = row.totalBuyCost.map { ", load cost \(TornFormatter.formatMoney($0))" } ?? ""
        let marketPart = row.marketPrice.map { "market \(TornFormatter.formatMoney($0))" } ?? "market price unavailable"
        let tripPart = row.profitPerTrip.map { ", trip profit \(Self.formatSignedMoney($0, suffix: ""))" } ?? ""
        let hourPart = row.profitPerHour.map { ", \(Self.formatSignedMoney($0, suffix: " per hour"))" } ?? ""
        let durationPart = ", \(TornFormatter.spokenDuration(row.roundTripMinutes * 60)) round trip"
        let shortfallPart = cashShortfall.map {
            let unit = row.capacity == 1 ? "item" : "items"
            return ", short \(TornFormatter.formatMoney($0)) for \(TornFormatter.formatNumber(row.capacity)) \(unit)"
        } ?? ""
        let conflictPart = conflict.map { ", \($0.spokenSummary)" } ?? ""
        let watchPart = watchRule.map { ", \(Self.watchAccessibilityFragment(for: $0, isRestockDeliveryMuted: isRestockDeliveryMuted))" } ?? ""
        return "\(entry.name) in \(entry.country.rawValue), \(stockPart), buy \(TornFormatter.formatMoney(entry.buyPrice))\(loadPart), \(marketPart)\(tripPart)\(hourPart)\(durationPart)\(shortfallPart)\(conflictPart)\(watchPart), updated \(ageText)"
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

struct RemovedForeignStockWatchRule: Equatable {
    let rule: ForeignStockWatchRule
    let index: Int

    var message: String {
        "\(rule.itemName) (\(rule.country.rawValue)) watch removed"
    }

    var scheduleAnnouncement: String {
        "\(message). Undo available."
    }

    var restoreAnnouncement: String {
        "\(rule.itemName) (\(rule.country.rawValue)) watch restored."
    }
}

private struct ForeignStockWatchRuleEditor: View {
    private static let quantityRange = ForeignStockLimits.minWatchQuantity...ForeignStockLimits.maxQuantity

    let rule: ForeignStockWatchRule
    let travelCapacity: Int
    let onUpdateQuantity: (Int) -> Void
    let onUpdateEnabled: (Bool) -> Void
    let onRemove: () -> Void

    @State private var quantityText: String
    @State private var quantityError: String?

    init(
        rule: ForeignStockWatchRule,
        travelCapacity: Int,
        onUpdateQuantity: @escaping (Int) -> Void,
        onUpdateEnabled: @escaping (Bool) -> Void,
        onRemove: @escaping () -> Void
    ) {
        self.rule = rule
        self.travelCapacity = travelCapacity
        self.onUpdateQuantity = onUpdateQuantity
        self.onUpdateEnabled = onUpdateEnabled
        self.onRemove = onRemove
        self._quantityText = State(initialValue: String(rule.minimumQuantity))
    }

    private var stepperBinding: Binding<Int> {
        Binding(
            get: { rule.minimumQuantity },
            set: { newValue in
                quantityText = String(newValue)
                quantityError = nil
                onUpdateQuantity(newValue)
            }
        )
    }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { rule.enabled },
            set: { onUpdateEnabled($0) }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            Board.hairline.frame(height: 1)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    HStack(spacing: 6) {
                        Text("Qty ≥")
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                            .lineLimit(1)

                        TextField("Qty", text: $quantityText)
                            .textFieldStyle(.board)
                            .monospacedDigit()
                            .frame(width: 78)
                            .accessibilityLabel("Minimum stock quantity for \(rule.itemName)")
                            .onChange(of: quantityText) { _, newValue in
                                handleQuantityInputChange(newValue)
                            }
                            .onSubmit {
                                commitQuantityInput()
                            }

                        Stepper("", value: stepperBinding, in: Self.quantityRange)
                            .labelsHidden()
                            .controlSize(.small)
                            .accessibilityLabel("Adjust minimum stock quantity for \(rule.itemName)")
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

                    Button("Remove", action: onRemove)
                        .buttonStyle(.plain)
                        .font(.boardDetail.weight(.medium))
                        .foregroundStyle(Board.inkSecondary)
                        .accessibilityLabel("Remove watch rule for \(rule.itemName) in \(rule.country.rawValue)")
                }

                if let quantityError {
                    Text(quantityError)
                        .font(.boardDetail)
                        .foregroundStyle(Board.Tone.alert.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("Minimum quantity error: \(quantityError)")
                }

                HStack(spacing: 4) {
                    ForEach(ForeignStockLimits.watchQuantityPresets(travelCapacity: travelCapacity)) { preset in
                        let isSelected = rule.minimumQuantity == preset.quantity && quantityError == nil
                        Button {
                            applyPreset(preset.quantity)
                        } label: {
                            Text(preset.title)
                                .font(.boardDetail.weight(isSelected ? .semibold : .medium))
                                .lineLimit(1)
                                .foregroundStyle(isSelected ? Board.onAccent : Board.inkSecondary)
                                .padding(.horizontal, 7)
                                .frame(minHeight: 22)
                                .background(
                                    isSelected ? Board.accent : Board.surface,
                                    in: RoundedRectangle(cornerRadius: Board.Radius.small)
                                )
                                .overlay {
                                    RoundedRectangle(cornerRadius: Board.Radius.small)
                                        .strokeBorder(isSelected ? Board.accent : Board.outline, lineWidth: 1)
                                }
                                .contentShape(RoundedRectangle(cornerRadius: Board.Radius.small))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Set minimum quantity for \(rule.itemName) to \(preset.accessibilityLabel)")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
                .opacity(rule.enabled ? 1 : 0.55)
            }
            .padding(.horizontal, Board.Space.s)
            .padding(.vertical, 6)
            .background(Board.well)
        }
        .onChange(of: rule.minimumQuantity) { _, newValue in
            if BoundedIntegerInput.value(from: quantityText, in: Self.quantityRange) != newValue {
                quantityText = String(newValue)
                quantityError = nil
            }
        }
    }

    private func handleQuantityInputChange(_ newValue: String) {
        if let parsed = BoundedIntegerInput.value(from: newValue, in: Self.quantityRange) {
            quantityError = nil
            if parsed != rule.minimumQuantity {
                onUpdateQuantity(parsed)
            }
        } else {
            quantityError = BoundedIntegerInput.errorMessage(for: newValue, in: Self.quantityRange)
        }
    }

    private func commitQuantityInput() {
        if let parsed = BoundedIntegerInput.value(from: quantityText, in: Self.quantityRange) {
            quantityText = String(parsed)
            quantityError = nil
            if parsed != rule.minimumQuantity {
                onUpdateQuantity(parsed)
            }
        } else {
            quantityError = BoundedIntegerInput.errorMessage(for: quantityText, in: Self.quantityRange)
        }
    }

    private func applyPreset(_ quantity: Int) {
        quantityText = String(quantity)
        quantityError = nil
        if quantity != rule.minimumQuantity {
            onUpdateQuantity(quantity)
        }
    }
}

private struct WrappingChipLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        arrange(maxWidth: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let arrangement = arrange(maxWidth: bounds.width, subviews: subviews)
        for (index, origin) in arrangement.origins.enumerated() where index < subviews.count {
            let size = arrangement.sizes[index]
            subviews[index].place(
                at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                proposal: ProposedViewSize(size)
            )
        }
    }

    private struct Arrangement {
        let size: CGSize
        let origins: [CGPoint]
        let sizes: [CGSize]
    }

    private func arrange(maxWidth: CGFloat, subviews: Subviews) -> Arrangement {
        var origins: [CGPoint] = []
        var sizes: [CGSize] = []
        origins.reserveCapacity(subviews.count)
        sizes.reserveCapacity(subviews.count)

        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var lineHeight: CGFloat = 0
        var totalWidth: CGFloat = 0

        let clampedMaxWidth = maxWidth.isFinite && maxWidth > 0 ? maxWidth : .infinity

        for subview in subviews {
            let measured = subview.sizeThatFits(
                ProposedViewSize(width: clampedMaxWidth.isFinite ? clampedMaxWidth : nil, height: nil)
            )
            let itemWidth = clampedMaxWidth.isFinite ? min(measured.width, clampedMaxWidth) : measured.width
            let itemSize = CGSize(width: itemWidth, height: measured.height)

            if currentX > 0 && currentX + itemSize.width > clampedMaxWidth {
                currentX = 0
                currentY += lineHeight + verticalSpacing
                lineHeight = 0
            }

            origins.append(CGPoint(x: currentX, y: currentY))
            sizes.append(itemSize)

            currentX += itemSize.width + horizontalSpacing
            lineHeight = max(lineHeight, itemSize.height)
            totalWidth = max(totalWidth, currentX - horizontalSpacing)
        }

        let totalHeight = subviews.isEmpty ? 0 : currentY + lineHeight
        let resolvedWidth = clampedMaxWidth.isFinite ? min(totalWidth, clampedMaxWidth) : totalWidth
        return Arrangement(
            size: CGSize(width: resolvedWidth, height: totalHeight),
            origins: origins,
            sizes: sizes
        )
    }
}
