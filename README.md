# CandleDesk

CandleDesk is a native iOS, iPadOS and macOS paper-trading simulator for Bitcoin. It combines an interactive, one-minute candlestick chart with a local $10,000 USD practice wallet and an auditable trade history.

## Build and run

- Use Xcode 16 or later with an iOS/iPadOS 17+ simulator or device, or a Mac running macOS 14+. Open `CandleDesk.xcodeproj`, select the **CandleDesk** scheme and your destination, then run. On a physical device, select your signing team in Signing & Capabilities.
- Run `swift test` from the repository root on macOS 14 or later. The tests use fixtures and a temporary local database.
- A network connection to Binance’s public market-data hosts is required for live quotes. The project has zero third-party dependencies and needs no API keys.

## Walkthrough

1. Launch and confirm that the USD cash balance starts at $10,000 and Bitcoin at 0 BTC. Press and drag on the candlestick chart to inspect a minute.
2. When the market shows **Live**, open **Buy BTC**, enter `0.01`, and place the paper order. Check the receipt, the BTC and USD balances, and the ledger.
3. Open **Sell BTC** and sell the position. Compare both fills and their execution prices in **Trade history**. The dashboard previews the latest three fills at compact width and up to ten on regular-width iPad and macOS; **View all** opens the complete ledger.
4. Disconnect the device or simulator from the network. The last valuation stays visible and order entry locks when the feed disconnects or the quote expires. Restore connectivity to see the chart backfill and live orders unlock.
5. Force quit and relaunch. Balances and fills survive the restart. The last saved mark is available offline until a fresh market price arrives.

## Architecture

CandleDesk uses **modular MVVM** with protocol-based dependency injection. SwiftUI observes the main-actor view model; market data, persistence and pure trading calculations remain separate from presentation. The app has no third-party dependencies.

```mermaid
flowchart TD
    Views["SwiftUI views"] --> Desk["TradingDesk (@Observable, @MainActor)"]
    Desk --> Engine["TradingEngine / MarketRules"]
    Desk --> Book["CandleBook"]
    Desk --> Feed["MarketFeed protocol"]
    Desk --> Store["TradingStore protocol"]
    Feed --> Binance["BinanceFeed"]
    Binance --> HTTP["HTTPClient"]
    Binance --> WS["WebSocketClient"]
    Store --> DB["SwiftDataTradingStore"]
```

| Component | Responsibility |
| --- | --- |
| `TradingEngine` | Pure order execution. Validates the market, quote and size, computes both wallet changes with `Decimal`, and returns a fill without I/O. |
| `BinanceFeed` | Provider adapter using shared typed HTTP and WebSocket clients. Decodes wire payloads into candles and quotes behind the `MarketFeed` interface. |
| `CandleBook` | Merges 60 minutes of history with stream events by candle open time. REST backfill repairs closed candles. A streamed update for the open candle takes precedence over overlapping REST history. |
| `TradingDesk` | Main-actor state and orchestration. Owns quote freshness, order submission, scene lifecycle, and observable state for SwiftUI. |
| `SwiftDataTradingStore` | Local account and append-only ledger records. Commits the balances, mark, portfolio value, and fill in a single save. |
| SwiftUI and Swift Charts | Dashboard, candle inspection, order ticket, receipt, and ledger. |

### Extending the application

**REST endpoints.** Add a request conforming to [`APIRequest`](Sources/TradingCore/Networking/HTTPClient.swift), declare its response type, path, and endpoint-specific parameters. GET, empty headers and query items, and a ten-second timeout are defaults. The shared client builds the request, validates the response and decodes it.

```swift
struct StatusRequest: APIRequest {
    struct Response: Decodable, Sendable { let status: String }
    let path = "/status"
}

let status = try await client.send(StatusRequest())
```

