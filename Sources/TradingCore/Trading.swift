import Foundation

public enum MarketError: Error, Equatable {
    case http(Int), accessDenied, rateLimited(Duration), invalidPayload, timeout, unsupportedFrame
}

/// Adapts one market to the app's normalized one-minute candle and quote model.
public protocol MarketFeed: Sendable {
    var displayName: String { get }
    var pair: MarketPair { get }
    func history() async throws -> [Candle]
    func stream(onQuote: @escaping @Sendable (Quote) async -> Void) async throws
}

public extension MarketFeed {
    var displayName: String { "Market data" }
    var pair: MarketPair { .bitcoinUSD }
}


public struct MarketPair: Hashable, Codable, Sendable {
    public let base: String
    public let quote: String

    public init(base: String, quote: String) {
        self.base = base
        self.quote = quote
    }

    public static let bitcoinUSD = Self(base: "BTC", quote: "USD")
    public var isValid: Bool { !base.isEmpty && !quote.isEmpty && base != quote }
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
    public let pair: MarketPair
    public let eventTime: Int64
    public let received: ContinuousClock.Instant

    public var price: Decimal { candle.close }
    public var feedDate: Date { Date(timeIntervalSince1970: Double(eventTime) / 1_000) }

    public init(candle: Candle, eventTime: Int64, received: ContinuousClock.Instant, pair: MarketPair = .bitcoinUSD) {
        self.pair = pair
        self.candle = candle
        self.eventTime = eventTime
        self.received = received
    }

    public func hasRecentExchangeTime(at now: Date) -> Bool {
        let age = now.timeIntervalSince(feedDate)
        // A recently received event must also describe the current or just-closed minute.
        guard eventTime >= candle.id else { return false }
        return (-5...10).contains(age) && eventTime - candle.id <= Candle.intervalMilliseconds + 10_000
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
    public let pair: MarketPair
    public let baseBalance: Decimal
    public let quoteBalance: Decimal

    public init(pair: MarketPair, baseBalance: Decimal, quoteBalance: Decimal) {
        self.pair = pair
        self.baseBalance = baseBalance
        self.quoteBalance = quoteBalance
    }

    public init(usd: Decimal = 10_000, btc: Decimal = 0) {
        self.init(pair: .bitcoinUSD, baseBalance: btc, quoteBalance: usd)
    }

    public func balance(for asset: String) -> Decimal {
        if asset == pair.base { return baseBalance }
        if asset == pair.quote { return quoteBalance }
        return 0
    }

    public var usd: Decimal { balance(for: "USD") }
    public var btc: Decimal { balance(for: "BTC") }
    public func value(at mark: Decimal) -> Decimal { quoteBalance + baseBalance * mark }
}

public struct Fill: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let side: Side
    public let pair: MarketPair
    public let quantity: Decimal
    public let price: Decimal
    public let total: Decimal
    public let date: Date
    public let quoteDate: Date

    public init(id: UUID, side: Side, quantity: Decimal, price: Decimal, total: Decimal, date: Date, quoteDate: Date, pair: MarketPair = .bitcoinUSD) {
        self.pair = pair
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
    case invalidQuantity, staleQuote, marketMismatch, invalidWallet, insufficientBalance(String)

    public static let insufficientUSD = Self.insufficientBalance("USD")
    public static let insufficientBTC = Self.insufficientBalance("BTC")

    public var errorDescription: String? {
        switch self {
        case .invalidQuantity: "Enter a positive amount within the market quantity precision."
        case .staleQuote: "Wait for a fresh live price before placing an order."
        case .marketMismatch: "The quote belongs to a different trading market."
        case .invalidWallet: "The wallet balance is invalid or exceeds supported precision."
        case .insufficientBalance(let asset): "Your \(asset) balance is too low for this order."
        }
    }
}

public struct MarketRules: Sendable {
    public let quantityScale: Int
    public init(quantityScale: Int = 8) {
        precondition((0...18).contains(quantityScale))
        self.quantityScale = quantityScale
    }
    public static let standard = Self()

    private var step: Decimal { Decimal(sign: .plus, exponent: -quantityScale, significand: 1) }

