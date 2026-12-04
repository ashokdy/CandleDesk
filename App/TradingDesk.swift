import Foundation
import Observation
import OSLog
import TradingCore

@MainActor
@Observable
final class TradingDesk {
    enum Connection {
        case connecting, live, reconnecting, offline, serviceUnavailable, rateLimited, accessDenied

        var title: String {
            switch self {
            case .connecting: "Connecting"
            case .live: "Live"
            case .reconnecting: "Reconnecting"
            case .offline: "Offline"
            case .serviceUnavailable: "Service unavailable"
            case .rateLimited: "Rate limited"
            case .accessDenied: "Access restricted"
            }
        }

        func message(provider: String) -> String? {
            switch self {
            case .offline: "\(provider) is unreachable. Reconnecting automatically."
            case .serviceUnavailable: "\(provider) market data is temporarily unavailable. Retrying automatically."
            case .rateLimited: "\(provider) has limited requests. Reconnecting after the cooldown."
            case .accessDenied: "\(provider) refused public market-data access. Trading is paused."
            default: nil
            }
        }
    }

    struct Timing: Sendable {
        var now: @Sendable () -> Date = { .now }
        var instant: @Sendable () -> ContinuousClock.Instant = { .now }
        var jitter: @Sendable () -> Double = { .random(in: 0...0.5) }
        var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    }

    private static let logger = Logger(subsystem: "com.byvyomi.CandleDesk", category: "TradingDesk")

    private(set) var connection = Connection.connecting
    private(set) var candles: [Candle] = []
    private(set) var wallet: Wallet
    private(set) var fills: [Fill]
    private(set) var mark: PortfolioMark?
    private(set) var historyIssue: Connection?
    var historyUnavailable: Bool { historyIssue != nil }
    private(set) var storageWarning = false
    private var quote: Quote?
    private(set) var orderError: String?
    private(set) var latestFill: Fill?

    private let store: any TradingStore
    private let feed: any MarketFeed
    private let timing: Timing
    private let retryPolicy: RetryPolicy
    let rules: MarketRules
    private var candleBook = CandleBook()
    private var persistedMarkDate: Date?
    private var lastCheckpoint: ContinuousClock.Instant?
    private var marketSession = 0
    private var streamAttempt = 0
    private var streamRetryAt: ContinuousClock.Instant?
    private var historyRetryAt: ContinuousClock.Instant?

    var liveQuote: Quote? {
        guard let quote, quote.isFresh(at: timing.instant()),
              quote.hasRecentExchangeTime(at: timing.now()) else { return nil }
        return quote
    }

    var providerName: String { feed.displayName }
    var isLive: Bool { liveQuote != nil }
    var equity: Decimal { mark.map { wallet.value(at: $0.price) } ?? wallet.quoteBalance }

    init(store: any TradingStore, feed: any MarketFeed, timing: Timing = Timing(), rules: MarketRules = .standard, retryPolicy: RetryPolicy = RetryPolicy()) throws {
        self.store = store
        self.feed = feed
        self.timing = timing
        self.rules = rules
        self.retryPolicy = retryPolicy
        (wallet, mark, fills) = try store.load()
        guard wallet.pair == feed.pair else { throw TradingError.marketMismatch }
        persistedMarkDate = mark?.date
    }

    func followMarket() async {
        guard !Task.isCancelled else { return }
        marketSession += 1
        let session = marketSession
        disconnect(as: .connecting)
        defer {
            if session == marketSession, connection == .live { disconnect(as: .reconnecting) }
        }

        let refresh = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { refresh.continuation.finish() }
        async let _: Void = watchHistory(refresh.stream, session: session)

        var failures = 0
        while isCurrent(session) {
            if let retryAt = streamRetryAt {
                let delay = timing.instant().duration(to: retryAt)
                if delay > .zero {
                    connection = .rateLimited
                    guard await waitForRetry(delay, session: session) else { return }
                }
                streamRetryAt = nil
            }

            refresh.continuation.yield()
            let (receivedQuote, error) = await connect(session: session)
            guard isCurrent(session), let error else { return }
            let issue = Self.connectionIssue(for: error)
            Self.logger.notice("Market stream interrupted: \(issue.title, privacy: .public); \(String(describing: error), privacy: .private)")
            if issue == .accessDenied { return }

            failures = receivedQuote ? 0 : retryPolicy.nextFailure(after: failures)
            if case MarketError.rateLimited(let delay) = error {
                streamRetryAt = timing.instant().advanced(by: delay)
                continue
            }
            guard await waitForRetry(retryPolicy.delay(failures: failures, jitter: timing.jitter()), session: session) else { return }
        }
    }

    private func connect(session: Int) async -> (Bool, (any Error)?) {
        streamAttempt += 1
        let attempt = streamAttempt
        let error: any Error
        do {
            try await feed.stream { [weak self] tick in
                await self?.receive(tick, session: session, attempt: attempt)
            }
            error = MarketError.timeout
        } catch let failure {
            error = failure
        }
        guard session == marketSession else { return (false, nil) }
        streamAttempt += 1
        let receivedQuote = quote != nil
        disconnect(as: Self.connectionIssue(for: error))
        return (receivedQuote, error)
    }

