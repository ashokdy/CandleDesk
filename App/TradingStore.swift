import Foundation
import SwiftData
import TradingCore

struct PortfolioMark {
    let price: Decimal
    let date: Date
}

@MainActor
protocol TradingStore {
    func load() throws -> (wallet: Wallet, mark: PortfolioMark?, fills: [Fill])
    func save(wallet: Wallet, mark: PortfolioMark, fill: Fill?) throws
}

@Model
final class AccountRecord {
    // Legacy column names retain compatibility with the original BTC/USD database.
    var baseAsset: String?
    var quoteAsset: String?
    var usd: Decimal = 10_000
    var btc: Decimal = 0
    var markPrice: Decimal?
    var markDate: Date?
    var portfolioValue: Decimal = 10_000

    init() {}
}

@Model
final class FillRecord {
    @Attribute(.unique) var id: UUID
    var sequence: Int
    var side: String
    var baseAsset: String?
    var quoteAsset: String?
    var quantity: Decimal
    var price: Decimal
    var total: Decimal
    var date: Date
    var quoteDate: Date

    init(_ fill: Fill, sequence: Int) {
        id = fill.id
        self.sequence = sequence
        side = fill.side.rawValue
        baseAsset = fill.pair.base
        quoteAsset = fill.pair.quote
        quantity = fill.quantity
        price = fill.price
        total = fill.total
        date = fill.date
        quoteDate = fill.quoteDate
    }

    func domainValue() throws -> Fill {
        guard let side = Side(rawValue: side),
              [quantity, price, total].allSatisfy({ !$0.isNaN && $0 > 0 }),
              quantity * price == total,
              date.timeIntervalSinceReferenceDate.isFinite,
              quoteDate.timeIntervalSinceReferenceDate.isFinite else { throw StoreError.invalidRecord }
        return Fill(id: id, side: side, quantity: quantity, price: price, total: total,
                    date: date, quoteDate: quoteDate, pair: try storedPair(baseAsset, quoteAsset))
    }
}

private func storedPair(_ base: String?, _ quote: String?) throws -> MarketPair {
    switch (base, quote) {
    case (nil, nil): .bitcoinUSD
    case let (base?, quote?) where !base.isEmpty && !quote.isEmpty && base != quote:
        MarketPair(base: base, quote: quote)
    default: throw StoreError.invalidRecord
    }
}

enum StoreError: Error {
    case invalidRecord
}

@MainActor
final class SwiftDataTradingStore: TradingStore {
    private let context: ModelContext
    private let account: AccountRecord
    private var sequence: Int = 0
    private let pair: MarketPair

    init(url: URL? = nil, initialWallet: Wallet = Wallet()) throws {
        pair = initialWallet.pair
        guard pair.isValid, pair == .bitcoinUSD || url != nil,
              !initialWallet.baseBalance.isNaN, !initialWallet.quoteBalance.isNaN,
              initialWallet.baseBalance == 0, initialWallet.quoteBalance >= 0 else { throw StoreError.invalidRecord }
        let schema = Schema([AccountRecord.self, FillRecord.self])
        let configuration = if let url {
            ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)
        } else {
            ModelConfiguration(schema: schema, cloudKitDatabase: .none)
        }
        let container = try ModelContainer(for: schema, configurations: [configuration])
        context = ModelContext(container)
        context.autosaveEnabled = false
        let accounts = try context.fetch(FetchDescriptor<AccountRecord>())
        switch accounts.count {
        case 0:
            account = AccountRecord()
            account.baseAsset = pair.base
            account.quoteAsset = pair.quote
            account.btc = initialWallet.baseBalance
            account.usd = initialWallet.quoteBalance
            account.portfolioValue = initialWallet.quoteBalance
            context.insert(account)
            try context.save()
        case 1:
            account = accounts[0]
            guard try storedPair(account.baseAsset, account.quoteAsset) == pair else { throw StoreError.invalidRecord }
        default:
            throw StoreError.invalidRecord
        }
    }

    func load() throws -> (wallet: Wallet, mark: PortfolioMark?, fills: [Fill]) {
        let rows = try context.fetch(FetchDescriptor<FillRecord>(sortBy: [SortDescriptor(\.sequence)]))
        let fills = try rows.map { try $0.domainValue() }
        sequence = rows.last?.sequence ?? 0

        guard fills.allSatisfy({ $0.pair == pair }) else { throw StoreError.invalidRecord }
        let wallet = Wallet(pair: pair, baseBalance: account.btc, quoteBalance: account.usd)
        guard !wallet.quoteBalance.isNaN, !wallet.baseBalance.isNaN, wallet.quoteBalance >= 0, wallet.baseBalance >= 0 else {
            throw StoreError.invalidRecord
        }

        let mark: PortfolioMark?
        switch (account.markPrice, account.markDate) {
        case let (price?, date?) where !price.isNaN && price > 0 && date.timeIntervalSinceReferenceDate.isFinite:
            mark = PortfolioMark(price: price, date: date)
        case (nil, nil) where wallet.baseBalance == 0:
            mark = nil
        default:
            throw StoreError.invalidRecord
        }
        return (wallet, mark, fills)
    }

    func save(wallet: Wallet, mark: PortfolioMark, fill: Fill?) throws {
        guard wallet.pair == pair, fill.map({ $0.pair == pair }) ?? true,
              !wallet.baseBalance.isNaN, !wallet.quoteBalance.isNaN,
              wallet.baseBalance >= 0, wallet.quoteBalance >= 0,
              !mark.price.isNaN, mark.price > 0, mark.date.timeIntervalSinceReferenceDate.isFinite,
              !wallet.value(at: mark.price).isNaN else { throw StoreError.invalidRecord }
        if let fill {
            guard [fill.quantity, fill.price, fill.total].allSatisfy({ !$0.isNaN && $0 > 0 }),
                  fill.quantity * fill.price == fill.total,
                  fill.date.timeIntervalSinceReferenceDate.isFinite,
                  fill.quoteDate.timeIntervalSinceReferenceDate.isFinite,
                  sequence < Int.max else { throw StoreError.invalidRecord }
        }
        account.baseAsset = pair.base
        account.quoteAsset = pair.quote
        account.usd = wallet.quoteBalance
        account.btc = wallet.baseBalance
        account.markPrice = mark.price
        account.markDate = mark.date
        account.portfolioValue = wallet.value(at: mark.price)
        if let fill { context.insert(FillRecord(fill, sequence: sequence + 1)) }

        do {
            try context.save()
            if fill != nil { sequence += 1 }
        } catch {
            context.rollback()
            throw error
        }
    }
}
