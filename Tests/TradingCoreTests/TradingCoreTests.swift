import Foundation
import Testing
@testable import TradingCore

private let candleID: Int64 = 1_680_000_000_000
private let candleDate = Date(timeIntervalSince1970: Double(candleID) / 1_000)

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
                                        quote: tick, now: time, date: candleDate, id: UUID())
    #expect(buy.wallet.usd == Decimal(string: "3827.161"))
    #expect(buy.wallet.value(at: tick.price) == 10_000)
    #expect(buy.fill.price == tick.price)
    #expect(buy.fill.quoteDate == tick.feedDate)
    let sell = try TradingEngine.execute(.sell, quantity: buy.wallet.btc, wallet: buy.wallet,
                                         quote: tick, now: time, date: candleDate, id: UUID())
    #expect(sell.wallet == initial)
}

@Test func saleUsesNewPriceAndRealizesGain() throws {
    let time = ContinuousClock.now
    let sell = try TradingEngine.execute(.sell, quantity: Decimal(string: "0.1")!,
                                         wallet: Wallet(usd: 5_000, btc: Decimal(string: "0.1")!),
                                         quote: quote(price: 52_100, received: time),
                                         now: time, date: candleDate, id: UUID())
    #expect(sell.wallet == Wallet(usd: 10_210, btc: 0))
    #expect(sell.fill.total == 5_210)
}

@Test func refusesStaleAndAbsentPrices() throws {
    let time = ContinuousClock.now
    let tick = try quote(received: time)
    #expect(throws: TradingError.staleQuote) {
        try TradingEngine.execute(.buy, quantity: 1, wallet: Wallet(), quote: tick,
                                  now: time.advanced(by: .seconds(10)), date: candleDate, id: UUID())
    }
    #expect(throws: TradingError.staleQuote) {
        try TradingEngine.execute(.buy, quantity: 1, wallet: Wallet(), quote: nil,
                                  now: time, date: candleDate, id: UUID())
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
                                      now: time, date: candleDate, id: UUID())
        }
    }
}

@Test func exactBalanceMayBeSpent() throws {
    let time = ContinuousClock.now
    let buy = try TradingEngine.execute(.buy, quantity: Decimal(string: "0.2")!, wallet: Wallet(),
                                        quote: quote(received: time), now: time, date: candleDate, id: UUID())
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
                                          now: time, date: candleDate, id: UUID())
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

@Test func responseErrorsDistinguishAccessThrottlingAndServiceOutages() throws {
    let url = try #require(URL(string: "https://data-api.binance.vision"))
    let now = Date(timeIntervalSince1970: 0)
    func response(_ status: Int, _ retryAfter: String? = nil) throws -> HTTPURLResponse {
        try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                    headerFields: retryAfter.map { ["Retry-After": $0] }))
    }
    #expect(BinanceFeed.responseError(try response(401)) == .accessDenied)
    #expect(BinanceFeed.responseError(try response(451)) == .accessDenied)
    #expect(BinanceFeed.responseError(try response(400), body: Data("{\"code\":-2015}".utf8)) == .accessDenied)
    #expect(BinanceFeed.responseError(try response(429, "123")) == .rateLimited(.seconds(123)))
    #expect(BinanceFeed.responseError(try response(418, "Thu, 01 Jan 1970 00:02:00 GMT"), now: now) == .rateLimited(.seconds(120)))
    #expect(BinanceFeed.responseError(try response(429, "invalid")) == .rateLimited(.seconds(60)))
    #expect(BinanceFeed.responseError(try response(503)) == .http(503))
    #expect(BinanceFeed.responseError(try response(101)) == nil)
}

@Test func silentSocketDeadlineIsNotExtendedByDuplicateDelayedOrFutureQuotes() throws {
    let start = ContinuousClock.now
    let tick = try quote(received: start.advanced(by: .seconds(1)))
    var watchdog = QuoteWatchdog(startedAt: start)
    let firstAccepted = watchdog.accept(tick, wallTime: tick.feedDate)
    #expect(firstAccepted)
    let deadline = watchdog.deadline

    let duplicate = try quote(received: start.advanced(by: .seconds(5)))
    let duplicateAccepted = watchdog.accept(duplicate, wallTime: tick.feedDate)
    #expect(!duplicateAccepted)
    let newer = try quote(eventOffset: 2, received: start.advanced(by: .seconds(5)))
    let delayedAccepted = watchdog.accept(newer, wallTime: newer.feedDate.addingTimeInterval(11))
    #expect(!delayedAccepted)
    let futureAccepted = watchdog.accept(newer, wallTime: newer.feedDate.addingTimeInterval(-6))
    #expect(!futureAccepted)
    #expect(watchdog.deadline == deadline)

    let late = try quote(eventOffset: 3, received: deadline)
    let lateAccepted = watchdog.accept(late, wallTime: late.feedDate)
    #expect(!lateAccepted)
}

