import SwiftUI
import TradingCore

struct OrderTicket: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @FocusState private var editing: Bool
    let side: Side
    let desk: TradingDesk
    @State private var input = ""

    private var quantity: Decimal? { BitcoinQuantity.parse(input, locale: locale) }

    var body: some View {
        NavigationStack {
            Form {
                Section("Amount") {
                    HStack {
                        TextField("BTC amount", text: $input, prompt: Text("0.00000000"))
                            .accessibilityIdentifier("order.quantity")
                            .keyboardType(.decimalPad)
                            .focused($editing)
                            .monospacedDigit()
                        Button("Max", action: setMaximum).buttonStyle(.borderless)
                    }
                    Text(side == .buy
                         ? "Available: \(desk.wallet.usd.usdText)"
                         : "Available: \(desk.wallet.btc.btcText) BTC")
                        .foregroundStyle(.secondary)
                }
                Section {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        let quote = desk.liveQuote
                        LabeledContent("Live price", value: quote?.price.usdText ?? "Unavailable")
                        LabeledContent("Estimated total", value: quote.flatMap { tick in
                            quantity.map { ($0 * tick.price).usdText }
                        } ?? "—")
                        if quote == nil {
                            Text("A fresh live price is required.")
                                .foregroundStyle(.secondary)
                        }
                        Button(side == .buy ? "Place paper buy" : "Place paper sell") {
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
            .navigationTitle(side == .buy ? "Buy Bitcoin" : "Sell Bitcoin")
            .navigationBarTitleDisplayMode(.inline)
            .tint(DeskStyle.mint)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { editing = false }
                        .accessibilityIdentifier("order.keyboardDone")
                }
            }
        }
    }

    private func setMaximum() {
        guard let maximum = BitcoinQuantity.maximum(for: side, wallet: desk.wallet, quote: desk.liveQuote) else {
            return
        }
        input = maximum.formatted(.number.grouping(.never)
            .precision(.fractionLength(0...BitcoinQuantity.scale)).locale(locale))
    }
}
