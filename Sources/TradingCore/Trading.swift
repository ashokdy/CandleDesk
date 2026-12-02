import Foundation

public enum MarketError: Error, Equatable {
    case http(Int), accessDenied, rateLimited(Duration), invalidPayload, timeout, unsupportedFrame
}

/// Adapts one market to the app's normalized one-minute candle and quote model.
public protocol MarketFeed: Sendable {
    var displayName: String { get }
    func history() async throws -> [Candle]
    func stream(onQuote: @escaping @Sendable (Quote) async -> Void) async throws
}

public extension MarketFeed {
    var displayName: String { "Market data" }
}


public struct Candle: Identifiable, Equatable, Sendable {
    static let intervalMilliseconds: Int64 = 60_000
    public static let interval = Double(intervalMilliseconds) / 1_000
    public let id: Int64
    public let open: Decimal
    public let high: Decimal
    public let low: Decimal
    public let close: Decimal

    public var date: Date { Date(timeIntervalSince1970: Double(id) / 1_000) }

    public init(id: Int64, open: Decimal, high: Decimal, low: Decimal, close: Decimal) throws {
        guard id > 0, id.isMultiple(of: Self.intervalMilliseconds),
              [open, high, low, close].allSatisfy({ !$0.isNaN && $0 > 0 }),
              high >= max(open, close), low <= min(open, close) else { throw MarketError.invalidPayload }
        self.id = id
        self.open = open
        self.high = high
        self.low = low
        self.close = close
    }
}

public struct Quote: Equatable, Sendable {
    public static let lifetime: Duration = .seconds(10)
    public let candle: Candle
    public let eventTime: Int64
    public let received: ContinuousClock.Instant

    public var price: Decimal { candle.close }
    public var feedDate: Date { Date(timeIntervalSince1970: Double(eventTime) / 1_000) }

    public init(candle: Candle, eventTime: Int64, received: ContinuousClock.Instant) {
        self.candle = candle
        self.eventTime = eventTime
        self.received = received
    }

    public func hasRecentExchangeTime(at now: Date) -> Bool {
        let age = now.timeIntervalSince(feedDate)
        return (-5...10).contains(age)
    }

    public func isFresh(at now: ContinuousClock.Instant) -> Bool {
        let age = received.duration(to: now)
        return age >= .zero && age < Self.lifetime
    }
}

public struct CandleBook: Sendable {
    public static let capacity = 60
    private var newestHistoryID: Int64 = 0
    private var streamedEventTimes: [Int64: Int64] = [:]
    public private(set) var candles: [Candle] = []

    public init() {}

    public mutating func replaceHistory(_ history: [Candle]) {
        guard let newest = history.map(\.id).max(), newest >= newestHistoryID else { return }
        newestHistoryID = newest
        var merged = Dictionary(uniqueKeysWithValues: candles.map { ($0.id, $0) })
        for candle in history {
            if candle.id < newest || streamedEventTimes[candle.id] == nil {
                merged[candle.id] = candle
            }
        }
        candles = merged.values.sorted { $0.id < $1.id }
        discardExpiredCandles()
    }

    public mutating func accept(_ quote: Quote) {
        let candle = quote.candle
        guard candle.id >= newestHistoryID,
              quote.eventTime > streamedEventTimes[candle.id, default: 0] else { return }
        if let last = candles.last, candle.id < Self.windowStart(endingAt: last.id) { return }
        streamedEventTimes[candle.id] = quote.eventTime
        if let index = candles.firstIndex(where: { $0.id >= candle.id }) {
            if candles[index].id == candle.id {
                candles[index] = candle
                return
            }
            candles.insert(candle, at: index)
        } else {
            candles.append(candle)
        }
        discardExpiredCandles()
    }

    private mutating func discardExpiredCandles() {
        guard let last = candles.last else { return }
        let cutoff = Self.windowStart(endingAt: last.id)
        let expired = candles.prefix { $0.id < cutoff }
        guard !expired.isEmpty else { return }
        for candle in expired { streamedEventTimes.removeValue(forKey: candle.id) }
        candles.removeFirst(expired.count)
    }

