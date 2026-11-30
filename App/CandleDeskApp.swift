import SwiftUI

@main
struct CandleDeskApp: App {
    var body: some Scene {
        WindowGroup { DeskRoot() }
    }
}

private struct DeskRoot: View {
    @State private var desk: TradingDesk?
    @State private var failed = false

    var body: some View {
        Group {
            if let desk {
                DeskView(desk: desk)
            } else if failed {
                ContentUnavailableView {
                    Label("Wallet unavailable", systemImage: "externaldrive.badge.exclamationmark")
                } description: {
                    Text("CandleDesk couldn’t open your local wallet.")
                } actions: {
                    Button("Try again", action: openWallet).buttonStyle(.borderedProminent)
                }
            } else {
                ProgressView("Opening wallet")
            }
        }
        .preferredColorScheme(.dark)
        .task { if desk == nil { openWallet() } }
    }

    private func openWallet() {
        do {
            desk = try TradingDesk(store: SwiftDataTradingStore())
            failed = false
        } catch {
            failed = true
        }
    }
}