@Test func genericEngineTradesEtherAndRejectsBitcoinQuotes() throws {
    let pair = MarketPair(base: "ETH", quote: "USD")
    let now = ContinuousClock.now
    let wallet = Wallet(pair: pair, baseBalance: 0, quoteBalance: 10_000)
    let bitcoin = try quote(price: 50_000, received: now)
    #expect(throws: TradingError.marketMismatch) {
        try TradingEngine.execute(.buy, quantity: 1, wallet: wallet, quote: bitcoin,
                                  now: now, date: candleDate, id: UUID())
    }
    let candle = try Candle(id: candleID, open: 2_000, high: 2_000, low: 2_000, close: 2_000)
    let ether = Quote(candle: candle, eventTime: candleID + 1, received: now, pair: pair)
    let result = try TradingEngine.execute(.buy, quantity: 1, wallet: wallet, quote: ether,
                                           now: now, date: candleDate, id: UUID())
    #expect(result.wallet.balance(for: "ETH") == 1)
    #expect(result.wallet.balance(for: "USD") == 8_000)
    #expect(result.fill.pair == pair)
    #expect(throws: TradingError.invalidQuantity) {
        try TradingEngine.execute(.buy, quantity: Decimal(string: "0.001")!, wallet: wallet,
                                  quote: ether, now: now, date: candleDate, id: UUID(),
                                  rules: MarketRules(quantityScale: 2))
    }
}

@Test func apiRequestDefaultsAndQueryEncodingAreReusable() throws {
    struct Search: APIRequest {
        typealias Response = [String]
        let path = "/search"
        var queryItems: [URLQueryItem] { [.init(name: "q", value: "a & b")] }
    }
    let request = try Search().urlRequest(baseURL: URL(string: "https://example.com/v1")!)
    #expect(request.httpMethod == "GET")
    #expect(request.timeoutInterval == 10)
    #expect(request.url?.path == "/v1/search")
    #expect(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == "a & b")
}

@Test func configurableBinanceStreamUsesItsOwnSymbolAndPair() throws {
    let pair = MarketPair(base: "ETH", quote: "USD")
    let configuration = BinanceConfiguration(pair: pair, symbol: "ETHUSDT")
    #expect(try configuration.streamRequest().url?.path == "/ws/ethusdt@kline_1m")
    let event = Data("""
    {"e":"kline","E":1680000001750,"s":"ETHUSDT",
     "k":{"t":1680000000000,"i":"1m","o":"2000","h":"2001","l":"1999","c":"2000"}}
    """.utf8)
    let tick = try BinanceFeed.decodeQuote(event, received: .now, configuration: configuration)
    #expect(tick.pair == pair)
    #expect(throws: MarketError.invalidPayload) {
        try BinanceFeed.decodeQuote(event, received: .now)
    }
}

@Test func httpClientDecodesTypedResponseUsingInjectedTransport() async throws {
    struct StatusRequest: APIRequest {
        struct Response: Decodable, Sendable { let status: String }
        let path = "/status"
    }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubHTTP.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let client = HTTPClient(baseURL: URL(string: "https://example.com")!, session: session)
    let response = try await client.send(StatusRequest())
    #expect(response.status == "ok")
}

private final class StubHTTP: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{\"status\":\"ok\"}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Test func quantityEditingAllowsOnlyLocalizedDigitsAndSingleSeparator() {
    let rules = MarketRules.standard
    let english = Locale(identifier: "en_US")
    for valid in ["", ".", "0.", ".25", "0.12345678", "123"] {
        #expect(rules.acceptsQuantityInput(valid, locale: english))
    }
    for invalid in ["a", "1a2", "1.2.3", "-1", "+1", "1e2", "1,000", "0.123456789", " 1", "¹"] {
        #expect(!rules.acceptsQuantityInput(invalid, locale: english))
    }
    #expect(rules.parse(".", locale: english) == nil)
    #expect(rules.parse(".25", locale: english) == Decimal(string: "0.25"))
    #expect(rules.acceptsQuantityInput("0,25", locale: Locale(identifier: "de_DE")))
    #expect(rules.acceptsQuantityInput("٠٫٢٥", locale: Locale(identifier: "ar_EG")))
    #expect(!MarketRules(quantityScale: 0).acceptsQuantityInput("1.", locale: english))
}

@Test func engineRejectsRecentlyReceivedButOldOrIncoherentExchangeQuotes() throws {
    let now = ContinuousClock.now
    let tick = try quote(received: now)
    let stale = tick.feedDate.addingTimeInterval(11)
    #expect(throws: TradingError.staleQuote) {
        try TradingEngine.execute(.buy, quantity: 0.01, wallet: Wallet(), quote: tick,
                                  now: now, date: stale, id: UUID())
    }
    let wrongMinute = Quote(candle: tick.candle, eventTime: candleID + 120_000, received: now)
    #expect(!wrongMinute.hasRecentExchangeTime(at: wrongMinute.feedDate))
    #expect(throws: TradingError.staleQuote) {
        try TradingEngine.execute(.buy, quantity: 0.01, wallet: Wallet(), quote: wrongMinute,
                                  now: now, date: wrongMinute.feedDate, id: UUID())
    }
}

@Test func invalidWalletCannotProduceAnOrderOrMaximum() throws {
    let now = ContinuousClock.now
    let tick = try quote(received: now)
    for wallet in [Wallet(usd: -1), Wallet(btc: -1), Wallet(usd: .nan)] {
        #expect(MarketRules.standard.maximum(for: .buy, wallet: wallet, quote: tick) == nil)
        #expect(MarketRules.standard.maximum(for: .sell, wallet: wallet, quote: tick) == nil)
        #expect(throws: TradingError.invalidWallet) {
            try TradingEngine.execute(.buy, quantity: 0.01, wallet: wallet, quote: tick,
                                      now: now, date: tick.feedDate, id: UUID())
        }
    }
}
