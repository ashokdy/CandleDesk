import Foundation
import Testing
import TradingCore
@testable import DeskRuntime

@MainActor
@Test func onDeviceStoreRestoresWalletMarkAndOrderedLedger() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("wallet.store")
    let date = Date(timeIntervalSince1970: 1_680_000_000)
    let mark = PortfolioMark(price: Decimal(string: "52100.05")!, date: date)
    let quantity = Decimal(string: "0.00001234")!
    let debit = quantity * mark.price
    let first = Fill(id: UUID(), side: .buy, quantity: quantity, price: mark.price, total: debit,
                     date: date, quoteDate: date)
    let second = Fill(id: UUID(), side: .sell, quantity: quantity, price: mark.price, total: debit,
                      date: date, quoteDate: date)
    let firstWallet = Wallet(usd: 10_000 - debit, btc: quantity)
    do {
        let store = try SwiftDataTradingStore(url: url)
        #expect(try store.load().wallet == Wallet())
        try store.save(wallet: firstWallet, mark: mark, fill: first)
    }
    do {
        let store = try SwiftDataTradingStore(url: url)
        let holding = try store.load()
        #expect(holding.wallet == firstWallet)
        #expect(holding.mark.map { holding.wallet.value(at: $0.price) } == 10_000)
        #expect(holding.fills == [first])
        try store.save(wallet: Wallet(), mark: mark, fill: second)
        try store.save(wallet: Wallet(), mark: mark, fill: nil)
    }
    let restored = try SwiftDataTradingStore(url: url).load()
    #expect(restored.wallet == Wallet())
    #expect(restored.mark?.price == mark.price)
    #expect(restored.mark?.date == mark.date)
    #expect(restored.fills == [first, second])
}

@MainActor
@Test func rejectedWriteCannotPublishAFillOrDebitTheWallet() async throws {
    let candle = try Candle(id: 1_680_000_000_000, open: 50_000, high: 50_000, low: 50_000, close: 50_000)
    let store = FailingOrderStore()
    let desk = try TradingDesk(store: store, feed: SingleQuoteFeed(candle: candle),
                               timing: .init(now: { candle.date }))
    let session = Task { await desk.followMarket() }
    defer { session.cancel() }
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while !desk.isLive, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    try #require(desk.isLive)
    let quantity = Decimal(string: "0.1")!
    desk.execute(.buy, quantity: quantity)
    #expect(desk.wallet == Wallet())
    #expect(desk.fills.isEmpty)
    #expect(desk.latestFill == nil)
    #expect(desk.orderError != nil)
    #expect(store.submittedFill?.price == candle.close)

    store.rejectOrder = false
    desk.execute(.buy, quantity: quantity)
    desk.execute(.buy, quantity: quantity)
    #expect(desk.wallet == Wallet(usd: 5_000, btc: quantity))
    #expect(desk.fills.count == 1)
}

private struct SingleQuoteFeed: MarketFeed {
    let candle: Candle

    func history() async throws -> [Candle] { [candle] }

    func stream(onQuote: @escaping @Sendable (Quote) async -> Void) async throws {
        await onQuote(Quote(candle: candle, eventTime: candle.id + 1, received: .now))
        try await Task.sleep(for: .seconds(60))
    }
}

@MainActor
private final class FailingOrderStore: TradingStore {
    enum WriteError: Error { case rejected }
    var rejectOrder = true
    var initialMark: PortfolioMark?
    private(set) var submittedFill: Fill?

    func load() throws -> (wallet: Wallet, mark: PortfolioMark?, fills: [Fill]) {
        (Wallet(), initialMark, [])
    }

    func save(wallet: Wallet, mark: PortfolioMark, fill: Fill?) throws {
        guard let fill else { return }
        submittedFill = fill
        if rejectOrder { throw WriteError.rejected }
    }
}

@MainActor
@Test func suspensionDisqualifiesThePreviouslyLiveQuote() async throws {
    let candle = try Candle(id: 1_680_000_000_000, open: 50_000, high: 50_000, low: 50_000, close: 50_000)
    let store = FailingOrderStore()
    let desk = try TradingDesk(store: store, feed: SingleQuoteFeed(candle: candle),
                               timing: .init(now: { candle.date }))
    let session = Task { await desk.followMarket() }
    defer { session.cancel() }
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while !desk.isLive, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    try #require(desk.isLive)

    desk.suspend()
    desk.execute(.buy, quantity: Decimal(string: "0.1"))
    #expect(desk.liveQuote == nil)
    #expect(desk.mark?.price == candle.close)
    #expect(desk.orderError == TradingError.staleQuote.localizedDescription)
    #expect(store.submittedFill == nil)
}

