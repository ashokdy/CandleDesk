import SwiftUI
import TradingCore

struct OrderTicket: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @FocusState private var editing: Bool
    let side: Side
    let desk: TradingDesk
    @State private var input = ""

    private var quantity: Decimal? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let separator = locale.decimalSeparator ?? "."
        let pieces = text.components(separatedBy: separator)
        guard pieces.count <= 2,
              pieces.last?.count ?? 0 <= (pieces.count == 2 ? 8 : 24),
              pieces.allSatisfy({ $0.allSatisfy { $0.wholeNumberValue != nil } }) else { return nil }
        return Decimal(string: text, locale: locale)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Amount") {
                    HStack {
                        TextField("BTC amount", text: $input, prompt: Text("0.00000000"))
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
                        let quote = desk.isLive ? desk.quote : nil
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
                }
            }
        }
    }

    private func setMaximum() {
        if side == .sell {
            input = desk.wallet.btc.formatted(.number.grouping(.never).precision(.fractionLength(0...8)).locale(locale))
        } else if desk.isLive, let quote = desk.quote {
            let step = Decimal(sign: .plus, exponent: -8, significand: 1)
            var maximum = TradingEngine.roundedQuantity(desk.wallet.usd / quote.price)
            if maximum * quote.price > desk.wallet.usd { maximum -= step }
            input = maximum.formatted(.number.grouping(.never).precision(.fractionLength(0...8)).locale(locale))
        }
    }
}
