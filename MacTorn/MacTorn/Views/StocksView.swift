import SwiftUI

extension StockProfitLoss {
    var boardTone: Board.Tone? {
        switch direction {
        case .gain: return .ready
        case .loss: return .alert
        case .flat: return nil
        }
    }
}

/// Undoable stock alert mutations shared between owned holdings and watched stocks.
enum PendingStockAlertUndo: Equatable {
    case targetsCleared(rule: StockPriceAlertRule, label: String)
    case watchRemoved(rule: StockPriceAlertRule, label: String)

    var rule: StockPriceAlertRule {
        switch self {
        case .targetsCleared(let rule, _), .watchRemoved(let rule, _):
            return rule
        }
    }

    var message: String {
        switch self {
        case .targetsCleared(_, let label):
            return "\(label) price alert cleared"
        case .watchRemoved(_, let label):
            return "\(label) removed from watched stocks"
        }
    }

    var scheduleAnnouncement: String {
        "\(message). Undo available."
    }

    var expectsRemovedRule: Bool {
        switch self {
        case .targetsCleared:
            return false
        case .watchRemoved:
            return true
        }
    }

    var restoreAnnouncement: String {
        switch self {
        case .targetsCleared(_, let label):
            return "\(label) price alert restored."
        case .watchRemoved(_, let label):
            return "\(label) restored to watched stocks."
        }
    }
}

extension UndoController where Pending == PendingStockAlertUndo {
    /// Clears a pending undo when the same stock is edited or re-added before the undo
    /// window expires, preventing Undo from overwriting the newer rule.
    func invalidateIfMatching(stockId: Int, reduceMotion: Bool) {
        guard pending?.rule.stockId == stockId else { return }
        withAnimation(reduceMotion ? nil : .default) {
            reset()
        }
    }
}

/// Compact badge showing active buy-below / sell-above targets on a stock row.
struct StockAlertBadge: View {
    let summary: String
    let spokenSummary: String

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "bell.fill")
                .font(.system(size: 9, weight: .semibold))
            Text(summary)
                .font(.system(size: 10, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
        }
        .foregroundStyle(Board.accent)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .overlay {
            RoundedRectangle(cornerRadius: Board.Radius.small)
                .strokeBorder(Board.outline, lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Price alert \(spokenSummary)")
    }
}

/// Recessed inline editor for configuring buy-below and sell-above price targets on a stock row.
struct StockPriceAlertEditor: View {
    let stockId: Int
    let rule: StockPriceAlertRule?
    var showsRemoveWatch: Bool = false
    let onSave: (Double?, Double?) -> Void
    let onClear: () -> Void
    var onRemoveWatch: (() -> Void)? = nil

    @State private var buyBelowText: String
    @State private var sellAboveText: String
    @State private var validationError: String?

    init(
        stockId: Int,
        rule: StockPriceAlertRule?,
        showsRemoveWatch: Bool = false,
        onSave: @escaping (Double?, Double?) -> Void,
        onClear: @escaping () -> Void,
        onRemoveWatch: (() -> Void)? = nil
    ) {
        self.stockId = stockId
        self.rule = rule
        self.showsRemoveWatch = showsRemoveWatch
        self.onSave = onSave
        self.onClear = onClear
        self.onRemoveWatch = onRemoveWatch
        _buyBelowText = State(initialValue: StockTargetPriceInput.formatForEditor(rule?.priceFalls))
        _sellAboveText = State(initialValue: StockTargetPriceInput.formatForEditor(rule?.priceReaches))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Board.Space.s) {
            HStack(alignment: .top, spacing: Board.Space.s) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Buy below ($)")
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                    TextField("e.g. 690.00", text: $buyBelowText)
                        .textFieldStyle(.board)
                        .monospacedDigit()
                        .accessibilityLabel("Buy below price in dollars")
                        .onChange(of: buyBelowText) { _, _ in
                            validationError = nil
                        }
                        .onSubmit {
                            save()
                        }
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("Sell above ($)")
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                    TextField("e.g. 750.00", text: $sellAboveText)
                        .textFieldStyle(.board)
                        .monospacedDigit()
                        .accessibilityLabel("Sell above price in dollars")
                        .onChange(of: sellAboveText) { _, _ in
                            validationError = nil
                        }
                        .onSubmit {
                            save()
                        }
                }
            }

            if let validationError {
                BoardNotice(tone: .alert, message: validationError)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Validation error: \(validationError)")
            }

            HStack(spacing: Board.Space.m) {
                Button("Save alert") {
                    save()
                }
                .buttonStyle(.boardPrimary)

                Button("Clear") {
                    buyBelowText = ""
                    sellAboveText = ""
                    validationError = nil
                    onClear()
                }
                .buttonStyle(.boardInline)
                .disabled(rule?.hasAnyTarget != true)

                Spacer(minLength: 0)

                if showsRemoveWatch, let onRemoveWatch {
                    Button("Remove") {
                        onRemoveWatch()
                    }
                    .buttonStyle(.boardInline)
                    .accessibilityLabel("Remove watched stock")
                }
            }
        }
        .padding(.horizontal, Board.Space.s)
        .padding(.vertical, Board.Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Board.well)
        .overlay(alignment: .top) {
            Board.hairline.frame(height: 1)
        }
        .overlay(alignment: .bottom) {
            Board.hairline.frame(height: 1)
        }
    }

    private func save() {
        switch StockTargetPriceInput.validatePair(
            buyBelow: buyBelowText,
            sellAbove: sellAboveText,
            requireAtLeastOne: true
        ) {
        case .success(let pair):
            validationError = nil
            onSave(pair.priceFalls, pair.priceReaches)
        case .failure(let error):
            // Keep typed input intact so the player can correct typos without retyping.
            validationError = error.message
        }
    }
}