@MainActor
@Test func reconnectDropsLateCallbacksAndRecoversFromNetworkLoss() async throws {
    let candle = try Candle(id: 1_680_000_000_000, open: 50_000, high: 50_000, low: 50_000, close: 50_000)
    let feed = ReconnectingFeed(candle: candle)
    let desk = try TradingDesk(store: FailingOrderStore(), feed: feed, timing: .init(
        now: { candle.date.addingTimeInterval(5) },
        jitter: { 0 },
        sleep: { _ in }
    ))
    await desk.followMarket()
    #expect(desk.connection == .accessDenied)
    #expect(await feed.attempts == 2)
    #expect(desk.mark?.date == candle.date.addingTimeInterval(3))
    #expect(desk.liveQuote == nil)
}

@MainActor
@Test func rateLimitCooldownSurvivesSuspensionAndUsesTheServerDelay() async throws {
    let instant = ContinuousClock.now
    let delays = RecordedDelays()
    let feed = RateLimitedFeed()
    let desk = try TradingDesk(store: FailingOrderStore(), feed: feed, timing: .init(
        instant: { instant },
        sleep: { duration in
            await delays.record(duration)
            throw CancellationError()
        }
    ))
    await desk.followMarket()
    #expect(desk.connection == .rateLimited)
    desk.suspend()
    await desk.followMarket()
    #expect(await delays.values == [.seconds(120), .seconds(120)])
    #expect(await feed.attempts == 1)
    #expect(desk.liveQuote == nil)
}

@MainActor
@Test func delayedQuoteCannotOverwriteCachedPriceOrFundAnOrder() async throws {
    let candle = try Candle(id: 1_680_000_000_000, open: 50_000, high: 50_000, low: 50_000, close: 50_000)
    let store = FailingOrderStore()
    let desk = try TradingDesk(store: store, feed: ReconnectingFeed(candle: candle), timing: .init(
        now: { candle.date.addingTimeInterval(60) }, sleep: { _ in }
    ))
    await desk.followMarket()
    desk.execute(.buy, quantity: Decimal(string: "0.1"))
    #expect(desk.mark == nil)
    #expect(store.submittedFill == nil)
    #expect(desk.orderError == TradingError.staleQuote.localizedDescription)
}

private actor ReconnectingFeed: MarketFeed {
    let candle: Candle
    var attempts = 0
    private var oldCallback: (@Sendable (Quote) async -> Void)?

    init(candle: Candle) { self.candle = candle }

    func history() async throws -> [Candle] { [candle] }

    func stream(onQuote: @escaping @Sendable (Quote) async -> Void) async throws {
        attempts += 1
        if attempts == 1 {
            oldCallback = onQuote
            await onQuote(tick(offset: 1))
            throw URLError(.networkConnectionLost)
        }
        await oldCallback?(tick(offset: 5))
        await onQuote(tick(offset: 3))
        throw MarketError.accessDenied
    }

    private func tick(offset: Int64) -> Quote {
        Quote(candle: candle, eventTime: candle.id + offset * 1_000, received: .now)
    }
}

private actor RateLimitedFeed: MarketFeed {
    var attempts = 0

    func history() async throws -> [Candle] { throw MarketError.accessDenied }

    func stream(onQuote: @escaping @Sendable (Quote) async -> Void) async throws {
        attempts += 1
        throw MarketError.rateLimited(.seconds(120))
    }
}

private actor RecordedDelays {
    private(set) var values: [Duration] = []
    func record(_ duration: Duration) { values.append(duration) }
}

@MainActor
@Test func alternateMarketStorePreservesIdentityAndRejectsOtherMarkets() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("eth.store")
    let pair = MarketPair(base: "ETH", quote: "USD")
    let initial = Wallet(pair: pair, baseBalance: 0, quoteBalance: 10_000)
    let marketWallet = Wallet(pair: pair, baseBalance: 1, quoteBalance: 8_000)
    let mark = PortfolioMark(price: 2_000, date: .now)
    let fill = Fill(id: UUID(), side: .buy, quantity: 1, price: 2_000, total: 2_000,
                    date: .now, quoteDate: mark.date, pair: pair)
    do {
        let store = try SwiftDataTradingStore(url: url, initialWallet: initial)
        try store.save(wallet: marketWallet, mark: mark, fill: fill)
        #expect(throws: StoreError.invalidRecord) {
            try store.save(wallet: Wallet(), mark: mark, fill: nil)
        }
    }
    let restored = try SwiftDataTradingStore(url: url, initialWallet: initial).load()
    #expect(restored.wallet == marketWallet)
    #expect(restored.fills == [fill])
    #expect(throws: StoreError.invalidRecord) {
        try SwiftDataTradingStore(url: url)
    }
}

