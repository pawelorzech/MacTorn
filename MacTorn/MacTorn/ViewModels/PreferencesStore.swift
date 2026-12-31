import Foundation
import Observation

/// Single source of truth for shared user preferences, backed by an injectable `UserDefaults`
/// suite. Every preference is cached in memory at initialization so hot paths (such as
/// `AppState.tick()`) perform zero `UserDefaults` reads, while mutations write through once
/// when the value actually changes.
@MainActor
@Observable
final class PreferencesStore {
    @ObservationIgnored let defaults: UserDefaults

    /// Invoked whenever `menuBarActiveChain` changes so `AppState` can immediately update
    /// its live countdown timer without mirroring the preference in a second stored property.
    @ObservationIgnored var onMenuBarActiveChainChanged: ((Bool) -> Void)?

    /// Invoked whenever `menuBarNextEvent` changes so `AppState` can immediately update
    /// its live countdown timer without mirroring the preference in a second stored property.
    @ObservationIgnored var onMenuBarNextEventChanged: ((Bool) -> Void)?

    /// Invoked whenever `hiddenNextActionCategories` changes so `AppState` can invalidate
    /// the Next Action schedule cache, update the live timer, and republish widgets.
    @ObservationIgnored var onHiddenNextActionCategoriesChanged: ((Set<NextActionCategory>) -> Void)?

    var appearanceMode: AppearanceMode {
        didSet {
            guard appearanceMode != oldValue else { return }
            defaults.set(appearanceMode.rawValue, forKey: StoredPreference.appearanceMode)
        }
    }

    var reduceTransparency: Bool {
        didSet {
            guard reduceTransparency != oldValue else { return }
            defaults.set(reduceTransparency, forKey: StoredPreference.reduceTransparency)
        }
    }

    var preferredBrowser: PreferredBrowser {
        didSet {
            guard preferredBrowser != oldValue else { return }
            defaults.set(preferredBrowser.rawValue, forKey: StoredPreference.preferredBrowser)
        }
    }

    var boosterCooldownTarget: BoosterCooldownTarget {
        didSet {
            guard boosterCooldownTarget != oldValue else { return }
            defaults.set(boosterCooldownTarget.rawValue, forKey: StoredPreference.boosterCooldownTarget)
        }
    }

    var menuBarActiveChain: Bool {
        didSet {
            guard menuBarActiveChain != oldValue else { return }
            defaults.set(menuBarActiveChain, forKey: StoredPreference.menuBarActiveChain)
            onMenuBarActiveChainChanged?(menuBarActiveChain)
        }
    }

    var menuBarNextEvent: Bool {
        didSet {
            guard menuBarNextEvent != oldValue else { return }
            defaults.set(menuBarNextEvent, forKey: StoredPreference.menuBarNextEvent)
            onMenuBarNextEventChanged?(menuBarNextEvent)
        }
    }

    var menuBarStyle: MenuBarStyle {
        didSet {
            guard menuBarStyle != oldValue else { return }
            defaults.set(menuBarStyle.rawValue, forKey: StoredPreference.menuBarStyle)
        }
    }

    var travelFlightMethod: TornDestination.FlightMethod {
        didSet {
            guard travelFlightMethod != oldValue else { return }
            defaults.set(travelFlightMethod.rawValue, forKey: StoredPreference.travelFlightMethod)
        }
    }

    var sentryEnabled: Bool {
        didSet {
            guard sentryEnabled != oldValue else { return }
            defaults.set(sentryEnabled, forKey: SentryManager.enabledKey)
        }
    }

    var liveForeignStocksEnabled: Bool {
        didSet {
            guard liveForeignStocksEnabled != oldValue else { return }
            defaults.set(liveForeignStocksEnabled, forKey: StoredPreference.liveForeignStocksEnabled)
        }
    }

    var npcLootTimersEnabled: Bool {
        didSet {
            guard npcLootTimersEnabled != oldValue else { return }
            defaults.set(npcLootTimersEnabled, forKey: StoredPreference.npcLootTimersEnabled)
        }
    }