    /// Allows incomplete editing states (empty text or a decimal separator).
    /// Rejects invalid edits instead of silently changing a pasted order amount.
    public func acceptsQuantityInput(_ input: String, locale: Locale) -> Bool {
        let separator = locale.decimalSeparator ?? "."
        let parts = input.components(separatedBy: separator)
        guard parts.count <= 2, parts[0].count <= 24,
              parts.count == 1 || (quantityScale > 0 && parts[1].count <= quantityScale) else { return false }
        return parts.joined().unicodeScalars.allSatisfy { $0.properties.numericType == .decimal }
    }

    public func parse(_ input: String, locale: Locale) -> Decimal? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard acceptsQuantityInput(trimmed, locale: locale) else { return nil }
        let parts = trimmed.components(separatedBy: locale.decimalSeparator ?? ".")
        guard !parts.joined().isEmpty else { return nil }
        let normalized = parts.map { $0.compactMap(\.wholeNumberValue).map(String.init).joined() }
        return Decimal(string: normalized.joined(separator: "."), locale: Locale(identifier: "en_US_POSIX"))
    }

    public func maximum(for side: Side, wallet: Wallet, quote: Quote?) -> Decimal? {
        guard wallet.pair.isValid, !wallet.baseBalance.isNaN, !wallet.quoteBalance.isNaN,
              wallet.baseBalance >= 0, wallet.quoteBalance >= 0 else { return nil }
        if side == .sell { return roundedDown(wallet.baseBalance) }
        guard let quote, quote.pair == wallet.pair else { return nil }
        let amount = roundedDown(wallet.quoteBalance / quote.price)
        guard !amount.isNaN, amount >= 0 else { return nil }
        let total = amount * quote.price
        guard !total.isNaN else { return nil }
        return total > wallet.quoteBalance ? max(0, amount - step) : amount
    }

    func roundedDown(_ quantity: Decimal) -> Decimal {
        var input = quantity
        var result = Decimal()
        NSDecimalRound(&result, &input, quantityScale, .down)
        return result
    }
}

public enum BitcoinQuantity {
    public static let scale = MarketRules.standard.quantityScale
    public static func parse(_ input: String, locale: Locale) -> Decimal? {
        MarketRules.standard.parse(input, locale: locale)
    }
    public static func maximum(for side: Side, wallet: Wallet, quote: Quote?) -> Decimal? {
        MarketRules.standard.maximum(for: side, wallet: wallet, quote: quote)
    }
}

public enum TradingEngine {
    public static func execute(
        _ side: Side, quantity: Decimal, wallet: Wallet, quote: Quote?,
        now: ContinuousClock.Instant, date: Date, id: UUID, rules: MarketRules = .standard
    ) throws -> (wallet: Wallet, fill: Fill) {
        guard let quote, quote.isFresh(at: now), quote.hasRecentExchangeTime(at: date) else {
            throw TradingError.staleQuote
        }
        guard quote.pair == wallet.pair, wallet.pair.isValid else { throw TradingError.marketMismatch }
        guard !wallet.baseBalance.isNaN, !wallet.quoteBalance.isNaN,
              wallet.baseBalance >= 0, wallet.quoteBalance >= 0 else { throw TradingError.invalidWallet }
        guard !quantity.isNaN, quantity > 0, quantity == rules.roundedDown(quantity) else {
            throw TradingError.invalidQuantity
        }
        if side == .sell, quantity > wallet.baseBalance { throw TradingError.insufficientBalance(wallet.pair.base) }
        let total = quantity * quote.price
        guard !total.isNaN, total > 0 else { throw TradingError.invalidQuantity }
        if side == .buy, total > wallet.quoteBalance { throw TradingError.insufficientBalance(wallet.pair.quote) }
        let next = switch side {
        case .buy: Wallet(pair: wallet.pair, baseBalance: wallet.baseBalance + quantity, quoteBalance: wallet.quoteBalance - total)
        case .sell: Wallet(pair: wallet.pair, baseBalance: wallet.baseBalance - quantity, quoteBalance: wallet.quoteBalance + total)
        }
        guard !next.baseBalance.isNaN, !next.quoteBalance.isNaN,
              next.baseBalance >= 0, next.quoteBalance >= 0,
              !next.value(at: quote.price).isNaN else { throw TradingError.invalidWallet }
        return (next, Fill(id: id, side: side, quantity: quantity, price: quote.price,
                           total: total, date: date, quoteDate: quote.feedDate, pair: wallet.pair))
    }

}
