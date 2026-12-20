import SwiftUI

struct DiagnosticsSettingsSection: View {
    @Environment(AppState.self) private var appState
    @Binding var showDiagnostics: Bool
    @Binding var showCredits: Bool

    private let developerID = TornConstants.developerID

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let update = appState.updateAvailable {
                BoardNotice(tone: .ready, message: "New version available: \(update.tagName)") {
                    Button("Download update") {
                        // Only a github.com link, whatever the API answered with. See
                        // `UpdateManager.allowedReleaseHosts`.
                        guard UpdateManager.isTrustedReleaseURL(update.htmlUrl),
                              let url = URL(string: update.htmlUrl) else { return }
                        BrowserManager.shared.open(url)
                    }
                    .buttonStyle(.board(.ready, fillsWidth: false))
                }
                .padding(.top, Board.Space.m)
                .padding(.bottom, Board.Space.s)
            }

            HStack(spacing: 6) {
                Button("Diagnostics") {
                    showDiagnostics = true
                }
                .buttonStyle(.boardFill)
                .accessibilityIdentifier("settings.diagnostics")

                Button("Credits") {
                    showCredits = true
                }
                .buttonStyle(.boardFill)

                Button("GitHub") {
                    BrowserManager.shared.open(URL(string: "https://github.com/pawelorzech/MacTorn")!)
                }
                .buttonStyle(.boardFill)
            }
            .padding(.vertical, Board.Space.m)

            Board.hairline.frame(height: 1)

            BoardRow {
                HStack(spacing: Board.Space.m) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Support the developer")
                            .font(.boardBody)
                            .foregroundStyle(Board.ink)
                        Text("Send Xanax or cash in Torn to help keep MacTorn going.")
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: Board.Space.s)

                    Button("Send to bombel") {
                        BrowserManager.shared.open(TornLink.profile(developerID))
                    }
                    .buttonStyle(.board)
                }
            }

            ValueRow(label: "MacTorn version", value: BuildInfo.appVersion, isFigure: false)
        }
    }
}
