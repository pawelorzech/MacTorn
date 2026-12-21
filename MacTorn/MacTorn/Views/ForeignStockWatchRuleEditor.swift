import SwiftUI

struct RemovedForeignStockWatchRule: Equatable {
    let rule: ForeignStockWatchRule
    let index: Int

    var message: String {
        "\(rule.itemName) (\(rule.country.rawValue)) watch removed"
    }
}

struct ForeignStockWatchRuleEditor: View {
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
