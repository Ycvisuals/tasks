import AppKit
import SwiftUI

private struct TickerQuote: Identifiable {
    let id: String
    let amount: String
    let change: Double?
    let help: String

    init(_ pair: String, quote: MarketQuotes.Quote?, currency: String, decimals: Int, representative: Bool) {
        id = pair
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = decimals
        formatter.maximumFractionDigits = decimals
        let date = quote.flatMap {
            let withFraction = ISO8601DateFormatter()
            withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return withFraction.date(from: $0.asOf) ?? ISO8601DateFormatter().date(from: $0.asOf)
        }
        let displayValue = quote.flatMap { $0.value.isFinite ? formatter.string(from: NSNumber(value: $0.value)) : nil }
        let stale = date.map { Date().timeIntervalSince($0) > (representative ? 432_000 : 5_400) } ?? false
        amount = displayValue.map { currency + $0 + (stale ? "*" : "") } ?? "—"
        change = quote.flatMap { quote in
            guard displayValue != nil, let value = quote.changePercent, value.isFinite else { return nil }
            return value
        }
        let publisher = representative ? "בנק ישראל · שער יציג" : "Coinbase · מחיר ספוט"
        let comparison = representative ? " · שינוי יומי לפי בנק ישראל" : " · שינוי לעומת הדגימה הקודמת"
        help = publisher + (date.map { " · " + dateText($0) } ?? " · אין נתון מאומת")
             + (change == nil ? "" : comparison) + (stale ? " · הנתון האחרון שנקלט" : "")
    }
}

struct MarketTicker<TrailingControl: View>: View {
    let quotes: MarketQuotes?
    @ViewBuilder let trailingControl: () -> TrailingControl
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.boardTextSize) private var textSize
    @State private var hovered = false
    @State private var onScreen = true
    @State private var cycleWidth: CGFloat = 0
    @State private var viewportWidth: CGFloat = 0
    @State private var elapsed: TimeInterval = 0
    @State private var segmentStarted: Date?

    private var running: Bool {
        !reduceMotion && !hovered && onScreen && cycleWidth > viewportWidth && viewportWidth > 0
    }

    var body: some View {
        let entries = [
            TickerQuote("USD/ILS", quote: quotes?.usdIls, currency: "₪", decimals: 2, representative: true),
            TickerQuote("BTC/USD", quote: quotes?.btcUsd, currency: "$", decimals: 0, representative: false),
            TickerQuote("EUR/ILS", quote: quotes?.eurIls, currency: "₪", decimals: 2, representative: true),
            TickerQuote("ETH/USD", quote: quotes?.ethUsd, currency: "$", decimals: 2, representative: false),
            TickerQuote("GBP/ILS", quote: quotes?.gbpIls, currency: "₪", decimals: 2, representative: true),
            TickerQuote("CHF/ILS", quote: quotes?.chfIls, currency: "₪", decimals: 2, representative: true),
        ]
        HStack(spacing: 5) {
            GeometryReader { viewport in
                Group {
                    if reduceMotion {
                        ScrollView(.horizontal) { line(entries) }.scrollIndicators(.hidden)
                    } else {
                        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !running)) { tick in
                            HStack(spacing: 0) {
                                line(entries).onGeometryChange(for: CGFloat.self) { $0.size.width } action: { cycleWidth = $0 }
                                if cycleWidth > viewport.size.width {
                                    line(entries).accessibilityHidden(true)
                                }
                            }.fixedSize(horizontal: true, vertical: false)
                                .offset(x: -offset(at: tick.date))
                                .frame(width: viewport.size.width, height: viewport.size.height, alignment: .leading)
                        }
                    }
                }.onChange(of: viewport.size.width, initial: true) { _, width in viewportWidth = width }
                    .clipped()
            }
            trailingControl()
        }.frame(height: max(31, ceil(BoardText.caption * textSize.scale) + 14))
            .padding(.horizontal, 8)
            .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 7))
            .environment(\.layoutDirection, .leftToRight)
            .onHover { hovered = $0 }
            .onChange(of: running, initial: true) { _, shouldRun in
                let now = Date()
                if shouldRun { segmentStarted = now }
                else if let start = segmentStarted {
                    elapsed += max(0, now.timeIntervalSince(start))
                    segmentStarted = nil
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { note in
                guard let window = note.object as? NSWindow, (NSApp.delegate as? AppDelegate)?.window === window else { return }
                onScreen = window.occlusionState.contains(.visible)
            }
    }

    private func offset(at now: Date) -> CGFloat {
        guard cycleWidth > viewportWidth, cycleWidth > 0 else { return 0 }
        let seconds = elapsed + (segmentStarted.map { max(0, now.timeIntervalSince($0)) } ?? 0)
        return (CGFloat(seconds) * 29).truncatingRemainder(dividingBy: cycleWidth)
    }

    private func line(_ entries: [TickerQuote]) -> some View {
        HStack(spacing: 9) {
            ForEach(entries) { entry in
                HStack(spacing: 4) {
                    Text(entry.id).boardFont(10, weight: .semibold).foregroundStyle(.secondary)
                    Text(entry.amount).boardFont(BoardText.caption, weight: .semibold)
                        .monospacedDigit().foregroundStyle(.primary)
                    if let change = entry.change {
                        Text(String(format: "%+.2f%%", change)).boardFont(10, weight: .medium)
                            .monospacedDigit().foregroundStyle(change < 0 ? Color(nsColor: .systemRed)
                                : change == 0 ? Color.secondary : Color(nsColor: .systemGreen))
                    }
                }.fixedSize().accessibilityElement(children: .combine).help(entry.help)
                Circle().fill(.white.opacity(0.26)).frame(width: 3, height: 3).accessibilityHidden(true)
            }
        }.padding(.trailing, 9)
    }
}
