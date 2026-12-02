import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum MarketError: Error, Equatable {
    case http(Int), accessDenied, rateLimited(Duration), invalidPayload, timeout, unsupportedFrame
}

public protocol MarketFeed: Sendable {
    func history() async throws -> [Candle]
    func stream(onQuote: @escaping @Sendable (Quote) async -> Void) async throws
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
        guard let response = response as? HTTPURLResponse else { throw MarketError.invalidPayload }
        if let error = Self.responseError(response, body: data) { throw error }
        return try Self.decodeHistory(data)
    }

    public func stream(onQuote: @escaping @Sendable (Quote) async -> Void) async throws {
        let socket = session.webSocketTask(with: URLRequest(url: Self.streamURL, timeoutInterval: 15))
        socket.maximumMessageSize = 65_536
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }

        try await withTaskCancellationHandler {
            let clock = ContinuousClock()
            var watchdog = QuoteWatchdog(startedAt: clock.now)
            while !Task.isCancelled {
                let message: URLSessionWebSocketTask.Message
                do {
                    message = try await receive(socket, deadline: watchdog.deadline, clock: clock)
                } catch {
                    if let response = socket.response as? HTTPURLResponse,
                       let rejection = Self.responseError(response) { throw rejection }
                    throw error
                }
                let data: Data
                switch message {
                case .string(let text): data = Data(text.utf8)
                case .data(let payload): data = payload
                @unknown default: throw MarketError.unsupportedFrame
                }
                let received = clock.now
                guard received < watchdog.deadline else { throw MarketError.timeout }
                guard let quote = try? Self.decodeQuote(data, received: received) else {
                    if Self.isAccessError(data) { throw MarketError.accessDenied }
                    continue
                }
                guard watchdog.accept(quote, wallTime: .now) else { continue }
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

    static func responseError(
        _ response: HTTPURLResponse, body: Data? = nil, now: Date = .now
    ) -> MarketError? {
        let status = response.statusCode
        if status == 418 || status == 429 {
            let header = response.value(forHTTPHeaderField: "Retry-After")
            return .rateLimited(retryDelay(header, now: now))
        }
        if [401, 403, 451].contains(status) || body.map(isAccessError) == true {
            return .accessDenied
        }
        return status == 101 || status == 200 ? nil : .http(status)
    }

    private static func retryDelay(_ header: String?, now: Date) -> Duration {
        guard let value = header?.trimmingCharacters(in: .whitespaces), !value.isEmpty else {
            return .seconds(60)
        }
        if let seconds = Int64(value), seconds >= 0 {
            return .seconds(min(31_536_000, max(1, seconds)))
        }
        let formatter = DateFormatter()
        formatter.locale = wireLocale
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: value) else { return .seconds(60) }
        return .seconds(min(31_536_000, max(1, date.timeIntervalSince(now))))
    }

    private static func isAccessError(_ data: Data) -> Bool {
        guard let code = try? JSONDecoder().decode(ErrorBody.self, from: data).code else { return false }
        return code == -2014 || code == -2015
    }

    private struct ErrorBody: Decodable {
        let code: Int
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