    func suspend() {
        marketSession += 1
        disconnect(as: .reconnecting)
    }

    private func disconnect(as status: Connection) {
        if quote != nil { checkpoint() }
        connection = status
        quote = nil
    }

    private static func connectionIssue(for error: any Error) -> Connection {
        if case MarketError.accessDenied = error { return .accessDenied }
        if case MarketError.rateLimited = error { return .rateLimited }
        if case MarketError.http(let status) = error, status == 404 || (500...599).contains(status) {
            return .serviceUnavailable
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .userAuthenticationRequired, .userCancelledAuthentication:
                return .accessDenied
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost,
                 .cannotConnectToHost, .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed:
                return .offline
            default: break
            }
        }
        return .reconnecting
    }

    private func isCurrent(_ session: Int) -> Bool {
        session == marketSession && !Task.isCancelled
    }

    /// Waits without blocking the main actor, and prevents a superseded session from retrying.
    private func waitForRetry(_ delay: Duration, session: Int) async -> Bool {
        do {
            try await timing.sleep(delay)
            return isCurrent(session)
        } catch {
            return false
        }
    }

    func clearOrderError() { orderError = nil }

    func prepareOrder() {
        clearOrderError()
        latestFill = nil
    }

    func execute(_ side: Side, quantity: Decimal?) {
        guard latestFill == nil else { return }
        do {
            let result = try TradingEngine.execute(
                side, quantity: quantity ?? 0, wallet: wallet, quote: liveQuote,
                now: timing.instant(), date: timing.now(), id: UUID(), rules: rules
            )
            guard let mark else { throw TradingError.staleQuote }
            do {
                try store.save(wallet: result.wallet, mark: mark, fill: result.fill)
            } catch {
                storageWarning = true
                Self.logger.error("Order save failed: \(String(describing: error), privacy: .private)")
                orderError = "The order could not be saved. Your balances are unchanged."
                return
            }
            wallet = result.wallet
            fills.append(result.fill)
            latestFill = result.fill
            orderError = nil
            recordSavedMark(mark)
        } catch TradingError.invalidQuantity {
            orderError = "Enter a positive \(wallet.pair.base) amount with up to \(rules.quantityScale) decimal places."
        } catch {
            orderError = error.localizedDescription
        }
    }

    private func watchHistory(_ refreshes: AsyncStream<Void>, session: Int) async {
        for await _ in refreshes {
            guard isCurrent(session) else { return }
            await loadHistory(session: session)
            if historyIssue == .accessDenied { return }
        }
    }

    private func loadHistory(session: Int) async {
        var failures = 0
        while isCurrent(session) {
            if let retryAt = historyRetryAt {
                let delay = timing.instant().duration(to: retryAt)
                if delay > .zero {
                    guard await waitForRetry(delay, session: session) else { return }
                }
                historyRetryAt = nil
            }
            do {
                let history = try await feed.history()
                guard isCurrent(session) else { return }
                let now = timing.now()
                let latestAllowed = now.addingTimeInterval(5)
                guard let newest = history.map(\.date).max(),
                      newest >= now.addingTimeInterval(-2 * Candle.interval),
                      history.allSatisfy({ $0.date <= latestAllowed }) else {
                    throw MarketError.invalidPayload
                }
                candleBook.replaceHistory(history)
                candles = candleBook.candles
                historyIssue = nil
                return
            } catch {
                guard isCurrent(session) else { return }
                let issue = Self.connectionIssue(for: error)
                historyIssue = issue
                Self.logger.notice("Market history unavailable: \(issue.title, privacy: .public); \(String(describing: error), privacy: .private)")
                if issue == .accessDenied { return }
                failures = retryPolicy.nextFailure(after: failures)
                if case MarketError.rateLimited(let delay) = error {
                    historyRetryAt = timing.instant().advanced(by: delay)
                    continue
                }
                guard await waitForRetry(retryPolicy.delay(failures: failures, jitter: timing.jitter()), session: session) else { return }
            }
        }
    }

    private func receive(_ tick: Quote, session: Int, attempt: Int) {
        guard isCurrent(session), attempt == streamAttempt, tick.pair == wallet.pair,
              tick.isFresh(at: timing.instant()), tick.hasRecentExchangeTime(at: timing.now()),
              mark.map({ tick.feedDate > $0.date || $0.date.timeIntervalSince(timing.now()) > 5 }) ?? true else { return }
        quote = tick
        mark = PortfolioMark(price: tick.price, date: tick.feedDate)
        connection = .live
        candleBook.accept(tick)
        candles = candleBook.candles
        if lastCheckpoint.map({ $0.duration(to: timing.instant()) >= .seconds(10) }) ?? true {
            checkpoint()
        }
    }

    private func checkpoint() {
        guard let mark, mark.date != persistedMarkDate else { return }
        lastCheckpoint = timing.instant()
        do {
            try store.save(wallet: wallet, mark: mark, fill: nil)
            recordSavedMark(mark)
        } catch {
            storageWarning = true
            Self.logger.error("Portfolio checkpoint failed: \(String(describing: error), privacy: .private)")
        }
    }

    private func recordSavedMark(_ mark: PortfolioMark) {
        persistedMarkDate = mark.date
        lastCheckpoint = timing.instant()
        storageWarning = false
    }
}
