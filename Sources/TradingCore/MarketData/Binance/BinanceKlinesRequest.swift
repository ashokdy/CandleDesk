import Foundation

struct KlinesRequest: APIRequest {
    typealias Response = [HistoryRow]
    let configuration: BinanceConfiguration
    var path: String { "/api/v3/klines" }
    var queryItems: [URLQueryItem] {
        [
            .init(name: "symbol", value: configuration.symbol),
            .init(name: "interval", value: configuration.interval),
            .init(name: "limit", value: String(CandleBook.capacity))
        ]
    }
}

struct HistoryRow: Decodable, Sendable {
    let candle: Candle

    init(from decoder: Decoder) throws {
        var row = try decoder.unkeyedContainer()
        candle = try BinanceFeed.candle(
            id: row.decode(Int64.self), open: row.decode(String.self),
            high: row.decode(String.self), low: row.decode(String.self), close: row.decode(String.self)
        )
    }
}
