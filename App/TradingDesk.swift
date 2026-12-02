import Foundation
import Observation
import TradingCore

@MainActor
@Observable
final class TradingDesk {
    enum Connection {
        case connecting, live, reconnecting
    }

    private(set) var connection = Connection.connecting
    private(set) var candles: [Candle] = []
    private(set) var wallet: Wallet
    private(set) var fills: [Fill]
    private(set) var mark: PortfolioMark?
    private(set) var historyUnavailable = false
    private(set) var storageWarning = false
    private var quote: Quote?
    private(set) var orderError: String?
    private(set) var latestFill: Fill?

    private let store: any TradingStore
    private let feed: any MarketFeed
    private var candleBook = CandleBook()
    private var persistedMarkDate: Date?
    private var lastCheckpoint: ContinuousClock.Instant?
    private var marketSession = 0

    var liveQuote: Quote? {
        guard let quote, quote.isFresh(at: .now) else { return nil }
        return quote
    }

    var isLive: Bool { liveQuote != nil }
    var equity: Decimal { mark.map { wallet.value(at: $0.price) } ?? wallet.usd }

    init(store: any TradingStore, feed: any MarketFeed = BinanceFeed()) throws {
        self.store = store
        self.feed = feed
        (wallet, mark, fills) = try store.load()
        persistedMarkDate = mark?.date
    }

    func followMarket() async {
        guard !Task.isCancelled else { return }
        marketSession += 1
        let session = marketSession
        defer { if session == marketSession { disconnect() } }

        var failures = 0
        while isCurrent(session) {
            let receivedQuote = await connect(session: session)
            guard isCurrent(session) else { return }
            failures = receivedQuote ? 0 : min(failures + 1, 5)
            let delay = Double(1 << failures) + Double.random(in: 0...0.5)
            do { try await Task.sleep(for: .seconds(delay)) }
            catch { return }
        }
    }

    private func connect(session: Int) async -> Bool {
        async let _: Void = loadHistory(session: session)
        do {
            try await feed.stream { [weak self] tick in
                await self?.receive(tick, session: session)
            }
        } catch {
            // A lost socket enters the same recovery path as a clean close.
        }
        guard session == marketSession else { return false }
        let receivedQuote = quote != nil
        disconnect()
        return receivedQuote
    }

    func suspend() {
        marketSession += 1
        disconnect()
    }

    private func disconnect() {
        if quote != nil { checkpoint() }
        connection = .reconnecting
        quote = nil
    }

    private func isCurrent(_ session: Int) -> Bool {
        session == marketSession && !Task.isCancelled
    }

    func prepareOrder() {
        orderError = nil
        latestFill = nil
    }

    func execute(_ side: Side, quantity: Decimal?) {
        guard latestFill == nil else { return }
        do {
            let result = try TradingEngine.execute(
                side, quantity: quantity ?? 0, wallet: wallet, quote: quote,
                now: .now, date: .now, id: UUID()
            )
            guard let mark else { throw TradingError.staleQuote }
            do {
                try store.save(wallet: result.wallet, mark: mark, fill: result.fill)
            } catch {
                storageWarning = true
                orderError = "The order could not be saved. Your balances are unchanged."
                return
            }
            wallet = result.wallet
            fills.append(result.fill)
            latestFill = result.fill
            orderError = nil
            recordSavedMark(mark)
        } catch {
            orderError = error.localizedDescription
        }
    }

    private func loadHistory(session: Int) async {
        var failures = 0
        while isCurrent(session) {
            do {
                let history = try await feed.history()
                guard isCurrent(session) else { return }
                guard !history.isEmpty else { throw MarketError.invalidPayload }
                candleBook.replaceHistory(history)
                candles = candleBook.candles
                historyUnavailable = false
                return
            } catch {
                guard isCurrent(session) else { return }
                historyUnavailable = true
                failures = min(failures + 1, 5)
                do { try await Task.sleep(for: .seconds(1 << failures)) }
                catch { return }
            }
        }
    }

    private func receive(_ tick: Quote, session: Int) {
        guard isCurrent(session),
              mark.map({ tick.feedDate > $0.date }) ?? true else { return }
        quote = tick
        mark = PortfolioMark(price: tick.price, date: tick.feedDate)
        connection = .live
        candleBook.accept(tick)
        candles = candleBook.candles
        if lastCheckpoint.map({ $0.duration(to: .now) >= .seconds(10) }) ?? true {
            checkpoint()
        }
    }

    private func checkpoint() {
        guard let mark, mark.date != persistedMarkDate else { return }
        lastCheckpoint = .now
        do {
            try store.save(wallet: wallet, mark: mark, fill: nil)
            recordSavedMark(mark)
        } catch {
            storageWarning = true
        }
    }

    private func recordSavedMark(_ mark: PortfolioMark) {
        persistedMarkDate = mark.date
        lastCheckpoint = .now
        storageWarning = false
    }
}
