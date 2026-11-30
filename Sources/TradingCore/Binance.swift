import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum MarketError: Error, Equatable {
    case http(Int), invalidPayload, timeout, unsupportedFrame
}

public protocol MarketFeed: Sendable {
    func history() async throws -> [Candle]
    func stream(onQuote: @Sendable (Quote) async -> Void) async throws
}

public struct BinanceFeed: MarketFeed {
    public init() {}

    public func history() async throws -> [Candle] {
        let url = URL(string: "https://data-api.binance.vision/api/v3/klines?symbol=BTCUSDT&interval=1m&limit=60")!
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 10))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw MarketError.http(status) }
        return try Self.decodeHistory(data)
    }

    public func stream(onQuote: @Sendable (Quote) async -> Void) async throws {
        let url = URL(string: "wss://data-stream.binance.vision/ws/btcusdt@kline_1m")!
        let socket = URLSession.shared.webSocketTask(with: URLRequest(url: url, timeoutInterval: 15))
        socket.maximumMessageSize = 65_536
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }

        try await withTaskCancellationHandler {
            var lastEvent: Int64 = 0
            while !Task.isCancelled {
                let message = try await receive(socket)
                let data: Data
                switch message {
                case .string(let text): data = Data(text.utf8)
                case .data(let payload): data = payload
                @unknown default: throw MarketError.unsupportedFrame
                }
                let quote = try Self.decodeQuote(data, received: .now)
                guard quote.eventTime > lastEvent else { continue }
                lastEvent = quote.eventTime
                await onQuote(quote)
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    private func receive(_ socket: URLSessionWebSocketTask) async throws -> URLSessionWebSocketTask.Message {
        try await withThrowingTaskGroup(of: URLSessionWebSocketTask.Message.self) { group in
            group.addTask { try await socket.receive() }
            group.addTask {
                try await Task.sleep(for: Quote.lifetime)
                socket.cancel(with: .goingAway, reason: nil)
                throw MarketError.timeout
            }
            defer { group.cancelAll() }
            guard let message = try await group.next() else { throw MarketError.timeout }
            return message
        }
    }

    static func decodeHistory(_ data: Data) throws -> [Candle] {
        let rows = try JSONDecoder().decode([HistoryRow].self, from: data)
        return rows.map(\.candle)
    }

    static func decodeQuote(_ data: Data, received: ContinuousClock.Instant) throws -> Quote {
        let event = try JSONDecoder().decode(KlineEvent.self, from: data)
        let bar = event.k
        guard event.e == "kline", event.s == "BTCUSDT", bar.i == "1m", event.E >= bar.t else {
            throw MarketError.invalidPayload
        }
        let candle = try candle(id: bar.t, open: bar.o, high: bar.h, low: bar.l, close: bar.c)
        return Quote(candle: candle, eventTime: event.E, received: received)
    }

    private static func candle(id: Int64, open: String, high: String, low: String, close: String) throws -> Candle {
        let locale = Locale(identifier: "en_US_POSIX")
        guard let open = Decimal(string: open, locale: locale),
              let high = Decimal(string: high, locale: locale),
              let low = Decimal(string: low, locale: locale),
              let close = Decimal(string: close, locale: locale) else { throw MarketError.invalidPayload }
        return try Candle(id: id, open: open, high: high, low: low, close: close)
    }

    private struct HistoryRow: Decodable {
        let candle: Candle

        init(from decoder: Decoder) throws {
            var row = try decoder.unkeyedContainer()
            candle = try BinanceFeed.candle(
                id: row.decode(Int64.self), open: row.decode(String.self),
                high: row.decode(String.self), low: row.decode(String.self), close: row.decode(String.self)
            )
        }
    }

    private struct KlineEvent: Decodable {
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
}