**WebSocket streams.** Implement [`WebSocketRequest`](Sources/TradingCore/Networking/WebSocketClient.swift) with the URL and event decoder. Override the optional subscription message, timeout or handshake validator if required. The common client owns the connection, frame reception and cancellation. The provider decides whether a message is useful enough to keep the connection alive.

**Market data providers.** Implement `MarketFeed` using these transports, adapt responses into the domain's one-minute candles and timestamped quotes, and report the market pair. Inject the adapter in [`DeskRoot.makeDesk()`](App/CandleDeskApp.swift). Binance's configuration, REST endpoint and stream definitions are under [MarketData/Binance](Sources/TradingCore/MarketData/Binance).

**Trading markets.** The engine operates on a pair-scoped wallet with base and quote balances, uses configurable quantity precision, and rejects a quote for another pair. Each fill records its pair. For example, an ETH/USD practice market can use `BinanceConfiguration(pair: MarketPair(base: "ETH", quote: "USD"), symbol: "ETHUSDT")`, an ETH/USD initial wallet and a separate database URL. The default app still opens BTC/USD with $10,000 and 0 BTC. Shared multi-asset wallets, market switching, and FX conversion are future product features.

**Persistence compatibility.** The database retains the original balance columns for compatibility and adds optional asset identifiers to the account and fills. Legacy records map to BTC/USD. An existing database cannot be opened as another market. The upgrade was exercised against a database produced by the preceding app schema, with a saved BTC buy and its balances intact.

### What happens when a user places an order

`Order ticket → TradingDesk → TradingEngine → SwiftData → receipt and updated balances`

The desk reads one WebSocket quote inside the tap handler. Quote validation, calculation, and persistence run in the same synchronous main-actor operation, so a later callback cannot change the fill price mid-order. The UI publishes the fill after persistence succeeds. Failed writes roll back the database context, and a second tap on the same completed ticket cannot submit a duplicate fill.

### Market connectivity and valuation

- **Market data.** REST requests historical BTCUSDT candles. The WebSocket supplies both live candle changes and the last traded price reported in the current candle. The practice wallet and UI use USD denominations, with BTC/USDT prices treated as USD at an assumed 1:1 USDT/USD rate. No FX conversion or stablecoin depeg adjustment is performed. Portfolio equity is `USD cash + BTC × mark`.
- **Freshness.** Orders require a WebSocket quote received within the last 10 seconds, measured with a monotonic clock. REST candles and saved valuation marks can inform the display. Order eligibility ends when the socket disconnects, the quote expires, or the scene becomes inactive.
- **Recovery.** The receive watchdog closes a socket that stops producing new quotes, even if duplicate or invalid frames keep arriving. The desk reconnects with shared capped exponential backoff and jitter and refreshes historical candles in parallel. History retries independently while a working socket continues to deliver quotes.
- **Storage.** Each fill persists its exact quantity, price, total, time, and exchange event time. The ledger uses an insertion sequence so ordering is stable even when fill timestamps match. The last valuation is checkpointed every 10 seconds during live updates, on suspension, and on every successful fill. A force quit can leave the cached valuation one checkpoint behind. Fills and wallet changes are saved immediately.
- **Simulation.** Orders accept up to eight BTC decimal places. The order field uses a decimal keyboard on iOS/iPadOS and validates typed or pasted input on every platform using the current locale. USD calculations retain decimal precision internally and display two decimal places. Fills use the latest streamed price as a single-price, zero-fee model. Spread, slippage, partial fills, and an order book are outside the assessment scope.

## Design decisions and trade-offs

- **Financial precision:** `Decimal` is used for order quantities, balances and fills. Conversion to `Double` is limited to chart rendering.
- **Concurrency and lifecycle:** SwiftUI owns the market task. Structured child tasks handle history and WebSocket reception, socket cancellation closes the transport, and weak callback captures avoid retaining the desk. Session identifiers reject late callbacks from obsolete connections.
- **Memory and persistence:** Candle history is bounded to 60 minutes. The complete local trade ledger is loaded in memory for this small assessment; larger datasets would benefit from paginated storage queries. Synchronous main-actor saves keep fill publication and persistence ordered; a larger production application could move storage to a dedicated actor with an explicit transaction boundary.
- **Scope:** This is a local paper-trading simulator, not a real brokerage or exchange integration. Real order execution, multi-asset portfolios, fees and FX conversion are not implemented.