    private static func windowStart(endingAt id: Int64) -> Int64 {
        id - Int64(capacity - 1) * Candle.intervalMilliseconds
    }
}

public enum Side: String, Codable, CaseIterable, Identifiable, Sendable {
    case buy, sell

    public var id: Self { self }
}

public struct Wallet: Equatable, Sendable {
    public let usd: Decimal
    public let btc: Decimal

    public init(usd: Decimal = 10_000, btc: Decimal = 0) {
        self.usd = usd
        self.btc = btc
    }

    public func value(at mark: Decimal) -> Decimal { usd + btc * mark }
}

public struct Fill: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let side: Side
    public let quantity: Decimal
    public let price: Decimal
    public let total: Decimal
    public let date: Date
    public let quoteDate: Date

    public init(id: UUID, side: Side, quantity: Decimal, price: Decimal, total: Decimal, date: Date, quoteDate: Date) {
        self.id = id
        self.side = side
        self.quantity = quantity
        self.price = price
        self.total = total
        self.date = date
        self.quoteDate = quoteDate
    }
}

public enum TradingError: LocalizedError, Equatable {
    case invalidQuantity, staleQuote, insufficientUSD, insufficientBTC

    public var errorDescription: String? {
        switch self {
        case .invalidQuantity: "Enter a positive BTC amount with up to 8 decimal places."
        case .staleQuote: "Wait for a fresh live price before placing an order."
        case .insufficientUSD: "Your USD balance is too low for this order."
        case .insufficientBTC: "Your BTC balance is too low for this order."
        }
    }
}

public enum BitcoinQuantity {
    public static let scale = 8
    private static let step = Decimal(sign: .plus, exponent: -scale, significand: 1)

    public static func parse(_ input: String, locale: Locale) -> Decimal? {
        let separator = locale.decimalSeparator ?? "."
        let parts = input.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: separator)
        guard parts.count <= 2, parts[0].count <= 24,
              parts.count == 1 || parts[1].count <= scale else { return nil }

        let digits = parts.joined()
        guard !digits.isEmpty,
              digits.unicodeScalars.allSatisfy({ $0.properties.numericType == .decimal }) else { return nil }
        let normalized = parts.map { $0.compactMap(\.wholeNumberValue).map(String.init).joined() }
        return Decimal(string: normalized.joined(separator: "."), locale: Locale(identifier: "en_US_POSIX"))
    }

    public static func maximum(for side: Side, wallet: Wallet, quote: Quote?) -> Decimal? {
        if side == .sell { return wallet.btc }
        guard let quote else { return nil }
        let amount = roundedDown(wallet.usd / quote.price)
        return amount * quote.price > wallet.usd ? amount - step : amount
    }

    static func roundedDown(_ quantity: Decimal) -> Decimal {
        var input = quantity
        var result = Decimal()
        NSDecimalRound(&result, &input, scale, .down)
        return result
    }
}

public enum TradingEngine {
    public static func execute(
        _ side: Side, quantity: Decimal, wallet: Wallet, quote: Quote?,
        now: ContinuousClock.Instant, date: Date, id: UUID
    ) throws -> (wallet: Wallet, fill: Fill) {
        guard let quote, quote.isFresh(at: now) else { throw TradingError.staleQuote }
        guard !quantity.isNaN, quantity > 0, quantity == BitcoinQuantity.roundedDown(quantity) else {
            throw TradingError.invalidQuantity
        }
        if side == .sell, quantity > wallet.btc { throw TradingError.insufficientBTC }
        let total = quantity * quote.price
        guard !total.isNaN, total > 0 else { throw TradingError.invalidQuantity }
        if side == .buy, total > wallet.usd { throw TradingError.insufficientUSD }
        let next = switch side {
        case .buy: Wallet(usd: wallet.usd - total, btc: wallet.btc + quantity)
        case .sell: Wallet(usd: wallet.usd + total, btc: wallet.btc - quantity)
        }
        return (next, Fill(id: id, side: side, quantity: quantity, price: quote.price,
                           total: total, date: date, quoteDate: quote.feedDate))
    }

}
