import SwiftUI
import TradingCore

@main
struct CandleDeskApp: App {
    var body: some Scene {
        #if os(macOS)
        Window("CandleDesk", id: "desk") {
            DeskRoot()
                .frame(minWidth: 360, minHeight: 420)
        }
        .defaultSize(width: 700, height: 800)
        #else
        WindowGroup { DeskRoot() }
        #endif
    }
}

private struct DeskRoot: View {
    @State private var desk: TradingDesk?
    @State private var failed = false

    var body: some View {
        Group {
            if let desk {
                DeskView(desk: desk)
            } else if failed {
                ContentUnavailableView {
                    Label("Wallet unavailable", systemImage: "externaldrive.badge.exclamationmark")
                } description: {
                    Text("CandleDesk couldn’t open your local wallet.")
                } actions: {
                    Button("Try again", action: openWallet).buttonStyle(.borderedProminent)
                }
            } else {
                ProgressView("Opening wallet")
            }
        }
        .preferredColorScheme(.dark)
        .task { if desk == nil { openWallet() } }
    }

    private func openWallet() {
        do {
            desk = try makeDesk()
            failed = false
        } catch {
            failed = true
        }
    }

    private func makeDesk() throws -> TradingDesk {
        #if DEBUG
        if let value = ProcessInfo.processInfo.environment["CANDLEDESK_UI_TEST_WALLET"],
           let id = UUID(uuidString: value) {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(id.uuidString).store")
            let store = try SwiftDataTradingStore(url: url)
            let feed = UITestMarketFeed()
            if ProcessInfo.processInfo.environment["CANDLEDESK_UI_TEST_SEED_HISTORY"] == "1" {
                let snapshot = try store.load()
                if snapshot.fills.isEmpty {
                    let date = Date.now
                    let candle = try feed.candle(at: date)
                    let instant = ContinuousClock.now
                    let quote = Quote(candle: candle, eventTime: Int64(date.timeIntervalSince1970 * 1_000), received: instant)
                    var wallet = snapshot.wallet
                    for _ in 0..<4 {
                        let result = try TradingEngine.execute(.buy, quantity: Decimal(1) / 1_000, wallet: wallet,
                                                               quote: quote, now: instant, date: date, id: UUID())
                        try store.save(wallet: result.wallet, mark: PortfolioMark(price: quote.price, date: quote.feedDate), fill: result.fill)
                        wallet = result.wallet
                    }
                }
            }
            return try TradingDesk(store: store, feed: feed)
        }
        #endif
        return try TradingDesk(store: SwiftDataTradingStore(), feed: BinanceFeed())
    }
}

#if DEBUG
private struct UITestMarketFeed: MarketFeed {
    func history() async throws -> [Candle] { [try candle(at: .now)] }

    func stream(onQuote: @escaping @Sendable (Quote) async -> Void) async throws {
        while !Task.isCancelled {
            let date = Date.now
            let eventTime = Int64(date.timeIntervalSince1970 * 1_000)
            await onQuote(Quote(candle: try candle(at: date), eventTime: eventTime, received: .now))
            try await Task.sleep(for: .seconds(1))
        }
    }

    func candle(at date: Date) throws -> Candle {
        let minute = Int64(date.timeIntervalSince1970 / Candle.interval)
        return try Candle(id: minute * 60_000, open: 50_000, high: 50_000, low: 50_000, close: 50_000)
    }
}
#endif