/// "What are my shares worth": portfolio P/L and holdings; with the Stocks module on, inline
/// price targets and watched unowned stocks.
struct StocksView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openMacTornSettings) private var openSettings

    @State private var stockAlertUndo = UndoController<PendingStockAlertUndo>()
    @State private var expandedStockId: Int?
    @State private var showAddWatch = false
    @State private var watchSearchQuery = ""
    @State private var watchBuyBelowText = ""
    @State private var watchSellAboveText = ""
    @State private var watchAddError: String?

    #if DEBUG
    private let onBodyEvaluation: (@MainActor () -> Void)?

    init(onBodyEvaluation: (@MainActor () -> Void)? = nil) {
        self.onBodyEvaluation = onBodyEvaluation
    }
    #endif

    @MainActor
    private func recordBodyEvaluation() {
        #if DEBUG
        onBodyEvaluation?()
        #endif
    }

    var body: some View {
        let stocksModuleEnabled = appState.companion.enabled.contains(.stocks)

        BoardPage(showsBanner: stocksModuleEnabled && stockAlertUndo.pending != nil) {
            let _ = recordBodyEvaluation()
            TabModuleStateView(
                tab: .stocks,
                hasContent: !appState.player.stocksData.isEmpty,
                onRetry: appState.refreshNow
            )

            if stocksModuleEnabled,
               appState.companion.hasConfiguredStockPriceTargets,
               !appState.alertPreferences.masterEnabled {
                mutedPriceAlertsNotice
            }

            // With the stocks module on, the bonus panel replaces the plain holdings list.
            if !stocksModuleEnabled {
                holdings
            }

            StockBonusPanel(undo: stockAlertUndo)

            if stocksModuleEnabled {
                watchedStocksSection
            } else {
                BoardSection("Price alerts") {
                    BoardEmptyState(
                        title: "Price alerts are off",
                        detail: "Turn on Stocks in Settings › Modules to watch stocks and set price targets."
                    ) {
                        Button("Modules Settings") { openSettings(.modules) }
                            .buttonStyle(.boardInline)
                            .accessibilityLabel("Open Polling & Modules Settings")
                    }
                }
            }

            BoardSection("Open in Torn") {
                TornLinks(links: [TornLinks.Link(title: "Stock market", url: TornLink.stocks)], columns: 2)
                    .padding(.top, Board.Space.s)
            }
        } banner: {
            if stocksModuleEnabled {
                PendingUndoBanner(controller: stockAlertUndo, message: \.message) {
                    undoPendingStockAlert()
                }
            }
        }
        .onDisappear {
            stockAlertUndo.reset()
        }
        .accessibilityIdentifier("account.stocks")
    }

    private var mutedPriceAlertsNotice: some View {
        BoardNotice(
            tone: .idle,
            message: "Price alerts are muted",
            detail: "All notifications are turned off in Settings."
        ) {
            Button("Settings") {
                openSettings(.notifications)
            }
            .buttonStyle(.boardInline)
            .accessibilityLabel("Open notification settings")
        }
    }

    private func undoPendingStockAlert() {
        var didRestore = false
        stockAlertUndo.undo(
            reduceMotion: reduceMotion,
            announcement: { pending in
                didRestore ? pending.restoreAnnouncement : ""
            }
        ) { pending in
            didRestore = appState.companion.restoreStockPriceAlert(
                pending.rule,
                expectingRemoved: pending.expectsRemovedRule
            )
        }
    }

    // MARK: - Holdings (Basic Mode)

    @ViewBuilder
    private var holdings: some View {
        if appState.player.stocksData.isEmpty {
            BoardSection("Stocks") {
                BoardEmptyState(
                    title: "No stocks found",
                    detail: "Shares you buy on the Torn stock market appear here after the next refresh."
                )
            }
        } else {
            BoardSection("Portfolio") {
                ValueRow(label: "Market value", value: TornFormatter.formatMoney(totalMarketValue))
                if totalCostBasis == nil || (totalCostBasis ?? 0) > 0 {
                    ValueRow(label: "Cost basis", value: TornFormatter.formatMoney(totalCostBasis))
                }
                if let totalProfitLoss {
                    ValueRow(
                        label: "Unrealized P/L",
                        value: totalProfitLoss.formatted,
                        tone: totalProfitLoss.boardTone
                    )
                }
            }

            let stocks = appState.player.stocksData
            BoardSection("Holdings", note: stocks.count == 1 ? "1 stock" : "\(stocks.count) stocks") {
                ForEach(stocks) { stock in
                    holdingRow(stock)
                }
            }
        }
    }

    private func holdingRow(_ stock: StockHolding) -> some View {
        let metadata = appState.stocksMetadata[stock.stockId]
        let sharePrice = metadata?.currentPrice
        let marketValue = stock.marketValue(using: appState.stocksMetadata)
        let value = TornFormatter.formatMoney(marketValue)
        let profitLoss = StockProfitLoss.compute(marketValue: marketValue, costBasis: stock.totalCostBasis)
        let shares = "\(TornFormatter.formatNumber(stock.totalShares)) \(stock.totalShares == 1 ? "share" : "shares")"
        let detailLine: String = {
            if let sharePrice, sharePrice > 0 {
                return "\(shares) · \(TornFormatter.formatStockPrice(sharePrice))/sh"
            }
            return shares
        }()

        return BoardRow {
            HStack(alignment: .top, spacing: Board.Space.m) {
                VStack(alignment: .leading, spacing: 2) {
                    if let metadata {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(metadata.acronym)
                                .font(.boardStrong)
                                .foregroundStyle(Board.ink)
                            Text(metadata.name)
                                .font(.boardCaption)
                                .foregroundStyle(Board.inkSecondary)
                                .lineLimit(1)
                        }
                    } else {
                        Text("Stock details unavailable")
                            .font(.boardStrong)
                            .foregroundStyle(Board.ink)
                            .lineLimit(1)
                    }
                    Text(detailLine)
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                        .monospacedDigit()
                }

                Spacer(minLength: Board.Space.s)

                VStack(alignment: .trailing, spacing: 2) {
                    Text(value)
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
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(holdingAccessibilityLabel(
            name: metadata?.name ?? "Stock details unavailable",
            shares: shares,
            value: value,
            profitLoss: profitLoss
        ))
    }

    // MARK: - Watched Stocks (Unowned)

    private var ownedStockIDs: Set<Int> {
        Set(appState.companion.stocks.map(\.id))
    }

    private var watchedRules: [StockPriceAlertRule] {
        appState.companion.watchedStockRules(excluding: ownedStockIDs)
    }

    private var watchedStocksSection: some View {
        BoardSection(title: "Watched stocks", trailing: {
            IconButton(
                systemImage: showAddWatch ? "minus" : "plus",
                label: showAddWatch ? "Close add watched stock" : "Add watched stock"
            ) {
                withAnimation(reduceMotion ? nil : .default) {
                    showAddWatch.toggle()
                    if !showAddWatch {
                        watchAddError = nil
                    }
                }
            }
        }) {
            if showAddWatch {
                addWatchedStockPanel
            }

            if watchedRules.isEmpty && !showAddWatch {
                BoardEmptyState(
                    title: "No watched stocks",
                    detail: "Use the plus button to watch an unowned stock and set buy-below or sell-above targets."
                )
            } else {
                ForEach(watchedRules) { rule in
                    watchedStockRow(rule)
                }
            }
        }
    }

    private var addWatchedStockPanel: some View {
        VStack(alignment: .leading, spacing: Board.Space.s) {
            TextField("Search acronym or name", text: $watchSearchQuery)
                .textFieldStyle(.board)
                .accessibilityLabel("Search Torn stocks by acronym or name")
                .onChange(of: watchSearchQuery) { _, _ in
                    watchAddError = nil
                }
                .onSubmit {
                    submitWatchedStock()
                }

            HStack(alignment: .top, spacing: Board.Space.s) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Buy below ($)")
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                    TextField("Optional", text: $watchBuyBelowText)
                        .textFieldStyle(.board)
                        .monospacedDigit()
                        .accessibilityLabel("Optional buy below target price")
                        .onChange(of: watchBuyBelowText) { _, _ in
                            watchAddError = nil
                        }
                        .onSubmit {
                            submitWatchedStock()
                        }
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("Sell above ($)")
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                    TextField("Optional", text: $watchSellAboveText)
                        .textFieldStyle(.board)
                        .monospacedDigit()
                        .accessibilityLabel("Optional sell above target price")
                        .onChange(of: watchSellAboveText) { _, _ in
                            watchAddError = nil
                        }
                        .onSubmit {
                            submitWatchedStock()
                        }
                }
            }

            if let watchAddError {
                BoardNotice(tone: .alert, message: watchAddError)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Watch stock error: \(watchAddError)")
            }

            let candidates = pickerCandidates
            if !candidates.isEmpty {
                VStack(spacing: 0) {
                    ForEach(candidates) { entry in
                        Button {
                            addWatchedStock(entry)
                        } label: {
                            BoardRow(verticalPadding: 6) {
                                HStack(alignment: .firstTextBaseline, spacing: Board.Space.s) {
                                    Text(entry.acronym)
                                        .font(.boardStrong)
                                        .foregroundStyle(Board.ink)
                                    Text(entry.name)
                                        .font(.boardCaption)
                                        .foregroundStyle(Board.inkSecondary)
                                        .lineLimit(1)
                                    Spacer(minLength: Board.Space.s)
                                    Text("\(TornFormatter.formatStockPrice(entry.price))/sh")
                                        .font(.boardDetail)
                                        .monospacedDigit()
                                        .foregroundStyle(Board.ink)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Watch \(entry.acronym) \(entry.name) at \(TornFormatter.formatStockPrice(entry.price)) per share")
                    }
                }
            } else if !hasStockCatalog {
                Text("Stock catalog will appear after the next refresh.")
                    .font(.boardCaption)
                    .foregroundStyle(Board.inkSecondary)
                    .padding(.vertical, Board.Space.xs)
            } else {
                let trimmed = watchSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                Text(trimmed.isEmpty
                     ? "All available stocks are already owned or watched."
                     : "No stock matches \u{201C}\(trimmed)\u{201D}.")
                    .font(.boardCaption)
                    .foregroundStyle(Board.inkSecondary)
                    .padding(.vertical, Board.Space.xs)
            }
        }
        .padding(.top, Board.Space.s)
        .padding(.bottom, Board.Space.m)
        .overlay(alignment: .bottom) {
            Board.hairline.frame(height: 1)
        }
    }

    private func watchedStockRow(_ rule: StockPriceAlertRule) -> some View {
        let reference = appState.companion.stockReferenceByID[rule.stockId]
        let metadata = appState.stocksMetadata[rule.stockId]
        let acronym = reference?.acronym ?? metadata?.acronym ?? rule.acronym ?? "Stock #\(rule.stockId)"
        let name = reference?.name ?? metadata?.name ?? rule.name ?? ""
        let livePrice = reference?.market.price ?? metadata?.currentPrice
        let priceText = livePrice.map { "\(TornFormatter.formatStockPrice($0))/sh" } ?? "Unavailable"
        let spokenPrice = livePrice.map { "\(TornFormatter.formatStockPrice($0)) per share" } ?? "unavailable"
        let plan = reference.flatMap { StockBenefitBlockPlan.computeUnowned(reference: $0, livePrice: livePrice) }
        let isExpanded = expandedStockId == rule.stockId

        return VStack(spacing: 0) {
            Button {
                toggleExpanded(rule.stockId)
            } label: {
                BoardRow {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .top, spacing: Board.Space.m) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(acronym)
                                    .font(.boardStrong)
                                    .foregroundStyle(Board.ink)
                                if !name.isEmpty {
                                    Text(name)
                                        .font(.boardCaption)
                                        .foregroundStyle(Board.inkSecondary)
                                        .lineLimit(1)
                                }
                            }

                            Spacer(minLength: Board.Space.s)

                            Text(priceText)
                                .font(.figureValue)
                                .foregroundStyle(Board.ink)
                                .lineLimit(1)
                        }

                        Text(rule.watchedDetailSummary)
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                            .monospacedDigit()
                            .fixedSize(horizontal: false, vertical: true)

                        if let plan {
                            Text(plan.watchedBlockOneSummary)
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
            .accessibilityLabel(watchedAccessibilityLabel(
                acronym: acronym,
                name: name,
                detailSummary: rule.spokenWatchedDetailSummary,
                priceText: spokenPrice,
                plan: plan,
                bonusDescription: reference?.bonus.description
            ))
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityHint(isExpanded ? "Collapse price alert editor" : "Expand to edit price alerts or remove")

            if isExpanded {
                StockPriceAlertEditor(
                    stockId: rule.stockId,
                    rule: rule,
                    showsRemoveWatch: true,
                    onSave: { falls, reaches in
                        stockAlertUndo.invalidateIfMatching(stockId: rule.stockId, reduceMotion: reduceMotion)
                        appState.companion.setStockPriceAlert(
                            stockId: rule.stockId,
                            acronym: acronym,
                            name: name,
                            priceFalls: falls,
                            priceReaches: reaches,
                            isWatched: true
                        )
                        toggleExpanded(rule.stockId)
                    },
                    onClear: {
                        if rule.hasAnyTarget {
                            let pending = PendingStockAlertUndo.targetsCleared(rule: rule, label: acronym)
                            stockAlertUndo.schedule(
                                pending,
                                reduceMotion: reduceMotion,
                                announcement: pending.scheduleAnnouncement
                            ) {
                                appState.companion.clearStockPriceTargets(stockId: rule.stockId)
                            }
                        }
                        toggleExpanded(rule.stockId)
                    },
                    onRemoveWatch: {
                        let pending = PendingStockAlertUndo.watchRemoved(rule: rule, label: acronym)
                        stockAlertUndo.schedule(
                            pending,
                            reduceMotion: reduceMotion,
                            announcement: pending.scheduleAnnouncement
                        ) {
                            appState.companion.unwatchStock(stockId: rule.stockId)
                            withAnimation(reduceMotion ? nil : .default) {
                                expandedStockId = nil
                            }
                        }
                    }
                )
            }
        }
    }

    private func watchedAccessibilityLabel(
        acronym: String,
        name: String,
        detailSummary: String,
        priceText: String,
        plan: StockBenefitBlockPlan?,
        bonusDescription: String?
    ) -> String {
        let title = name.isEmpty ? acronym : "\(acronym) \(name)"
        var parts = [title, detailSummary, "current price \(priceText)"]
        if let plan {
            parts.append(plan.watchedAccessibilitySummary)
        }
        if let bonusDescription {
            parts.append("Bonus: \(bonusDescription)")
        }
        return parts.joined(separator: ", ")
    }

    // MARK: - Picker Helpers

    private struct StockPickerEntry: Identifiable, Equatable {
        let id: Int
        let acronym: String
        let name: String
        let price: Double
    }

    private var hasStockCatalog: Bool {
        !appState.companion.stockReferences.isEmpty || !appState.stocksMetadata.isEmpty
    }

    private var pickerCandidates: [StockPickerEntry] {
        let excluded = ownedStockIDs.union(watchedRules.map(\.stockId))
        if !appState.companion.stockReferences.isEmpty {
            return appState.companion
                .searchStockReferences(query: watchSearchQuery, excluding: excluded, limit: 6)
                .map { StockPickerEntry(id: $0.id, acronym: $0.acronym, name: $0.name, price: $0.market.price) }
        }
        // Fallback to v1 stocksMetadata when the companion stocks module has not loaded v2 references yet.
        let trimmed = watchSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let eligible = appState.stocksMetadata.values.filter { !excluded.contains($0.id) }
        let filtered = trimmed.isEmpty
            ? eligible
            : eligible.filter { $0.acronym.lowercased().contains(trimmed) || $0.name.lowercased().contains(trimmed) }
        return filtered
            .sorted { $0.acronym.localizedCaseInsensitiveCompare($1.acronym) == .orderedAscending }
            .prefix(6)
            .map { StockPickerEntry(id: $0.id, acronym: $0.acronym, name: $0.name, price: $0.currentPrice) }
    }

    private func submitWatchedStock() {
        switch WatchStockSubmission.resolve(
            query: watchSearchQuery,
            buyBelow: watchBuyBelowText,
            sellAbove: watchSellAboveText,
            hasCatalog: hasStockCatalog,
            candidates: pickerCandidates
        ) {
        case .ready(let entry, let priceFalls, let priceReaches):
            commitWatchedStock(entry, priceFalls: priceFalls, priceReaches: priceReaches)
        case .error(let message):
            watchAddError = message
        }
    }

    private func addWatchedStock(_ entry: StockPickerEntry) {
        switch StockTargetPriceInput.validatePair(
            buyBelow: watchBuyBelowText,
            sellAbove: watchSellAboveText,
            requireAtLeastOne: false
        ) {
        case .success(let pair):
            commitWatchedStock(entry, priceFalls: pair.priceFalls, priceReaches: pair.priceReaches)
        case .failure(let error):
            watchAddError = error.message
        }
    }

    private func commitWatchedStock(
        _ entry: StockPickerEntry,
        priceFalls: Double?,
        priceReaches: Double?
    ) {
        stockAlertUndo.invalidateIfMatching(stockId: entry.id, reduceMotion: reduceMotion)
        appState.companion.watchStock(
            stockId: entry.id,
            acronym: entry.acronym,
            name: entry.name,
            priceFalls: priceFalls,
            priceReaches: priceReaches
        )
        watchSearchQuery = ""
        watchBuyBelowText = ""
        watchSellAboveText = ""
        watchAddError = nil
        withAnimation(reduceMotion ? nil : .default) {
            showAddWatch = false
        }
    }

    private func toggleExpanded(_ stockId: Int) {
        withAnimation(reduceMotion ? nil : .default) {
            expandedStockId = expandedStockId == stockId ? nil : stockId
        }
    }

    private func holdingAccessibilityLabel(
        name: String,
        shares: String,
        value: String,
        profitLoss: StockProfitLoss?
    ) -> String {
        var parts = [name, shares, "market value \(value)"]
        if let profitLoss {
            parts.append("unrealized P/L \(profitLoss.formatted)")
        }
        return parts.joined(separator: ", ")
    }

    private var totalMarketValue: Int? {
        NumericSafety.optionalTotal(appState.player.stocksData.map { $0.marketValue(using: appState.stocksMetadata) })
    }

    private var totalCostBasis: Int? {
        NumericSafety.optionalTotal(appState.player.stocksData.map(\.totalCostBasis))
    }

    private var totalProfitLoss: StockProfitLoss? {
        StockProfitLoss.compute(marketValue: totalMarketValue, costBasis: totalCostBasis)
    }
}
