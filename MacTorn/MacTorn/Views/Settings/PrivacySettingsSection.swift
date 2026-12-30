import SwiftUI

struct PrivacySettingsSection: View {
    @Bindable var coordinator: SettingsCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            apiUsageDisclosure

            SwitchRow(
                title: "Send crash reports",
                detail: "Anonymous crash and error reports help fix bugs. API keys and player data are never sent.",
                isOn: $coordinator.sentryEnabled
            )
        }
    }

    private var apiUsageDisclosure: some View {
        BoardRow {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 8) {
                    SettingsDisclosureLine(
                        "key.fill",
                        "Requires a Torn key with at least **\(TornEndpointRegistry.requiredAccessLevel.label)** for every feature. Lower access still works, and unavailable modules are shown after Connect or Re-test Key."
                    )
                    SettingsDisclosureLine(
                        "lock.fill",
                        "Your key is stored in the macOS **Keychain**, never in plaintext preferences."
                    )
                    SettingsDisclosureLine(
                        "desktopcomputer",
                        "All Torn data stays **on this Mac**. MacTorn is read-only and never takes action on your account."
                    )
                    SettingsDisclosureLine(
                        "exclamationmark.shield",
                        "Crash reporting is **opt-in** and off by default; no Torn data is sent. \(SentryManager.privacyDisclosureSummary)"
                    )
                    SettingsDisclosureLine(
                        "globe",
                        "Live foreign stocks is **opt-in** and off by default. When enabled, MacTorn fetches public stock counts from **yata.yt** and **prombot.co.uk** (and refreshes them about every 5 minutes in the background while a restock alert is enabled), without sending your Torn API key, player ID, or account data."
                    )
                    SettingsDisclosureLine(
                        "target",
                        "NPC loot timers is **opt-in** and off by default. When enabled, MacTorn fetches public NPC loot timers from **api.lzpt.io** (Loot Rangers) with fallback to **yata.yt** (and refreshes them about every 5 minutes in the background while an NPC loot alert is enabled), without sending your Torn API key, player ID, or account data. Like any HTTPS request, those services see your IP address."
                    )
                    SettingsDisclosureLine(
                        "arrow.triangle.2.circlepath",
                        "YATA target sync is **opt-in**, **on-demand only**, and never runs in the background. When you explicitly import or export targets with **yata.yt**, MacTorn sends your Torn API key along with your target IDs and notes to YATA after you confirm."
                    )

                    Text("Selections requested")
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                    Text(TornEndpointRegistry.allSelections.joined(separator: ", "))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Board.ink)
                        .fixedSize(horizontal: false, vertical: true)

                    Button("View Torn API terms of service") {
                        BrowserManager.shared.open(TornLink.page("api.html"))
                    }
                    .buttonStyle(.boardInline)
                }
                .padding(.top, Board.Space.s)
            } label: {
                Text("API data usage")
                    .font(.boardStrong)
                    .foregroundStyle(Board.ink)
            }
        }
    }
}
