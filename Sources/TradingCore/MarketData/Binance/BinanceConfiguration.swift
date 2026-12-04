import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct BinanceConfiguration: Sendable {
    public let pair: MarketPair
    public let symbol: String
    public let restURL: URL
    public let webSocketURL: URL
    // The chart contract currently uses one-minute bars.
    public let interval = "1m"

    public init(pair: MarketPair, symbol: String,
                restURL: URL = URL(string: "https://data-api.binance.vision")!,
                webSocketURL: URL = URL(string: "wss://data-stream.binance.vision")!) {
        self.pair = pair
        self.symbol = symbol.uppercased()
        self.restURL = restURL
        self.webSocketURL = webSocketURL
    }

    public static let bitcoin = Self(pair: .bitcoinUSD, symbol: "BTCUSDT")

    func streamRequest() throws -> URLRequest {
        guard var components = URLComponents(url: webSocketURL, resolvingAgainstBaseURL: false),
              components.scheme == "wss", components.host != nil else { throw MarketError.invalidPayload }
        components.path = "/ws/\(symbol.lowercased())@kline_\(interval)"
        guard let url = components.url else { throw MarketError.invalidPayload }
        return URLRequest(url: url, timeoutInterval: 15)
    }
}
