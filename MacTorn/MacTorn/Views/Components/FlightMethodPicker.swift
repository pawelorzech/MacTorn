import SwiftUI

/// Picker for selecting the travel flight tier (`Standard`, `Airstrip + pilot`,
/// `WLT Private Jet`, `Business Class`), shared between `TravelView` and
/// `ForeignStockPanel`.
struct FlightMethodPicker: View {
    static let accessibilityLabelText = "Flight time estimate method"
    static let helpText = "Airstrip requires the Private Island Airstrip upgrade and a hired pilot; WLT Private Jet requires the Wind Lines Travel stock benefit block; Business Class requires a Business Class Ticket."

    @Binding var selection: TornDestination.FlightMethod

    var body: some View {
        Picker("Estimate method", selection: $selection) {
            ForEach(TornDestination.FlightMethod.allCases, id: \.self) { method in
                Text(method.rawValue).tag(method)
            }
        }
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
        .accessibilityLabel(Self.accessibilityLabelText)
        .help(Self.helpText)
    }
}
