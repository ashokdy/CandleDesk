import Charts
import SwiftUI
import TradingCore

struct CandleChart: View {
    let candles: [Candle]
    let pair: MarketPair
    let height: CGFloat
    @State private var selection: Date?

    private var selected: Candle? {
        guard let selection else { return nil }
        let nearest = candles.min {
            abs($0.date.timeIntervalSince(selection)) < abs($1.date.timeIntervalSince(selection))
        }
        return nearest.flatMap { abs($0.date.timeIntervalSince(selection)) <= Candle.interval / 2 ? $0 : nil }
    }

    private var priceDomain: ClosedRange<Double> {
        let low = candles.lazy.map { number($0.low) }.min() ?? 0
        let high = candles.lazy.map { number($0.high) }.max() ?? 1
        let padding = max((high - low) * 0.08, 0.01)
        return (low - padding)...(high + padding)
    }

    private var timeDomain: ClosedRange<Date> {
        let last = candles.last?.date ?? .now
        let halfInterval = Candle.interval / 2
        let start = last.addingTimeInterval(halfInterval - Candle.interval * Double(CandleBook.capacity))
        return start...last.addingTimeInterval(halfInterval)
    }

    var body: some View {
        let domain = priceDomain
        let minimumBody = (domain.upperBound - domain.lowerBound) / 120
        return VStack(alignment: .leading, spacing: 6) {
            Chart {
                ForEach(candles) { candle in
                    let color = candle.close >= candle.open ? DeskStyle.mint : DeskStyle.coral
                    let bottom = number(min(candle.open, candle.close))
                    let top = number(max(candle.open, candle.close))

                    RuleMark(x: .value("Minute", candle.date),
                             yStart: .value("Low", number(candle.low)),
                             yEnd: .value("High", number(candle.high)))
                        .lineStyle(StrokeStyle(lineWidth: 1))
                        .foregroundStyle(color)

                    BarMark(x: .value("Minute", candle.date),
                            yStart: .value("Body low", bottom),
                            yEnd: .value("Body high", max(top, bottom + minimumBody)),
                            width: .fixed(height > DeskStyle.compactChartHeight ? 5 : 3))
                        .foregroundStyle(color)
                }
                if let selected {
                    RuleMark(x: .value("Selected minute", selected.date))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            .chartXScale(domain: timeDomain)
            .chartYScale(domain: domain)
            .chartXSelection(value: $selection)
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                    AxisValueLabel(format: .dateTime.hour().minute())
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) { _ in
                    AxisGridLine().foregroundStyle(.white.opacity(0.10))
                    AxisValueLabel(format: FloatingPointFormatStyle<Double>.Currency(code: pair.quote).precision(.fractionLength(0...(pair.quote == "USD" ? 2 : 8))))
                }
            }
            .accessibilityLabel("\(pair.base) candlestick chart")
            .frame(height: height)
            if let selected {
                VStack(alignment: .leading, spacing: 3) {
                    Text(selected.date.formatted(date: .omitted, time: .shortened))
                    Text("Open \(selected.open.priceText(pair.quote)) · Close \(selected.close.priceText(pair.quote))")
                    Text("High \(selected.high.priceText(pair.quote)) · Low \(selected.low.priceText(pair.quote))")
                }
                .font(.caption2.monospaced()).foregroundStyle(.secondary)
            }
        }
    }

    private func number(_ value: Decimal) -> Double { NSDecimalNumber(decimal: value).doubleValue }
}
