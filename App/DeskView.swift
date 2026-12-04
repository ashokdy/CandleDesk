import SwiftUI
import TradingCore

enum DeskStyle {
    static let background = Color(red: 0.045, green: 0.069, blue: 0.096)
    static let panel = Color(red: 0.084, green: 0.117, blue: 0.151)
    static let mint = Color(red: 0.40, green: 0.95, blue: 0.76)
    static let coral = Color(red: 1.0, green: 0.53, blue: 0.51)
    static let contentMaxWidth: CGFloat = 650
    static let expandedContentMaxWidth: CGFloat = 1200
    static let compactChartHeight: CGFloat = 190
    static let wideChartHeight: CGFloat = 270
    static let panelCornerRadius: CGFloat = 20
}

extension MarketPair {
    var baseDisplayName: String { base == "BTC" ? "Bitcoin" : base }
}

extension Decimal {
    func priceText(_ currency: String) -> String {
        if currency == "USD" { return formatted(.currency(code: currency).locale(Locale(identifier: "en_US"))) }
        return "\(formatted(.number.precision(.fractionLength(0...8)))) \(currency)"
    }
    func quantityText(scale: Int = 18) -> String { formatted(.number.precision(.fractionLength(0...scale))) }
}

struct DeskView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    let desk: TradingDesk
    @State private var retryID = UUID()
    @State private var presentation: Presentation?
    @State private var receiptFill: Fill?
    @State private var layout: DashboardLayout = .compact

    private enum DashboardLayout: Equatable, Sendable {
        case compact, wide, expanded
    }

    private enum Presentation: Identifiable {
        case order(Side)
        case ledger

        var id: String {
            switch self {
            case .order(let side): side.rawValue
            case .ledger: "ledger"
            }
        }
    }

    private var showingReceipt: Binding<Bool> {
        Binding(get: { receiptFill != nil }, set: { if !$0 { receiptFill = nil } })
    }

    private var chartHeight: CGFloat {
        layout == .compact ? DeskStyle.compactChartHeight : DeskStyle.wideChartHeight
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if layout == .expanded && !dynamicTypeSize.isAccessibilitySize {
                    HStack(alignment: .top, spacing: 18) {
                        overview.frame(maxWidth: DeskStyle.contentMaxWidth)
                        activity.frame(maxWidth: .infinity)
                    }
                } else {
                    overview
                    activity
                }
            }
            .padding(20)
            .frame(maxWidth: layout == .expanded && !dynamicTypeSize.isAccessibilitySize
                   ? DeskStyle.expandedContentMaxWidth : DeskStyle.contentMaxWidth)
            .frame(maxWidth: .infinity)
        }
        .onGeometryChange(for: DashboardLayout.self) { geometry in
            let width = geometry.size.width
            return width >= 1_000 ? .expanded : (width >= 600 ? .wide : .compact)
        } action: { layout = $0 }
        .background(DeskStyle.background.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) { orderActions }
        .sheet(item: $presentation, onDismiss: {
            if let fill = desk.latestFill {
                receiptFill = fill
                desk.prepareOrder()
            }
        }) { sheet in
            switch sheet {
            case .order(let side):
                OrderTicket(side: side, desk: desk)
            case .ledger:
                ledger
            }
        }
        .alert("Paper order filled", isPresented: showingReceipt, presenting: receiptFill) { _ in
            Button("Done", role: .cancel) {}
        } message: { fill in
            Text("\(fill.side == .buy ? "Bought" : "Sold") \(fill.quantity.quantityText()) \(fill.pair.base) at \(fill.price.priceText(fill.pair.quote)) per \(fill.pair.base).")
        }
        .onChange(of: scenePhase) { _, phase in if phase != .active { desk.suspend() } }
        .task(id: MarketTask(phase: scenePhase, retryID: retryID)) {
            if scenePhase == .active { await desk.followMarket() }
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 18) {
            portfolio
            market
            if desk.storageWarning {
                Label("Local storage is unavailable. The latest valuation may not be saved.",
                      systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack { brand; Spacer(minLength: 8); modeBadge }
            VStack(alignment: .leading, spacing: 8) { brand; modeBadge }
        }
        .accessibilityElement(children: .combine)
    }

    private var brand: some View {
        HStack(spacing: 8) {
            Image(systemName: "chart.bar.xaxis")
                .font(.title2.weight(.semibold))
                .foregroundStyle(DeskStyle.mint)
                .accessibilityHidden(true)
            Text("CandleDesk").font(.title2.bold())
        }
    }

    private var modeBadge: some View {
        Text("PAPER TRADING")
            .font(.caption2.monospaced().weight(.semibold))
            .foregroundStyle(DeskStyle.mint)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(DeskStyle.mint.opacity(0.10), in: Capsule())
    }

    private var portfolio: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Portfolio value").font(.subheadline).foregroundStyle(.secondary)
                Text(desk.equity.priceText(desk.wallet.pair.quote))
                    .font(.system(.largeTitle, design: .monospaced, weight: .semibold))
                    .monospacedDigit()
                    .minimumScaleFactor(0.65)
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    if !desk.isLive, let mark = desk.mark {
                        Text("Last marked \(mark.date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 24) {
                    cashBalance
                    Spacer(minLength: 0)
                    bitcoinBalance
                }
                VStack(alignment: .leading, spacing: 12) {
                    cashBalance
                    bitcoinBalance
                }
            }
        }
        .padding(18)
        .background(DeskStyle.panel, in: RoundedRectangle(cornerRadius: DeskStyle.panelCornerRadius))
    }

    private var cashBalance: some View { balance("\(desk.wallet.pair.quote) cash", desk.wallet.quoteBalance.priceText(desk.wallet.pair.quote)) }
    private var bitcoinBalance: some View {
        balance(desk.wallet.pair.baseDisplayName, "\(desk.wallet.baseBalance.quantityText(scale: desk.rules.quantityScale)) \(desk.wallet.pair.base)")
            .accessibilityIdentifier("wallet.bitcoin")
    }

    private func balance(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.subheadline.monospaced().weight(.semibold))
        }
        .accessibilityElement(children: .combine)
    }

    private var market: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(desk.wallet.pair.base) / \(desk.wallet.pair.quote)").font(.headline)
                    Text((desk.mark?.price ?? desk.candles.last?.close)?.priceText(desk.wallet.pair.quote) ?? "—")
                        .font(.title2.monospaced().weight(.medium))
                }
                Spacer(minLength: 8)
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let live = desk.isLive
                    let status = !live && desk.connection == .live ? .reconnecting : desk.connection
                    Label(status.title,
                          systemImage: live ? "circle.fill" : "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(live ? DeskStyle.mint : .secondary)
                }
            }
            if let message = desk.connection.message(provider: desk.providerName) {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
            if desk.connection == .accessDenied || desk.historyIssue == .accessDenied {
                Button("Retry market data") { retryID = UUID() }
                    .font(.subheadline)
            }
            if desk.candles.isEmpty {
                VStack(spacing: 10) {
                    if !desk.historyUnavailable && desk.connection != .accessDenied { ProgressView() }
                    Text(desk.historyUnavailable || desk.connection == .accessDenied
                         ? historyStatus : "Loading market history…")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: chartHeight)
            } else {
                CandleChart(candles: desk.candles, pair: desk.wallet.pair, height: chartHeight)
                if desk.historyUnavailable {
                    Text(historyStatus)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("1 min candles · \(desk.providerName)")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
        .background(DeskStyle.panel, in: RoundedRectangle(cornerRadius: DeskStyle.panelCornerRadius))
    }

    private var historyStatus: String {
        switch desk.historyIssue {
        case .accessDenied: "\(desk.providerName) refused access to chart history."
        case nil where desk.connection == .accessDenied: "Chart history is unavailable."
        case .rateLimited: "Chart history is waiting for the request cooldown."
        default: "Chart history is incomplete. Retrying…"
        }
    }

    private struct MarketTask: Equatable {
        let phase: ScenePhase
        let retryID: UUID
    }

    private var historyPreviewLimit: Int {
        #if os(macOS)
        return 10
        #else
        return horizontalSizeClass == .regular ? 10 : 3
        #endif
    }

    private var activity: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Trade history").font(.headline)
                Spacer()
                if desk.fills.count > historyPreviewLimit {
                    Button("View all") { presentation = .ledger }
                        .foregroundStyle(DeskStyle.mint)
                        .accessibilityIdentifier("history.viewAll")
                }
            }
            if desk.fills.isEmpty {
                Text("Your filled paper orders will appear here.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(Array(desk.fills.suffix(historyPreviewLimit).reversed())) { fill in
                FillRow(fill: fill)
                    .padding(.vertical, 4)
                    .accessibilityIdentifier("history.preview.\(fill.id.uuidString)")
            }
        }
        .padding(16)
        .background(DeskStyle.panel, in: RoundedRectangle(cornerRadius: DeskStyle.panelCornerRadius))
    }

    private var ledger: some View {
        detailSheet("Trade history") {
            List(desk.fills.reversed()) { fill in
                FillRow(fill: fill).accessibilityIdentifier("history.ledger.\(fill.id.uuidString)")
            }
        }
    }

    private func detailSheet<Content: View>(
        _ title: LocalizedStringKey, @ViewBuilder content: () -> Content
    ) -> some View {
        NavigationStack {
            content()
                #if os(macOS)
                .frame(minWidth: 420, minHeight: 360)
                #endif
                .navigationTitle(title)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { presentation = nil }
                    }
                }
        }
    }

    private var orderActions: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let live = desk.isLive
            VStack(spacing: 8) {
                if !live {
                    Text("Orders unlock when a live price arrives.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack(spacing: 12) {
                    ForEach(Side.allCases, id: \.self) { side in
                        Button {
                            desk.prepareOrder()
                            presentation = .order(side)
                        } label: {
                            Text("\(side == .buy ? "Buy" : "Sell") \(desk.wallet.pair.base)")
                                .font(.headline)
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(side == .buy ? DeskStyle.mint : DeskStyle.coral)
                        .foregroundStyle(.black)
                        .disabled(!live)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .frame(maxWidth: DeskStyle.contentMaxWidth)
            .frame(maxWidth: .infinity)
            .background(.regularMaterial)
        }
    }
}

private struct FillRow: View {
    let fill: Fill

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label(fill.side == .buy ? "Buy" : "Sell",
                      systemImage: fill.side == .buy ? "arrow.down.left" : "arrow.up.right")
                    .foregroundStyle(fill.side == .buy ? DeskStyle.mint : DeskStyle.coral)
                Spacer()
                Text("\(fill.quantity.quantityText()) \(fill.pair.base)").monospacedDigit()
            }
            Text("\(fill.total.priceText(fill.pair.quote)) · \(fill.price.priceText(fill.pair.quote)) / \(fill.pair.base)")
                .font(.caption.monospaced())
            Text(fill.date.formatted(date: .abbreviated, time: .shortened))
                .font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}
