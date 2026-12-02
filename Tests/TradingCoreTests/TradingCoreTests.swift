import Foundation
import Testing
@testable import TradingCore

private let candleID: Int64 = 1_680_000_000_000

private func quote(price: Int = 50_000, eventOffset: Int64 = 1,
                   received: ContinuousClock.Instant = .now) throws -> Quote {
    let value = Decimal(price)
    return Quote(candle: try Candle(id: candleID, open: value, high: value, low: value, close: value),
                 eventTime: candleID + eventOffset, received: received)
}

@Test func roundTripConservesValueAtTheFillPrice() throws {
    let time = ContinuousClock.now
    let tick = try quote(received: time)
    let initial = Wallet()
    let buy = try TradingEngine.execute(.buy, quantity: Decimal(string: "0.12345678")!, wallet: initial,
                                        quote: tick, now: time, date: .now, id: UUID())
    #expect(buy.wallet.usd == Decimal(string: "3827.161"))
    #expect(buy.wallet.value(at: tick.price) == 10_000)
    #expect(buy.fill.price == tick.price)
    #expect(buy.fill.quoteDate == tick.feedDate)
    let sell = try TradingEngine.execute(.sell, quantity: buy.wallet.btc, wallet: buy.wallet,
                                         quote: tick, now: time, date: .now, id: UUID())
    #expect(sell.wallet == initial)
}

@Test func saleUsesNewPriceAndRealizesGain() throws {
    let time = ContinuousClock.now
    let sell = try TradingEngine.execute(.sell, quantity: Decimal(string: "0.1")!,
                                         wallet: Wallet(usd: 5_000, btc: Decimal(string: "0.1")!),
                                         quote: quote(price: 52_100, received: time),
                                         now: time, date: .now, id: UUID())
    #expect(sell.wallet == Wallet(usd: 10_210, btc: 0))
    #expect(sell.fill.total == 5_210)
}

@Test func refusesStaleAndAbsentPrices() throws {
    let time = ContinuousClock.now
    let tick = try quote(received: time)
    #expect(throws: TradingError.staleQuote) {
        try TradingEngine.execute(.buy, quantity: 1, wallet: Wallet(), quote: tick,
                                  now: time.advanced(by: .seconds(10)), date: .now, id: UUID())
    }
    #expect(throws: TradingError.staleQuote) {
        try TradingEngine.execute(.buy, quantity: 1, wallet: Wallet(), quote: nil,
                                  now: time, date: .now, id: UUID())
    }
}

@Test func rejectsOverdraftsAndInvalidBTCAmounts() throws {
    let time = ContinuousClock.now
    let tick = try quote(received: time)
    let cases: [(Side, Decimal, TradingError)] = [
        (.buy, 1, .insufficientUSD), (.sell, 1, .insufficientBTC),
        (.buy, 0, .invalidQuantity), (.buy, -1, .invalidQuantity),
        (.buy, Decimal(string: "0.000000001")!, .invalidQuantity)
    ]
    for (side, quantity, error) in cases {
        #expect(throws: error) {
            try TradingEngine.execute(side, quantity: quantity, wallet: Wallet(), quote: tick,
                                      now: time, date: .now, id: UUID())
        }
    }
}

@Test func exactBalanceMayBeSpent() throws {
    let time = ContinuousClock.now
    let buy = try TradingEngine.execute(.buy, quantity: Decimal(string: "0.2")!, wallet: Wallet(),
                                        quote: quote(received: time), now: time, date: .now, id: UUID())
    #expect(buy.wallet.usd == 0)
}

@Test func lateRESTAndOlderSocketEventsCannotOverwriteLiveCandle() throws {
    var book = CandleBook()
    let live = try quote(price: 51_005, eventOffset: 20)
    book.accept(live)
    book.replaceHistory([try quote(price: 50_003).candle])
    book.accept(try quote(price: 49_990, eventOffset: 19))
    #expect(book.candles == [live.candle])
}

@Test func candleBookStaysBoundedAndSorted() throws {
    var book = CandleBook()
    let rows = try (0..<70).reversed().map {
        try Candle(id: candleID + Int64($0) * 60_000, open: 50, high: 55, low: 45, close: 53)
    }
    book.replaceHistory(rows)
    #expect(book.candles.count == 60)
    #expect(book.candles.first?.id == candleID + 600_000)
    #expect(book.candles.last?.id == candleID + 69 * 60_000)
}

