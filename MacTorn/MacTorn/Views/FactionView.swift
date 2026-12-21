import SwiftUI

/// "How is my faction doing": the faction and its chain, then my own organized crime, the
/// active war, what happened lately, and the armoury.
struct FactionView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        BoardPage {
            ModuleStateView(
                state: appState.presentationState(
                    for: .faction,
                    hasContent: appState.factionData != nil
                        || appState.player.organizedCrime != nil
                        || appState.player.organizedCrimeUnavailableReason != nil
                        || !appState.faction.wars.isEmpty
                        || !appState.faction.news.isEmpty
                ),
                onRetry: appState.refreshNow
            )

            factionSection

            // Organized Crime 2.0 (your own current OC)
            if let oc = appState.player.organizedCrime {
                OC2StatusView(oc: oc, playerId: appState.player.data?.playerId, serverClock: appState.player.serverClock)
            } else if let reason = appState.player.organizedCrimeUnavailableReason {
                BoardNotice(tone: .idle, message: "OC 2.0 unavailable", detail: reason)
            }

            // Active ranked war (score vs target)
            if let war = appState.faction.wars.first(where: { $0.isActive }) {
                RankedWarView(war: war, myFactionId: appState.factionData?.factionId, appState: appState)
            }

            if !appState.faction.news.isEmpty {
                FactionNewsView(news: appState.faction.news)
            }

            RecruitingPanel()
            WarfarePanel()

            armourySection

            BoardSection("Open in Torn") {
                TornLinks(links: [
                    TornLinks.Link(title: "Faction", url: TornLink.faction),
                    TornLinks.Link(title: "Wars", url: TornLink.factionWars),
                    TornLinks.Link(title: "OC", url: TornLink.factionCrimes),
                ])
                .padding(.top, Board.Space.s)
            }
        }
    }

    // MARK: - Faction

    @ViewBuilder
    private var factionSection: some View {
        if let faction = appState.factionData {
            VStack(alignment: .leading, spacing: Board.Space.m) {
                HStack(alignment: .firstTextBaseline, spacing: Board.Space.m) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(faction.name)
                            .font(.boardTitle)
                            .foregroundStyle(Board.ink)
                            .lineLimit(2)
                        Text(verbatim: "Faction ID \(faction.factionId)")
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                    }
                    Spacer(minLength: Board.Space.s)
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(TornFormatter.formatNumber(faction.respect))
                            .font(.figure(24))
                            .foregroundStyle(Board.ink)
                            .lineLimit(1)
                        Text("Respect")
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                    }
                    .accessibilityElement(children: .combine)
                }

                if let chain = appState.liveChain, faction.chain.current > 0 {
                    VStack(spacing: 0) {
                        Board.ink.frame(height: 1)
                        ChainView(chain: chain, serverClock: appState.player.serverClock)
                    }
                }
            }
        } else if !appState.isLoading {
            // "Loading" only while nothing has ever arrived. Once a refresh has completed,
            // absent faction data is a state, not progress: a player with no faction sat on
            // "Loading" forever. While loading, the module bar above already says so.
            BoardSection("Faction") {
                BoardEmptyState(
                    title: "No faction data",
                    detail: "You may not be in a faction, or your API key has no faction access."
                )
            }
        }
    }

    // MARK: - Armoury

    private var armourySection: some View {
        BoardSection("Armoury quick use") {
            HStack(spacing: 6) {
                Button("Xanax") {
                    openTorn(TornLink.page("factions.php?step=your#/tab=armoury&start=0&sub=donate"))
                }
                .buttonStyle(.boardFill)
                Button("Refill") { openTorn(TornLink.factionArmoury) }
                    .buttonStyle(.boardFill)
                Button("SED") { openTorn(TornLink.factionArmoury) }
                    .buttonStyle(.boardFill)
            }
            .padding(.top, Board.Space.s)
        }
        .disabled(appState.factionData == nil)
    }
}
