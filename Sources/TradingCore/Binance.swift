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
    private static let symbol = "BTCUSDT"
    private static let interval = "1m"
    private static let restURL = URL(string: "https://data-api.binance.vision/api/v3/klines?symbol=\(symbol)&interval=\(interval)&limit=\(CandleBook.capacity)")!
    private static let streamURL = URL(string: "wss://data-stream.binance.vision/ws/\(symbol.lowercased())@kline_\(interval)")!
    private static let wireLocale = Locale(identifier: "en_US_POSIX")
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func history() async throws -> [Candle] {
        let request = URLRequest(url: Self.restURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw MarketError.http(status) }
        return try Self.decodeHistory(data)
    }

    public func stream(onQuote: @Sendable (Quote) async -> Void) async throws {
        let socket = session.webSocketTask(with: URLRequest(url: Self.streamURL, timeoutInterval: 15))
        socket.maximumMessageSize = 65_536
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }

        try await withTaskCancellationHandler {
            let clock = ContinuousClock()
            var deadline = clock.now.advanced(by: Quote.lifetime)
            var lastEvent: Int64 = 0
            while !Task.isCancelled {
                let message = try await receive(socket, deadline: deadline, clock: clock)
                let data: Data
                switch message {
                case .string(let text): data = Data(text.utf8)
                case .data(let payload): data = payload
                @unknown default: throw MarketError.unsupportedFrame
                }
                let quote = try Self.decodeQuote(data, received: clock.now)
                guard quote.received < deadline else { throw MarketError.timeout }
                guard quote.eventTime > lastEvent else { continue }
                lastEvent = quote.eventTime
                deadline = quote.received.advanced(by: Quote.lifetime)
                await onQuote(quote)
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    private func receive(
        _ socket: URLSessionWebSocketTask, deadline: ContinuousClock.Instant, clock: ContinuousClock
    ) async throws -> URLSessionWebSocketTask.Message {
        try await withThrowingTaskGroup(of: URLSessionWebSocketTask.Message.self) { group in
            group.addTask { try await socket.receive() }
            group.addTask {
                try await clock.sleep(until: deadline)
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
        guard event.e == "kline", event.s == symbol, bar.i == interval, event.E >= bar.t else {
            throw MarketError.invalidPayload
        }
        let candle = try candle(id: bar.t, open: bar.o, high: bar.h, low: bar.l, close: bar.c)
        return Quote(candle: candle, eventTime: event.E, received: received)
    }

    private static func candle(id: Int64, open: String, high: String, low: String, close: String) throws -> Candle {
        return try Candle(id: id, open: wirePrice(open), high: wirePrice(high),
                          low: wirePrice(low), close: wirePrice(close))
    }

    private static func wirePrice(_ text: String) throws -> Decimal {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard text.utf8.count <= 33, (1...2).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let price = Decimal(string: text, locale: wireLocale) else { throw MarketError.invalidPayload }
        return price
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