@Test func parsesRESTAndWebSocketFixtures() throws {
    let data = Data("""
    [[1680000000000,"50000.00","52110.00","49990.00","52100.05","1.222","unused"]]
    """.utf8)
    let event = Data("""
    {"e":"kline","E":1680000001750,"s":"BTCUSDT",
     "k":{"t":1680000000000,"i":"1m","o":"50000.00","h":"52110.00","l":"49990.00","c":"52100.05"}}
    """.utf8)
    let rows = try BinanceFeed.decodeHistory(data)
    let tick = try BinanceFeed.decodeQuote(event, received: .now)
    #expect(rows == [tick.candle])
    #expect(tick.price == Decimal(string: "52100.05"))
    #expect(tick.eventTime == 1_680_000_001_750)
}

@Test func rejectsMalformedOrInvertedCandles() throws {
    let invalid = Data("""
    [[1680000000000,"50000.00","49000.00","48000.00","51000.00"]]
    """.utf8)
    #expect(throws: MarketError.invalidPayload) { try BinanceFeed.decodeHistory(invalid) }
}

@Test func backfillRepairsAClosedCandleWithoutOverwritingTheCurrentLiveCandle() throws {
    var book = CandleBook()
    let currentID = candleID + 60_000
    let incomplete = try quote(price: 50_000)
    let closed = try quote(price: 50_100).candle
    let currentLive = try Candle(id: currentID, open: 50_200, high: 50_300, low: 50_200, close: 50_300)
    let currentREST = try Candle(id: currentID, open: 50_200, high: 50_200, low: 50_200, close: 50_200)

    book.accept(incomplete)
    book.accept(Quote(candle: currentLive, eventTime: currentID + 2, received: .now))
    book.replaceHistory([closed, currentREST])
    book.accept(try quote(price: 50_001, eventOffset: 2))
    #expect(book.candles == [closed, currentLive])
}

@Test func localizedInputRejectsTrailingJunkAndExcessPrecision() {
    let german = Locale(identifier: "de_DE")
    let arabic = Locale(identifier: "ar_EG")
    #expect(BitcoinQuantity.parse(" 0,12345678 ", locale: german) == Decimal(string: "0.12345678"))
    #expect(BitcoinQuantity.parse("٠٫٢٥", locale: arabic) == Decimal(string: "0.25"))
    #expect(BitcoinQuantity.parse("0,123456789", locale: german) == nil)
    #expect(BitcoinQuantity.parse("123 BTC", locale: german) == nil)
    #expect(BitcoinQuantity.parse("¹", locale: german) == nil)
}

@Test func maximumBuyCanBeExecutedWithoutOverdrawing() throws {
    let time = ContinuousClock.now
    let tick = try quote(price: 52_137, received: time)
    let wallet = Wallet()
    let amount = try #require(BitcoinQuantity.maximum(for: .buy, wallet: wallet, quote: tick))
    let order = try TradingEngine.execute(.buy, quantity: amount, wallet: wallet, quote: tick,
                                          now: time, date: .now, id: UUID())
    #expect(order.wallet.usd >= 0)
    #expect(order.wallet.usd < tick.price * Decimal(string: "0.00000001")!)
}

@Test func decoderRejectsPricesWithNonNumericSuffixes() {
    let invalid = Data("""
    [[1680000000000,"50000oops","52110.00","49990.00","52100.05"]]
    """.utf8)
    #expect(throws: MarketError.invalidPayload) { try BinanceFeed.decodeHistory(invalid) }
}

@Test func candleWindowEvictsOldPricesAfterALongNetworkGap() throws {
    var book = CandleBook()
    let old = try quote()
    book.accept(old)
    let newID = candleID + 60_000 * 75
    let current = try Candle(id: newID, open: 55_000, high: 55_000, low: 55_000, close: 55_000)
    book.accept(Quote(candle: current, eventTime: newID + 1, received: .now))
    book.accept(old)
    #expect(book.candles == [current])
}
