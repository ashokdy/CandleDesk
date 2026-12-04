import SwiftUI
import TradingCore

struct OrderTicket: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @FocusState private var editing: Bool
    let side: Side
    let desk: TradingDesk
    @State private var input = ""

    private var quantity: Decimal? { desk.rules.parse(input, locale: locale) }

    var body: some View {
        NavigationStack {
            Form {
                Section("Amount") {
                    HStack {
                        TextField("\(desk.wallet.pair.base) amount", text: $input, prompt: Text("0.00000000"))
                            .accessibilityIdentifier("order.quantity")
                            #if os(iOS)
                            .keyboardType(.decimalPad)
                            #endif
                            .focused($editing)
                            .onSubmit { editing = false }
                            .onChange(of: input) { oldValue, newValue in
                                if !desk.rules.acceptsQuantityInput(newValue, locale: locale) {
                                    input = oldValue
                                } else {
                                    desk.clearOrderError()
                                }
                            }
                            .monospacedDigit()
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Button("Max", action: setMaximum)
                                .buttonStyle(.borderless)
                                .disabled((desk.rules.maximum(for: side, wallet: desk.wallet, quote: desk.liveQuote) ?? 0) <= 0)
                        }
                    }
                    Text(side == .buy
                         ? "Available: \(desk.wallet.quoteBalance.priceText(desk.wallet.pair.quote))"
                         : "Available: \(desk.wallet.baseBalance.quantityText(scale: desk.rules.quantityScale)) \(desk.wallet.pair.base)")
                        .foregroundStyle(.secondary)
                }
                Section {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        let quote = desk.liveQuote
                        LabeledContent("Live price", value: quote?.price.priceText(desk.wallet.pair.quote) ?? "Unavailable")
                        LabeledContent("Estimated total", value: quote.flatMap { tick in
                            quantity.map { ($0 * tick.price).priceText(desk.wallet.pair.quote) }
                        } ?? "—")
                        if quote == nil {
                            Text("A fresh live price is required.")
                                .foregroundStyle(.secondary)
                        } else if let quantity, let maximum = desk.rules.maximum(for: side, wallet: desk.wallet, quote: quote), quantity > maximum {
                            Text("Amount exceeds the available \(side == .buy ? desk.wallet.pair.quote : desk.wallet.pair.base) balance at the live price.")
                                .font(.footnote)
                                .foregroundStyle(DeskStyle.coral)
                        }
                        Button(side == .buy ? "Place paper buy" : "Place paper sell") {
                            editing = false
                            desk.execute(side, quantity: quantity)
                            if desk.latestFill != nil { dismiss() }
                        }
                        .fontWeight(.semibold)
                        .disabled(quote == nil || (quantity ?? 0) <= 0)
                    }
                    if let error = desk.orderError {
                        Text(error).foregroundStyle(DeskStyle.coral)
                    }
                } header: {
                    Text("Market order")
                } footer: {
                    Text("Fills use the latest streamed price when you place the order.")
                }
            }
            .navigationTitle("\(side == .buy ? "Buy" : "Sell") \(desk.wallet.pair.baseDisplayName)")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .tint(DeskStyle.mint)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(editing ? "Done" : "Close") {
                        if editing {
                            editing = false
                        } else {
                            dismiss()
                        }
                    }
                    .accessibilityIdentifier(editing ? "order.keyboardDone" : "order.close")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 330)
        #endif
    }

    private func setMaximum() {
        guard let maximum = desk.rules.maximum(for: side, wallet: desk.wallet, quote: desk.liveQuote) else {
            return
        }
        guard maximum > 0 else { return }
        desk.clearOrderError()
        input = maximum.formatted(.number.grouping(.never)
            .precision(.fractionLength(0...desk.rules.quantityScale)).locale(locale))
    }
}
