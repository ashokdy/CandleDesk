import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct KlineStream: WebSocketRequest {
    let configuration: BinanceConfiguration
    var idleTimeout: Duration { Quote.lifetime }
    func urlRequest() throws -> URLRequest { try configuration.streamRequest() }

    func validateHandshake(_ response: HTTPURLResponse) throws {
        if let error = BinanceFeed.responseError(response) { throw error }
    }

    func decode(_ data: Data, received: ContinuousClock.Instant) throws -> Quote? {
        if let quote = try? BinanceFeed.decodeQuote(data, received: received, configuration: configuration) {
            return quote
        }
        if BinanceFeed.isAccessError(data) { throw MarketError.accessDenied }
        return nil
    }
}

struct KlineEvent: Decodable {
    let e: String
    let E: Int64
    let s: String
    let k: Bar

    struct Bar: Decodable {
        let t: Int64
        let i: String
        let o: String
        let h: String
        let l: String
        let c: String
    }
}

struct QuoteWatchdog {
    private(set) var deadline: ContinuousClock.Instant
    private var lastEventTime: Int64 = 0

    init(startedAt: ContinuousClock.Instant) {
        deadline = startedAt.advanced(by: Quote.lifetime)
    }

    mutating func accept(_ quote: Quote, wallTime: Date) -> Bool {
        guard quote.received < deadline, quote.eventTime > lastEventTime,
              quote.hasRecentExchangeTime(at: wallTime) else { return false }
        lastEventTime = quote.eventTime
        deadline = quote.received.advanced(by: Quote.lifetime)
        return true
    }
}
