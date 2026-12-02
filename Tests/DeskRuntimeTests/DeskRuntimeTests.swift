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
    let desk = try TradingDesk(store: store, feed: SingleQuoteFeed(candle: candle))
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

    func stream(onQuote: @Sendable (Quote) async -> Void) async throws {
        await onQuote(Quote(candle: candle, eventTime: candle.id + 1, received: .now))
        try await Task.sleep(for: .seconds(60))
    }
}

@MainActor
private final class FailingOrderStore: TradingStore {
    enum WriteError: Error { case rejected }
    var rejectOrder = true
    private(set) var submittedFill: Fill?

    func load() throws -> (wallet: Wallet, mark: PortfolioMark?, fills: [Fill]) {
        (Wallet(), nil, [])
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
    let desk = try TradingDesk(store: store, feed: SingleQuoteFeed(candle: candle))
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
