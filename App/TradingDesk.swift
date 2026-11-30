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
    private(set) var quote: Quote?
    var orderError: String?
    var latestFill: Fill?

    private let store: any TradingStore
    private let feed: any MarketFeed
    private var candleBook = CandleBook()
    private var lastCheckpoint: ContinuousClock.Instant?
    private var isRunning = false

    var isLive: Bool { connection == .live && quote?.isFresh(at: .now) == true }
    var equity: Decimal { mark.map { wallet.value(at: $0.price) } ?? wallet.usd }

    init(store: any TradingStore, feed: any MarketFeed = BinanceFeed()) throws {
        self.store = store
        self.feed = feed
        (wallet, mark, fills) = try store.load()
    }

    func followMarket() async {
        while isRunning {
            do { try await Task.sleep(for: .milliseconds(50)) }
            catch { return }
        }
        guard !Task.isCancelled else { return }
        isRunning = true
        defer {
            suspend()
            isRunning = false
        }

        var failures = 0
        while !Task.isCancelled {
            await connect()
            let wasLive = connection == .live
            suspend()
            guard !Task.isCancelled else { break }
            failures = wasLive ? 0 : min(failures + 1, 5)
            let delay = Double(1 << failures) + Double.random(in: 0...0.5)
            do { try await Task.sleep(for: .seconds(delay)) }
            catch { break }
        }
    }

    private func connect() async {
        async let _: Void = loadHistory()
        do {
            try await feed.stream { [weak self] tick in
                await self?.receive(tick)
            }
        } catch {
            // Leaving the scope cancels any pending backfill before reconnecting.
        }
    }

    func suspend() {
        if quote != nil { checkpoint() }
        connection = .reconnecting
        quote = nil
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
            lastCheckpoint = .now
            storageWarning = false
        } catch {
            orderError = error.localizedDescription
        }
    }

    private func loadHistory() async {
        var failures = 0
        while !Task.isCancelled {
            do {
                let history = try await feed.history()
                try Task.checkCancellation()
                guard !history.isEmpty else { throw MarketError.invalidPayload }
                candleBook.replaceHistory(history)
                candles = candleBook.candles
                historyUnavailable = false
                return
            } catch {
                guard !Task.isCancelled else { return }
                historyUnavailable = true
                failures = min(failures + 1, 5)
                do { try await Task.sleep(for: .seconds(1 << failures)) }
                catch { return }
            }
        }
    }

    private func receive(_ tick: Quote) {
        guard !Task.isCancelled,
              quote.map({ tick.eventTime > $0.eventTime }) ?? true,
              mark.map({ tick.feedDate >= $0.date }) ?? true else { return }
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
        guard let mark else { return }
        lastCheckpoint = .now
        do {
            try store.save(wallet: wallet, mark: mark, fill: nil)
            storageWarning = false
        } catch {
            storageWarning = true
        }
    }
}