    var travelItemCapacity: Int {
        didSet {
            let clamped = ForeignStockLimits.clampedCapacity(travelItemCapacity)
            if travelItemCapacity != clamped {
                travelItemCapacity = clamped
                return
            }
            guard travelItemCapacity != oldValue else { return }
            defaults.set(clamped, forKey: StoredPreference.travelItemCapacity)
        }
    }

    var hiddenStatusIconCategories: Set<StatusIconCategory> {
        didSet {
            guard hiddenStatusIconCategories != oldValue else { return }
            defaults.set(
                hiddenStatusIconCategories.map(\.rawValue).sorted(),
                forKey: StoredPreference.hiddenStatusIconCategories
            )
        }
    }

    var hiddenNextActionCategories: Set<NextActionCategory> {
        didSet {
            guard hiddenNextActionCategories != oldValue else { return }
            defaults.set(
                hiddenNextActionCategories.map(\.rawValue).sorted(),
                forKey: StoredPreference.hiddenNextActionCategories
            )
            onHiddenNextActionCategoriesChanged?(hiddenNextActionCategories)
        }
    }

    var foreignStockFilters: ForeignStockFilterPreferences {
        didSet {
            guard foreignStockFilters != oldValue else { return }
            if let encoded = try? JSONEncoder().encode(foreignStockFilters) {
                defaults.set(encoded, forKey: StoredPreference.foreignStockFilterPreferences)
            }
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.appearanceMode = defaults.string(forKey: StoredPreference.appearanceMode)
            .flatMap(AppearanceMode.init(rawValue:)) ?? .system
        self.reduceTransparency = defaults.bool(forKey: StoredPreference.reduceTransparency)
        self.preferredBrowser = PreferredBrowser(
            storedValue: defaults.string(forKey: StoredPreference.preferredBrowser)
        )
        self.boosterCooldownTarget = defaults.string(forKey: StoredPreference.boosterCooldownTarget)
            .flatMap(BoosterCooldownTarget.init(rawValue:)) ?? .boosters
        if defaults.object(forKey: StoredPreference.menuBarActiveChain) != nil {
            self.menuBarActiveChain = defaults.bool(forKey: StoredPreference.menuBarActiveChain)
        } else {
            self.menuBarActiveChain = true
        }
        self.menuBarNextEvent = defaults.bool(forKey: StoredPreference.menuBarNextEvent)
        self.menuBarStyle = defaults.string(forKey: StoredPreference.menuBarStyle)
            .flatMap(MenuBarStyle.init(rawValue:)) ?? .compact
        self.travelFlightMethod = defaults.string(forKey: StoredPreference.travelFlightMethod)
            .flatMap(TornDestination.FlightMethod.init(rawValue:)) ?? .standard
        self.sentryEnabled = defaults.bool(forKey: SentryManager.enabledKey)
        self.liveForeignStocksEnabled = defaults.bool(forKey: StoredPreference.liveForeignStocksEnabled)
        self.npcLootTimersEnabled = defaults.bool(forKey: StoredPreference.npcLootTimersEnabled)

        if let storedCapacity = defaults.object(forKey: StoredPreference.travelItemCapacity) as? Int {
            self.travelItemCapacity = ForeignStockLimits.clampedCapacity(storedCapacity)
        } else {
            self.travelItemCapacity = ForeignStockLimits.defaultCapacity
        }

        let rawHiddenIcons = defaults.stringArray(forKey: StoredPreference.hiddenStatusIconCategories) ?? []
        self.hiddenStatusIconCategories = Set(rawHiddenIcons.compactMap(StatusIconCategory.init(rawValue:)))
        let rawHiddenNextActions = defaults.stringArray(forKey: StoredPreference.hiddenNextActionCategories) ?? []
        self.hiddenNextActionCategories = Set(rawHiddenNextActions.compactMap(NextActionCategory.init(rawValue:)))
        if let filterData = defaults.data(forKey: StoredPreference.foreignStockFilterPreferences),
           let decodedFilters = try? JSONDecoder().decode(ForeignStockFilterPreferences.self, from: filterData) {
            self.foreignStockFilters = decodedFilters
        } else {
            self.foreignStockFilters = ForeignStockFilterPreferences()
        }
    }

    struct BackupState {
        let appearanceMode: AppearanceMode
        let reduceTransparency: Bool
        let preferredBrowser: PreferredBrowser
        let boosterCooldownTarget: BoosterCooldownTarget
        let menuBarActiveChain: Bool
        let menuBarNextEvent: Bool
        let menuBarStyle: MenuBarStyle
        let travelFlightMethod: TornDestination.FlightMethod
        let sentryEnabled: Bool
        let liveForeignStocksEnabled: Bool
        let npcLootTimersEnabled: Bool
        let travelItemCapacity: Int
        let hiddenStatusIconCategories: Set<StatusIconCategory>
        let hiddenNextActionCategories: Set<NextActionCategory>
        let foreignStockFilters: ForeignStockFilterPreferences
        let rawEntries: [UserDefaultsBackupEntry]
    }

    func captureBackupState() -> BackupState {
        let keys = [
            StoredPreference.appearanceMode,
            StoredPreference.reduceTransparency,
            StoredPreference.preferredBrowser,
            StoredPreference.boosterCooldownTarget,
            StoredPreference.menuBarActiveChain,
            StoredPreference.menuBarNextEvent,
            StoredPreference.menuBarStyle,
            StoredPreference.travelFlightMethod,
            SentryManager.enabledKey,
            StoredPreference.liveForeignStocksEnabled,
            StoredPreference.npcLootTimersEnabled,
            StoredPreference.travelItemCapacity,
            StoredPreference.hiddenStatusIconCategories,
            StoredPreference.hiddenNextActionCategories,
            StoredPreference.foreignStockFilterPreferences,
        ]
        return BackupState(
            appearanceMode: appearanceMode,
            reduceTransparency: reduceTransparency,
            preferredBrowser: preferredBrowser,
            boosterCooldownTarget: boosterCooldownTarget,
            menuBarActiveChain: menuBarActiveChain,
            menuBarNextEvent: menuBarNextEvent,
            menuBarStyle: menuBarStyle,
            travelFlightMethod: travelFlightMethod,
            sentryEnabled: sentryEnabled,
            liveForeignStocksEnabled: liveForeignStocksEnabled,
            npcLootTimersEnabled: npcLootTimersEnabled,
            travelItemCapacity: travelItemCapacity,
            hiddenStatusIconCategories: hiddenStatusIconCategories,
            hiddenNextActionCategories: hiddenNextActionCategories,
            foreignStockFilters: foreignStockFilters,
            rawEntries: keys.map { defaults.captureBackupEntry(forKey: $0) }
        )
    }

    @discardableResult
    func restoreBackupState(_ state: BackupState) -> Bool {
        appearanceMode = state.appearanceMode
        reduceTransparency = state.reduceTransparency
        preferredBrowser = state.preferredBrowser
        boosterCooldownTarget = state.boosterCooldownTarget
        menuBarActiveChain = state.menuBarActiveChain
        menuBarNextEvent = state.menuBarNextEvent
        menuBarStyle = state.menuBarStyle
        travelFlightMethod = state.travelFlightMethod
        sentryEnabled = state.sentryEnabled
        liveForeignStocksEnabled = state.liveForeignStocksEnabled
        npcLootTimersEnabled = state.npcLootTimersEnabled
        travelItemCapacity = state.travelItemCapacity
        hiddenStatusIconCategories = state.hiddenStatusIconCategories
        hiddenNextActionCategories = state.hiddenNextActionCategories
        foreignStockFilters = state.foreignStockFilters
        var allRestored = true
        for entry in state.rawEntries {
            if !defaults.restoreBackupEntry(entry) {
                allRestored = false
            }
        }
        return allRestored
    }
}