## Verification

The test suite covers exact-price execution, balance conservation, changing-price exits, localized BTC input, maximum buy size, insufficient balances, quote expiration, app suspension, candle reconciliation, strict Binance decoding, database restoration, a rejected order write, and release of the view model after a cancelled market session even when a feed retains its callback. The runtime tests compile the same orchestration and persistence sources used by the app.

Before release, run the walkthrough on a device on the intended network. Verify the live feed, a disconnect and recovery, and persistence across a relaunch. The dashboard adapts its chart height and switches to two columns at widths of 1,000 points or greater (except at accessibility text sizes). Verify the following platform-specific scenarios:

| Platform | Manual checks |
| --- | --- |
| iPhone | Small and large screens, portrait and landscape, decimal keyboard and keyboard Done, Cancel, invalid paste, Dynamic Type and VoiceOver, three-row preview and full ledger. |
| iPad | Portrait/landscape, narrow and wide multitasking windows, hardware keyboard Return, keyboard Done, pointer, chart selection, ten-row preview at regular width, sheet and receipt dismissal. |
| macOS | Minimum and expanded window sizes, keyboard navigation and Return, trackpad/mouse chart selection, scrollable order form and ledger, background/foreground reconnection. |
| All | Zero holdings and exhausted cash, Max with a changing quote, duplicate taps, network loss while entering an order, low-storage save errors, fresh and stale market data, and force-quit/relaunch. |

The app is designed for a single wallet window; enabling simultaneous independent wallet windows in future requires shared account state and centralized market-session ownership. Runtime memory usage and dirty memory require profiling with Instruments (Allocations, Leaks and VM Tracker); passing unit tests alone does not establish the absence of memory leaks.

For distribution, select the Apple signing team and archive the Release scheme.

[Binance public market-data endpoints](https://developers.binance.com/docs/binance-spot-api-docs/faqs/market_data_only) · [Binance Spot WebSocket streams](https://developers.binance.com/docs/binance-spot-api-docs/web-socket-streams)

### Failure behavior

| Situation | CandleDesk behavior |
| --- | --- |
| Network loss, DNS failure, server outage, or silent WebSocket | Pauses orders, keeps the last chart and valuation on screen, and retries with exponential backoff and jitter. |
| Binance rejects public access | Shows **Access restricted** and offers a manual retry. CandleDesk uses public data endpoints and has no API-key configuration. If only chart history is restricted, trading can continue against fresh streamed prices. |
| Binance returns HTTP 418 or 429 | Honors `Retry-After` and preserves the cooldown during foreground transitions. |
| Stale or future-dated REST history | Rejects the response and retries history independently without invalidating a fresh stream. |
| Duplicate, delayed, or future-dated quotes | Ignores the event. Trade eligibility requires a recent exchange timestamp, a matching current or just-closed candle, and a recent monotonic receipt time. The exchange time check allows up to five seconds of clock skew ahead of the device. |
| Callback from a closed connection | Ignores the callback, even if a new connection is already running. |

The shared Xcode scheme includes UI tests for buying BTC and restoring the wallet, dismissing numeric input without submitting an order, and adapting the history preview to iPhone, full-screen iPad and macOS. Debug-only fixtures supply deterministic quotes and trade history. Run them with **Product → Test** on an iOS simulator or macOS. GitHub Actions runs the Swift tests, builds the iOS and native macOS Release apps, and compiles the simulator and macOS UI test targets. The CI workflow does not execute UI tests; run them separately on the intended platform with the shared scheme.
