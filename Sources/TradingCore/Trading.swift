import Foundation

public struct Candle: Identifiable, Equatable, Sendable {
    public let id: Int64
    public let open: Decimal
    public let high: Decimal
    public let low: Decimal
    public let close: Decimal

    public var date: Date { Date(timeIntervalSince1970: Double(id) / 1_000) }

    public init(id: Int64, open: Decimal, high: Decimal, low: Decimal, close: Decimal) throws {
        guard id > 0, id.isMultiple(of: 60_000),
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

    public func isFresh(at now: ContinuousClock.Instant) -> Bool {
        let age = received.duration(to: now)
        return age >= .zero && age < Self.lifetime
    }
}

public struct CandleBook: Sendable {
    public static let capacity = 60
    private var history: [Int64: Candle] = [:]
    private var stream: [Int64: Quote] = [:]

    public init() {}

    public var candles: [Candle] {
        let merged = history.merging(stream.mapValues(\.candle)) { _, live in live }
        return merged.values.sorted { $0.id < $1.id }
    }

    public mutating func replaceHistory(_ candles: [Candle]) {
        history = [:]
        for candle in candles { history[candle.id] = candle }
        trim()
    }

    public mutating func accept(_ quote: Quote) {
        if let previous = stream[quote.candle.id], previous.eventTime >= quote.eventTime { return }
        stream[quote.candle.id] = quote
        trim()
    }

    private mutating func trim() {
        let keep = Set(Set(history.keys).union(stream.keys).sorted().suffix(Self.capacity))
        history = history.filter { keep.contains($0.key) }
        stream = stream.filter { keep.contains($0.key) }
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

public enum TradingEngine {
    public static func execute(
        _ side: Side, quantity: Decimal, wallet: Wallet, quote: Quote?,
        now: ContinuousClock.Instant, date: Date, id: UUID
    ) throws -> (wallet: Wallet, fill: Fill) {
        guard let quote, quote.isFresh(at: now) else { throw TradingError.staleQuote }
        guard !quantity.isNaN, quantity > 0, quantity == roundedQuantity(quantity) else {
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

    public static func roundedQuantity(_ quantity: Decimal) -> Decimal {
        var input = quantity
        var result = Decimal()
        NSDecimalRound(&result, &input, 8, .down)
        return result
    }
}
