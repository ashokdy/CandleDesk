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
    var quantity: Decimal
    var price: Decimal
    var total: Decimal
    var date: Date
    var quoteDate: Date

    init(_ fill: Fill, sequence: Int) {
        id = fill.id
        self.sequence = sequence
        side = fill.side.rawValue
        quantity = fill.quantity
        price = fill.price
        total = fill.total
        date = fill.date
        quoteDate = fill.quoteDate
    }

    func domainValue() throws -> Fill {
        guard let side = Side(rawValue: side) else { throw StoreError.invalidRecord }
        return Fill(id: id, side: side, quantity: quantity, price: price, total: total,
                    date: date, quoteDate: quoteDate)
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

    init(url: URL? = nil) throws {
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
            context.insert(account)
            try context.save()
        case 1:
            account = accounts[0]
        default:
            throw StoreError.invalidRecord
        }
    }

    func load() throws -> (wallet: Wallet, mark: PortfolioMark?, fills: [Fill]) {
        let rows = try context.fetch(FetchDescriptor<FillRecord>(sortBy: [SortDescriptor(\.sequence)]))
        let fills = try rows.map { try $0.domainValue() }
        sequence = rows.last?.sequence ?? 0

        let wallet = Wallet(usd: account.usd, btc: account.btc)
        guard !wallet.usd.isNaN, !wallet.btc.isNaN, wallet.usd >= 0, wallet.btc >= 0 else {
            throw StoreError.invalidRecord
        }

        let mark: PortfolioMark?
        switch (account.markPrice, account.markDate) {
        case let (price?, date?) where !price.isNaN && price > 0:
            mark = PortfolioMark(price: price, date: date)
        case (nil, nil) where wallet.btc == 0:
            mark = nil
        default:
            throw StoreError.invalidRecord
        }
        return (wallet, mark, fills)
    }

    func save(wallet: Wallet, mark: PortfolioMark, fill: Fill?) throws {
        account.usd = wallet.usd
        account.btc = wallet.btc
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