@MainActor
@Test func cancelledMarketSessionReleasesDeskEvenWhenFeedRetainsCallback() async throws {
    let candle = try Candle(id: 1_680_000_000_000, open: 50_000, high: 50_000, low: 50_000, close: 50_000)
    let feed = RetainingFeed(candle: candle)
    var desk: TradingDesk? = try TradingDesk(store: FailingOrderStore(), feed: feed,
                                             timing: .init(now: { candle.date }))
    weak var releasedDesk = desk
    let session = Task { [desk] in await desk?.followMarket() }
    defer { session.cancel() }

    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while desk?.isLive != true, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(desk?.isLive == true)
    session.cancel()
    await session.value
    #expect(desk?.liveQuote == nil)

    desk = nil
    #expect(await feed.hasCallback)
    #expect(releasedDesk == nil)
}

private actor RetainingFeed: MarketFeed {
    let candle: Candle
    private var callback: (@Sendable (Quote) async -> Void)?
    var hasCallback: Bool { callback != nil }

    init(candle: Candle) { self.candle = candle }

    func history() async throws -> [Candle] { [candle] }

    func stream(onQuote: @escaping @Sendable (Quote) async -> Void) async throws {
        callback = onQuote
        await onQuote(Quote(candle: candle, eventTime: candle.id + 1, received: .now))
        try await Task.sleep(for: .seconds(60))
    }
}

@MainActor
@Test func futureCachedMarkDoesNotPreventFreshQuoteAfterClockCorrection() async throws {
    let candle = try Candle(id: 1_680_000_000_000, open: 50_000, high: 50_000, low: 50_000, close: 50_000)
    let store = FailingOrderStore()
    store.initialMark = PortfolioMark(price: 60_000, date: candle.date.addingTimeInterval(3_600))
    let desk = try TradingDesk(store: store, feed: SingleQuoteFeed(candle: candle),
                               timing: .init(now: { candle.date }))
    let session = Task { await desk.followMarket() }
    defer { session.cancel() }
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while !desk.isLive, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(desk.isLive)
    #expect(desk.mark?.price == candle.close)
    session.cancel()
    await session.value
}

@MainActor
@Test func invalidStoreValuesAreRejectedWithoutChangingWallet() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try SwiftDataTradingStore(url: directory.appendingPathComponent("wallet.store"))
    let mark = PortfolioMark(price: 50_000, date: .now)
    #expect(throws: StoreError.invalidRecord) {
        try store.save(wallet: Wallet(usd: -1), mark: mark, fill: nil)
    }
    #expect(throws: StoreError.invalidRecord) {
        try store.save(wallet: Wallet(), mark: PortfolioMark(price: 0, date: .now), fill: nil)
    }
    #expect(try store.load().wallet == Wallet())
    #expect(try store.load().fills.isEmpty)
}

@MainActor
@Test func invalidFutureHistoryCannotHideAValidLiveCandle() async throws {
    let candle = try Candle(id: 1_680_000_000_000, open: 50_000, high: 50_000, low: 50_000, close: 50_000)
    let future = try Candle(id: candle.id + 600_000, open: 60_000, high: 60_000, low: 60_000, close: 60_000)
    let desk = try TradingDesk(store: FailingOrderStore(), feed: InvalidHistoryFeed(live: candle, historyCandle: future),
                               timing: .init(now: { candle.date }, sleep: { _ in throw CancellationError() }))
    let session = Task { await desk.followMarket() }
    defer { session.cancel() }
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while (!desk.isLive || !desk.historyUnavailable), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(desk.isLive)
    #expect(desk.historyUnavailable)
    #expect(desk.candles == [candle])
    session.cancel()
    await session.value
}

private struct InvalidHistoryFeed: MarketFeed {
    let live: Candle
    let historyCandle: Candle
    func history() async throws -> [Candle] { [historyCandle] }
    func stream(onQuote: @escaping @Sendable (Quote) async -> Void) async throws {
        await onQuote(Quote(candle: live, eventTime: live.id + 1, received: .now))
        try await Task.sleep(for: .seconds(60))
    }
}
