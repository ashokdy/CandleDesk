import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct BinanceFeed: MarketFeed {
    public let displayName = "Binance"
    public let pair: MarketPair
    private let configuration: BinanceConfiguration
    private let http: HTTPClient
    private let socket: WebSocketClient
    private static let wireLocale = Locale(identifier: "en_US_POSIX")

    public init(session: URLSession = .shared, configuration: BinanceConfiguration = .bitcoin) {
        self.configuration = configuration
        pair = configuration.pair
        http = HTTPClient(baseURL: configuration.restURL, session: session) { response, data in
            if let error = Self.responseError(response, body: data) { throw error }
        }
        socket = WebSocketClient(session: session)
    }

    public func history() async throws -> [Candle] {
        try await http.send(KlinesRequest(configuration: configuration)).map(\.candle)
    }

    public func stream(onQuote: @escaping @Sendable (Quote) async -> Void) async throws {
        var watchdog = QuoteWatchdog(startedAt: .now)
        try await socket.stream(KlineStream(configuration: configuration)) { quote in
            guard watchdog.accept(quote, wallTime: .now) else { return false }
            await onQuote(quote)
            return true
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

    static func isAccessError(_ data: Data) -> Bool {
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

    static func decodeQuote(_ data: Data, received: ContinuousClock.Instant, configuration: BinanceConfiguration = .bitcoin) throws -> Quote {
        let event = try JSONDecoder().decode(KlineEvent.self, from: data)
        let bar = event.k
        guard event.e == "kline", event.s == configuration.symbol, bar.i == configuration.interval, event.E >= bar.t else {
            throw MarketError.invalidPayload
        }
        let candle = try candle(id: bar.t, open: bar.o, high: bar.h, low: bar.l, close: bar.c)
        return Quote(candle: candle, eventTime: event.E, received: received, pair: configuration.pair)
    }

    static func candle(id: Int64, open: String, high: String, low: String, close: String) throws -> Candle {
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

}
