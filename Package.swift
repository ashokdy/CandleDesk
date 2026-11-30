// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CandleDesk",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "TradingCore", targets: ["TradingCore"])],
    targets: [
        .target(name: "TradingCore"),
        .target(
            name: "DeskRuntime", dependencies: ["TradingCore"], path: "App",
            exclude: ["Assets.xcassets", "CandleChart.swift", "CandleDeskApp.swift", "DeskView.swift", "OrderTicket.swift"],
            sources: ["TradingDesk.swift", "TradingStore.swift"]
        ),
        .testTarget(name: "TradingCoreTests", dependencies: ["TradingCore"]),
        .testTarget(name: "DeskRuntimeTests", dependencies: ["DeskRuntime", "TradingCore"])
    ]
)
