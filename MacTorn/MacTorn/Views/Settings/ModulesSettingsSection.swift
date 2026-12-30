import SwiftUI

struct ModulesSettingsSection: View {
    @Bindable var coordinator: SettingsCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: Board.Space.s) {
            Text("Optional extras that appear inside their tabs. Torn API modules use your API budget; live foreign stocks and NPC loot timers use public community feeds.")
                .font(.boardDetail)
                .foregroundStyle(Board.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, Board.Space.s)

            ModuleSwitchList()

            SwitchRow(
                title: "Live foreign stocks",
                detail: "Live quantities, update age, and trip profit in Travel from public community feeds (YATA, Prometheus). While a restock alert is enabled, MacTorn refreshes the public feeds about every 5 minutes in the background; off by default and never sends your Torn API key or account data.",
                isOn: $coordinator.liveForeignStocksEnabled
            )
            .uiTestID("uitest.modules.liveForeignStocks")

            SwitchRow(
                title: "NPC loot timers",
                detail: "Live NPC loot level countdowns and Loot Rangers attack schedules in Attacks from public community feeds (Loot Rangers, YATA). While an NPC loot alert is enabled, MacTorn refreshes the public feeds about every 5 minutes in the background; off by default and never sends your Torn API key or account data.",
                isOn: $coordinator.npcLootTimersEnabled
            )
            .uiTestID("uitest.modules.npcLootTimers")
        }
    }
}
