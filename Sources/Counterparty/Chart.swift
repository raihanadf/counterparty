import AppKit
import CounterpartyKit
import SwiftUI

// the chart, with tradingview-style handling (bybit uses tradingview):
// two-finger swipe sideways pans, two-finger swipe up/down or pinch zooms around the pointer,
// dragging pans (and moves the price scale once auto-scale is off), dragging the price axis stretches prices,
// dragging the time axis zooms, double click or a two-finger double tap resets the view.

// how far the chart is zoomed and scrolled
struct Viewport {
    var spacing = 7.0
    // bars scrolled back from the newest one, fractional while panning, negative looks into empty space on the right
    var offset = 0.0
    // how many bars existed when offset was set, so new bars don't pull a scrolled-back view along
    var anchor = 0
    var autoScale = true
    // price range of the candle area while auto-scale is off
    var range: ClosedRange<Double>?

    func offset(count: Int) -> Double {
        offset > 0 ? offset + Double(count - anchor) : offset
    }
}

// the geometry of one frame, shared by drawing and gestures so they always agree
struct ChartFrame {
    // empty bars kept right of the newest one
    static let padding = 3.0

    let width: Double
    let height: Double
    let spacing: Double
    let offset: Double
    let count: Int
    let visible: Range<Int>
    // nil when no visible bar has a price yet
    let range: ClosedRange<Double>?
    // the rsi has its own band under the candles, which end higher to make room
    let rsi: Bool

    init(points: [Point], width: Double, height: Double, viewport: Viewport, rsi: Bool = false) {
        self.width = width
        self.rsi = rsi
        self.height = height
        spacing = viewport.spacing
        count = points.count
        offset = viewport.offset(count: points.count)

        // bars back from the newest one at a horizontal position, same formula as barsBack(at:)
        let back = { (x: Double) in (width - x) / viewport.spacing - ChartFrame.padding - 0.5 + viewport.offset(count: points.count) }
        let newest = points.count - 1 - Int(floor(back(width + viewport.spacing)))
        let oldest = points.count - 1 - Int(ceil(back(-viewport.spacing)))
        let first = max(0, oldest), last = min(points.count - 1, newest)
        visible = first <= last ? first..<(last + 1) : 0..<0

        if !viewport.autoScale, let manual = viewport.range {
            range = manual
        } else {
            let candles = points[visible].compactMap(\.candle)
            if let low = candles.map(\.low).min(), let high = candles.map(\.high).max() {
                // at least 0.2% of the price tall, so a few quiet bars (or one) don't blow up into noise,
                // plus 4% room above and below so wicks don't touch the edges
                let middle = (low + high) / 2
                let span = max(high - low, middle * 0.002) * 1.08
                range = (middle - span / 2)...(middle + span / 2)
            } else {
                range = nil
            }
        }
    }

    func x(_ index: Int) -> Double {
        width - (Double(count - 1 - index) - offset + ChartFrame.padding + 0.5) * spacing
    }

    // bars from the newest one at a horizontal position, fractional
    func barsBack(at x: Double) -> Double {
        (width - x) / spacing - ChartFrame.padding - 0.5 + offset
    }

    func index(at x: Double) -> Int? {
        let index = count - 1 - Int(barsBack(at: x).rounded())
        return visible.contains(index) ? index : nil
    }

    // candles sit between 10% from the top and 25% from the bottom, like aggr's price scale margins.
    // with the rsi on they stop at 60%, and the rsi takes 62% to 74%
    var bandTop: Double { height * 0.1 }
    var bandBottom: Double { height * (rsi ? 0.6 : 0.75) }

    func y(_ price: Double, in range: ClosedRange<Double>) -> Double {
        bandBottom - (price - range.lowerBound) / (range.upperBound - range.lowerBound) * (bandBottom - bandTop)
    }

    func price(at y: Double, in range: ClosedRange<Double>) -> Double {
        range.lowerBound + (bandBottom - y) / (bandBottom - bandTop) * (range.upperBound - range.lowerBound)
    }
}

private struct DragState {
    enum Mode {
        case pan, priceScale, timeScale
    }

    let mode: Mode
    let viewport: Viewport
    let range: ClosedRange<Double>?
    let count: Int
}

// a note of this coin and where it sits on screen
private typealias Mark = (note: Note, at: CGPoint)

struct IndicatorView: View {
    let session: CoinSession
    let journal: Journal
    let timeframe: Int
    let theme: Theme

    private var coin: String { session.coin }
    private var model: IndicatorModel { session.chart(timeframe) }

    @State private var viewport = Viewport()
    @State private var drag: DragState?
    @State private var hover: CGPoint?
    // the note being written or edited, saved on return
    @State private var draft: Note?
    // the note whose card a click on its mark pinned open
    @State private var opened: UUID?
    // the journal asked for a note older than the bars loaded here
    @State private var missed = false
    @State private var size = CGSize.zero
    @FocusState private var writing: Bool
    @AppStorage(Keys.showJournal) private var showJournal = false
    @AppStorage(Keys.showVwap) private var showVwap = false
    @AppStorage(Keys.showRsi) private var showRsi = false
    @Environment(HelpMode.self) private var help

    private var painter: ChartPainter { ChartPainter(theme: theme, decimals: model.decimals, timeframe: timeframe) }
    private var axisWidth: Double { painter.axisWidth }
    private var axisHeight: Double { painter.axisHeight }
    // history for this timeframe isn't in: still loading with nothing from disk to show, or it failed.
    // nothing is drawn until it is
    private var waiting: Bool { (model.loading && !model.catchingUp) || model.timeframe != timeframe || model.error != nil }

    var body: some View {
        GeometryReader { geometry in
            TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                let points = model.points
                let frame = frame(points, geometry.size)
                let marks = marks(points, frame)
                // the note in front: the one being written, the one pinned open, or the one under the pointer
                let front = marks.first(where: { $0.note.id == draft?.id })
                    ?? marks.first(where: { $0.note.id == opened })
                    ?? (drag == nil ? hover.flatMap { hit($0, marks) } : nil)
                let studies = studies(points)
                Canvas { context, _ in
                    painter.draw(points, frame, crosshair: drag == nil ? hover : nil, level: front?.note.price, studies: studies, in: &context)
                }
                .explain { point, _ in explanation(at: point, frame) }
                .overlay(alignment: .topLeading) {
                    if theme.show.legend { legend(points, frame, studies) }
                }
                // every note of the coin is a small avatar on the bar and price it was taken at
                .overlay {
                    ForEach(marks, id: \.note.id) { mark in
                        Avatar(journal: journal, theme: theme, size: 16)
                            .overlay(Circle().strokeBorder(theme.colors.accent.color))
                            .position(mark.at)
                    }
                    .allowsHitTesting(false)
                }
                .overlay {
                    // the (?) mode reads the areas under it, gestures wait until it's off
                    if !help.on {
                        ChartInputView(axisX: frame.width, axisY: frame.height, menu: { menu(at: $0, points: points, size: geometry.size) }) { input in
                            handle(input, points: points, size: geometry.size)
                        }
                    }
                }
                // after the input view so the buttons and the note's card get their clicks
                .overlay(alignment: .bottomTrailing) {
                    buttons(frame).padding(.trailing, axisWidth + 6).padding(.bottom, axisHeight + 6)
                }
                .overlay(alignment: .topLeading) {
                    if let front { float(card(front.note), at: front.at, in: frame) }
                }
                .onChange(of: geometry.size, initial: true) { size = geometry.size }
                // scrolled back to the oldest bars: the page before them is fetched and put in front.
                // the bar count is watched, so it asks again after each page while the edge is still in view.
                // its own task, a new live bar or scrolling away mustn't cancel a page that's on its way
                .onChange(of: frame.visible.lowerBound < 60 ? points.count : 0, initial: true) {
                    guard frame.visible.lowerBound < 60 else { return }
                    Task {
                        let added = await model.loadOlder()
                        // the view counts bars from the newest, bars put in front aren't new ones on the right
                        viewport.anchor += added
                    }
                }
                .overlay(alignment: .leading) {
                    if model.loadingOlder || model.catchingUp { ProgressView().controlSize(.small).padding(.leading, 12) }
                }
            }
        }
        .opacity(waiting ? 0 : 1)
        .allowsHitTesting(!waiting)
        .overlay {
            if let error = model.error {
                Text(error).foregroundStyle(theme.colors.text.color).padding(8).background(theme.colors.sell.color.opacity(0.2), in: .rect(cornerRadius: 4))
            } else if waiting {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    // why it's taking long, when aggr makes the chart wait
                    if let notice = model.notice {
                        Text(notice).font(theme.mono(-1)).foregroundStyle(theme.colors.muted.color)
                    }
                }
            } else if missed {
                Text("that note is older than the bars loaded here, its share card still has its chart")
                    .font(theme.mono(-1)).foregroundStyle(theme.colors.muted.color)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.top, 70)
                    .allowsHitTesting(false)
            } else if let notice = model.notice {
                Text(notice).font(theme.mono(-1)).foregroundStyle(theme.colors.muted.color)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.top, 70)
                    .allowsHitTesting(false)
            }
        }
        // the crosshair stays where the gestures left it otherwise
        .onChange(of: help.on) { hover = nil }
        // again once the bars are in, a note picked in the journal can switch coin and timeframe first
        .task(id: [journal.focus?.uuidString, String(model.loading)]) { await showFocused() }
    }

    private func frame(_ points: [Point], _ size: CGSize) -> ChartFrame {
        ChartFrame(points: points, width: max(0, size.width - axisWidth), height: max(0, size.height - axisHeight), viewport: viewport, rsi: showRsi)
    }

    // the lines that are switched on, worked out again from the bars every frame so the live bar moves them
    private func studies(_ points: [Point]) -> Studies {
        var studies = Studies()
        guard let first = points.first else { return studies }
        // a day's vwap says nothing on bars a day or a week long
        if showVwap && timeframe < 86400 {
            // under 5m the loaded bars don't reach back to midnight utc, the 5m chart supplies the start of the day
            let coarse = timeframe < 300 ? session.chart(300).points : []
            studies.vwap = vwap(points, timeframe: timeframe, coarse: coarse, coarseTimeframe: 300) { $0 - $0 % 86400 }
        }
        if let anchor = session.anchor {
            // an anchor older than these bars is reached through the first coarser chart that goes back that far
            let coarser = anchor < first.time ? timeframes.first { $0 > timeframe && (session.chart($0).points.first?.time ?? .max) <= anchor } : nil
            studies.anchored = vwap(points, timeframe: timeframe, coarse: coarser.map { session.chart($0).points } ?? [], coarseTimeframe: coarser ?? timeframe) { _ in anchor }
        }
        if showRsi { studies.rsi = rsi(points) }
        return studies
    }

    // MARK: input

    private func handle(_ input: ChartInput, points: [Point], size: CGSize) {
        let frame = frame(points, size)
        switch input {
        case .hover(let location):
            hover = location

        case .press(let location, let clicks):
            // a click anywhere finishes the note being written, a click on a note's mark pins its card open
            let mark = hit(location, marks(points, frame))
            commit()
            opened = mark?.note.id
            if mark != nil { return }
            let onPriceAxis = theme.show.priceAxis && location.x > frame.width
            let onTimeAxis = theme.show.timeAxis && location.y > frame.height
            if clicks == 2 {
                if onPriceAxis {
                    viewport.autoScale = true
                    viewport.range = nil
                } else {
                    viewport = Viewport()
                }
                return
            }
            var start = viewport
            start.offset = viewport.offset(count: frame.count)
            start.anchor = frame.count
            drag = DragState(mode: onPriceAxis ? .priceScale : onTimeAxis ? .timeScale : .pan, viewport: start, range: frame.range, count: frame.count)

        case .drag(let translation):
            guard let drag else { return }
            dragged(drag, translation, frame)

        case .release:
            drag = nil

        case .scroll(let dx, let dy, let precise, let location):
            if precise {
                // trackpad: the bigger axis wins so a diagonal swipe doesn't do both
                if abs(dx) > abs(dy) {
                    pan(by: dx / viewport.spacing, frame)
                } else {
                    zoom(by: exp(dy * 0.01), at: location.x, frame)
                }
            } else if dx != 0 {
                // mouse with a horizontal wheel, or shift+wheel which macos turns into horizontal
                pan(by: dx * 2, frame)
            } else {
                zoom(by: exp(dy * 0.1), at: location.x, frame)
            }

        case .pinch(let magnification, let location):
            zoom(by: 1 + magnification, at: location.x, frame)

        case .reset:
            viewport = Viewport()
        }
    }

    private func dragged(_ drag: DragState, _ translation: CGSize, _ frame: ChartFrame) {
        switch drag.mode {
        case .pan:
            viewport.offset = clamp(offset: drag.viewport.offset + translation.width / drag.viewport.spacing, frame)
            viewport.anchor = frame.count

            // a mostly sideways drag shouldn't knock the price scale out of auto
            let threshold = drag.viewport.autoScale ? 20.0 : 0
            guard abs(translation.height) > threshold, let range = drag.range else { return }
            let moved = translation.height - threshold * (translation.height > 0 ? 1 : -1)
            let perPoint = (range.upperBound - range.lowerBound) / (frame.bandBottom - frame.bandTop)
            viewport.autoScale = false
            viewport.range = (range.lowerBound + moved * perPoint)...(range.upperBound + moved * perPoint)

        case .priceScale:
            guard let range = drag.range else { return }
            // dragging down squeezes the candles, up stretches them
            let half = (range.upperBound - range.lowerBound) / 2 * exp(translation.height * 0.005)
            let middle = (range.lowerBound + range.upperBound) / 2
            viewport.autoScale = false
            viewport.range = (middle - half)...(middle + half)

        case .timeScale:
            viewport.spacing = clamp(spacing: drag.viewport.spacing * exp(translation.width * 0.005))
        }
    }

    private func pan(by bars: Double, _ frame: ChartFrame) {
        viewport.offset = clamp(offset: frame.offset + bars, frame)
        viewport.anchor = frame.count
    }

    // keeps the bar under the pointer where it is
    private func zoom(by factor: Double, at x: Double, _ frame: ChartFrame) {
        let barsBack = frame.barsBack(at: x)
        viewport.spacing = clamp(spacing: viewport.spacing * factor)
        let offset = barsBack - (frame.width - x) / viewport.spacing + ChartFrame.padding + 0.5
        viewport.offset = clamp(offset: offset, frame)
        viewport.anchor = frame.count
    }

    private func clamp(spacing: Double) -> Double {
        min(60, max(1.5, spacing))
    }

    // half a screen of empty space on the right at most, and the oldest bar stays on screen
    private func clamp(offset: Double, _ frame: ChartFrame) -> Double {
        let screen = frame.width / viewport.spacing
        return min(max(0, Double(frame.count) - 5), max(-screen / 2, offset))
    }

    // MARK: overlays

    // the (?) text for the area under the cursor, in the same bands draw(_:_:in:) uses
    private func explanation(at point: CGPoint, _ frame: ChartFrame) -> Hint? {
        let show = theme.show
        if point.y > frame.height {
            return show.timeAxis ? Hint(
                "Time of each bar, on your clock. Pinch or two-finger swipe up and down to zoom, swipe sideways or drag the chart to go back in time.",
                example: "Zoom out to a few hours on 5m to see where price keeps turning; zoom in on 5s to see how it behaves when it gets there. Reading one without the other is how setups get misread."
            ) : nil
        }
        if point.x > frame.width {
            return show.priceAxis ? Hint(
                "Price scale, and the tag of the last close. Drag it to stretch or squeeze prices (that turns auto-scale off); double-click it to fit again.",
                example: "Squeezed too much, a 0.1% wiggle looks like a crash. If a move looks huge, check the labels: 77,000 to 77,200 is only 0.26%."
            ) : nil
        }
        let y = point.y / frame.height
        if point.y < frame.bandBottom {
            var text = "Candles: each bar's open, high, low and close, averaged over every perp of the coin like aggr.trade. Up candles closed above their open, down candles below it. Drag or swipe to scroll, pinch to zoom, double-click to come back to now."
            if showVwap || session.anchor != nil {
                text += " The line through them is VWAP, what the average buyer paid: since midnight UTC for the day's VWAP, since the bar you anchored for the anchored one (right-click a bar to anchor)."
            }
            return Hint(
                text,
                example: "Strong: candles closing near their high, one after another, with volume growing. Rejected: a long wick above the body at an old high, with big sells on the tape. Buyers tried and failed, the close tells who won."
            )
        }
        if frame.rsi && y < 0.75 {
            return Hint(
                "RSI 14: how much of the last 14 bars' movement was up, from 0 to 100. The dashed lines are 70 and 30. It measures how one-sided the recent bars were, not where price has to go.",
                example: "In a range: above 70 near the range high often fades back, below 30 near the low often bounces. In a trend it lies: RSI can sit above 70 for hours while price keeps climbing, shorting it there is fading strength. Divergence: price makes a higher high while RSI makes a lower one, the push is weakening."
            )
        }
        if y < 0.84 {
            return show.liquidations ? Hint(
                "Liquidations: positions the exchanges force-closed, in dollars. Bars up are shorts forced to buy, which pushes price up; bars down are longs forced to sell. A cluster of them is often where a move runs out or speeds up.",
                example: "Exhaustion (often good for a reversal): one huge bar down at a low, then the next candles stop falling. The forced sellers are gone. Cascade (bad to fade): down bars growing bar after bar while price keeps dropping, each liquidation pushes price into the next ones."
            ) : nil
        }
        var parts: [String] = []
        if show.volume { parts.append("Volume bars: dollars traded per bar, coloured by whether market buys or sells were bigger.") }
        if show.delta { parts.append("The inner bar is delta, buys minus sells, how lopsided the aggression was.") }
        if show.cvd { parts.append("The line is CVD, delta added up since the left edge: rising means buyers keep pressing.") }
        return parts.isEmpty ? nil : Hint(
            parts.joined(separator: " "),
            example: "Healthy: price makes a new high and CVD makes a new high too, real buyers are behind it. Warning: price makes a new high but CVD is lower than at the last high (a divergence), the move is running on fewer buyers. Absorption: CVD climbing while price stays flat, someone's limit sells are soaking up the buying."
        )
    }

    private func legend(_ points: [Point], _ frame: ChartFrame, _ studies: Studies) -> some View {
        let index = hover.flatMap { $0.x < frame.width ? frame.index(at: $0.x) : nil } ?? points.indices.last
        return VStack(alignment: .leading, spacing: 2) {
            if let index, let candle = points[index].candle, let decimals = model.decimals {
                let point = points[index]
                let format = { (value: Double) in price(value, decimals: decimals) }
                let volume = point.vbuy + point.vsell
                let delta = point.vbuy - point.vsell
                let share = volume > 0 ? Int((abs(delta) / volume * 100).rounded()) : 0
                let upperWick = candle.high - max(candle.open, candle.close)
                let lowerWick = min(candle.open, candle.close) - candle.low
                let body = abs(candle.close - candle.open)
                Text("\(barTime(point.time, timeframe: timeframe))  O \(format(candle.open))  H \(format(candle.high))  L \(format(candle.low))  C \(format(candle.close))")
                    .foregroundStyle((candle.close >= candle.open ? theme.colors.candleUp : theme.colors.candleDownBorder).color)
                    .explain(Hint(
                        "The hovered bar, or the newest one: its start time, then Open, High, Low and Close. Each is the average of every perp of the coin, the way aggr builds its chart, so it won't match one exchange to the cent. This bar moved \(format(candle.close - candle.open)), with an upper wick of \(format(upperWick)) and a lower wick of \(format(lowerWick)).",
                        example: "Good for buyers: close near the high (small upper wick) after a long lower wick, sellers pushed down and got bought back. Bad for buyers: a big upper wick, bigger than the body, like \(upperWick > body ? "this bar's \(format(upperWick)) against a \(format(body)) body" : "a 50 wick on a 10 body"). Price went up and was sold back down."
                    ))
                Text("Vol \(usd(volume))  Δ \(usd(delta))  CVD \(usd(point.cvd))")
                    .foregroundStyle(theme.colors.text.color)
                    .explain(Hint(
                        "Vol: dollars traded in the bar, all perps together. Δ (delta): market buys minus market sells, positive means aggressive buyers outweighed sellers. Here delta is \(share)% of the volume, net \(delta >= 0 ? "buying" : "selling"). CVD: the deltas added up since the left edge of the loaded history, so its direction matters, not its level.",
                        example: "Strong: delta over about 20% of the volume and price moving the same way, the aggressors are winning. Absorption: a big delta but price barely moved, like heavy buying into a flat candle. Limit sellers are taking all of it, and that often turns. Balanced: delta under 5%, a fight with no winner yet."
                    ))
                Text("Liq ↑\(usd(point.lbuy)) ↓\(usd(point.lsell))").foregroundStyle(theme.colors.liquidationSell.color)
                    .explain(Hint(
                        "Liquidations in the bar, in dollars: positions the exchanges closed because their margin ran out. ↑ is shorts forced to buy, ↓ is longs forced to sell. Exchanges publish them throttled, so bursts are undercounted.",
                        example: "Flush: ↓ in the millions on one bar at a low, and the next bars stop falling. Over-leveraged longs are out, a bounce gets easier. Squeeze: ↑ growing bar after bar while price climbs, shorts forced to buy are what drive the move."
                    ))
                // a line's value on this bar, nil when the line is off or has nothing there
                let value = { (line: [Double?]) in line.count == points.count ? line[index] : nil }
                let lines = [
                    value(studies.vwap).map { "VWAP \(format($0))" },
                    value(studies.anchored).map { "AVWAP \(format($0))" },
                    value(studies.rsi).map { String(format: "RSI %.1f", $0) }
                ].compactMap { $0 }
                if !lines.isEmpty {
                    Text(lines.joined(separator: "  ")).foregroundStyle(theme.colors.accent.color)
                        .explain(Hint(
                            "VWAP: the average price paid today, every dollar traded since midnight UTC divided by the coins it bought. AVWAP: the same, counted from the bar you anchored. RSI: how one-sided the last 14 bars were, 0 to 100.",
                            example: "Above VWAP the average buyer of the day is in profit and dips to it tend to get bought; below it they're underwater and rallies to it tend to get sold. Anchor one at a big high, low or news bar: price coming back to that line is everyone who traded since being at break-even, a level that often reacts."
                        ))
                }
            }
        }
        .font(theme.mono(-1))
        .lineSpacing(2)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .allowsHitTesting(help.on)
    }

    // tradingview's corner buttons: auto-scale, and back to the newest bar when scrolled away
    private func buttons(_ frame: ChartFrame) -> some View {
        HStack(spacing: 4) {
            if frame.offset > 1 {
                Button {
                    viewport.offset = 0
                } label: {
                    Image(systemName: "chevron.right.2")
                }
                .help("Scroll to the newest bar")
                .explain(Hint("Back to the newest bar. It shows up once you've scrolled into the past.", example: "Scroll back to see how price reacted at a level last time, then click this to watch it come back to that level now."))
            }
            Button {
                viewport.autoScale.toggle()
                viewport.range = nil
            } label: {
                Text("A").fontWeight(.semibold)
            }
            .foregroundStyle((viewport.autoScale ? theme.colors.accent : theme.colors.muted).color)
            .help(viewport.autoScale ? "Auto-scale is on, drag the price axis to scale by hand" : "Turn auto-scale back on")
            .explain(Hint(
                "Auto-scale: \(viewport.autoScale ? "on" : "off"). When on, prices fit the visible candles with a little room. Dragging the price axis turns it off; click to turn it back on.",
                example: "Keep it on to follow the move. Turn it off (drag the price axis) to pin a range, say two levels you're watching, so the chart doesn't rescale every time a wick pokes out."
            ))
        }
        .buttonStyle(.borderless)
        .font(theme.mono(-1))
        .foregroundStyle(theme.colors.text.color)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(theme.colors.panel.color.opacity(0.9), in: .rect(cornerRadius: 2))
        .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(theme.colors.border.color))
    }

    // MARK: notes

    // where each of this coin's notes sits, the one being written too. a note taken on another
    // timeframe lands on the bar that holds its time
    private func marks(_ points: [Point], _ frame: ChartFrame) -> [Mark] {
        guard let range = frame.range else { return [] }
        let notes = journal.notes.filter { $0.coin == coin && $0.id != draft?.id } + (draft.map { [$0] } ?? [])
        return notes.compactMap { note in
            let bar = barStart(note.time, timeframe: timeframe)
            guard let index = points[frame.visible].firstIndex(where: { $0.time >= bar }), points[index].time == bar else { return nil }
            let at = CGPoint(x: frame.x(index), y: frame.y(note.price, in: range))
            return at.x < frame.width && at.y > 0 && at.y < frame.height ? (note, at) : nil
        }
    }

    private func hit(_ location: CGPoint, _ marks: [Mark]) -> Mark? {
        marks.first { hypot($0.at.x - location.x, $0.at.y - location.y) < 10 }
    }

    // right click: a new note or a vwap anchor on the bar under the pointer, what to do with the note there, and the lines to show
    private func menu(at location: CGPoint, points: [Point], size: CGSize) -> NSMenu {
        let frame = frame(points, size)
        let menu = NSMenu()
        if let note = hit(location, marks(points, frame))?.note {
            menu.addItem(ActionItem("Share Note…") { journal.sharing = note })
            menu.addItem(ActionItem("Edit Note") {
                opened = nil
                draft = note
            })
            menu.addItem(ActionItem("Delete Note") { journal.delete(note.id) })
            menu.addItem(.separator())
        } else if location.x < frame.width, location.y < frame.height, let range = frame.range, let index = frame.index(at: location.x), let decimals = model.decimals {
            let value = frame.price(at: location.y, in: range)
            menu.addItem(ActionItem("Add Note at \(price(value, decimals: decimals))") {
                commit()
                opened = nil
                // the bars around it go in the note, so its share card can draw the chart long after they're gone
                let around = Array(points[max(0, index - 60)..<min(points.count, index + 21)])
                draft = Note(id: UUID(), coin: coin, timeframe: timeframe, time: points[index].time, price: value, decimals: decimals, text: "", created: .now, bars: around)
            })
            menu.addItem(ActionItem("Anchor VWAP at \(barTime(points[index].time, timeframe: timeframe))") { session.anchor = points[index].time })
            menu.addItem(.separator())
        }
        if session.anchor != nil {
            menu.addItem(ActionItem("Remove Anchored VWAP") { session.anchor = nil })
        }
        menu.addItem(ActionItem("VWAP", checked: showVwap) { showVwap.toggle() })
        menu.addItem(ActionItem("RSI", checked: showRsi) { showRsi.toggle() })
        menu.addItem(.separator())
        menu.addItem(ActionItem(showJournal ? "Hide Journal" : "Show Journal") { showJournal.toggle() })
        return menu
    }

    // saves the note being written, an empty one is dropped
    private func commit() {
        guard let draft else { return }
        if !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { journal.save(draft) }
        self.draft = nil
    }

    // the journal picked a note: its bar scrolls to the middle and its card opens
    private func showFocused() async {
        guard let id = journal.focus, !model.loading, model.timeframe == timeframe,
              let note = journal.notes.first(where: { $0.id == id }), note.coin == coin else { return }
        journal.focus = nil
        let points = model.points
        guard let index = points.firstIndex(where: { $0.time == barStart(note.time, timeframe: timeframe) }) else {
            missed = true
            try? await Task.sleep(for: .seconds(4))
            missed = false
            return
        }
        let frame = frame(points, size)
        let centered = Double(points.count - 1 - index) + ChartFrame.padding + 0.5 - frame.width / (2 * viewport.spacing)
        viewport.offset = clamp(offset: max(0, centered), frame)
        viewport.anchor = points.count
        viewport.autoScale = true
        viewport.range = nil
        opened = id
    }

    // the note's card: read only under the pointer, with its actions once pinned, a text field while it's written
    private func card(_ note: Note) -> some View {
        let writingIt = note.id == draft?.id
        return NoteCard(note: note, journal: journal, theme: theme) {
            if writingIt {
                TextField("What do you see here?", text: Binding(get: { note.text }, set: { draft?.text = $0 }), axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...8)
                    .focused($writing)
                    .onSubmit { commit() }
                    .onExitCommand { draft = nil }
                    .onAppear { writing = true }
                // which trade the note is about, so its share picture can say whether it worked
                RuleSegments(items: [nil, Note.Side.long, .short], selection: Binding(get: { note.side }, set: { draft?.side = $0 }), theme: theme) { side, _ in
                    Text(side?.rawValue.uppercased() ?? "NOTE").font(theme.caps()).tracking(1.2)
                }
                .padding(.leading, -8)
                Text("⏎ save   ⌥⏎ new line   esc cancel").font(theme.mono(-3)).foregroundStyle(theme.colors.muted.color)
            } else {
                Text(note.text).fixedSize(horizontal: false, vertical: true)
                if note.id == opened {
                    HStack(spacing: 14) {
                        Button("Share") { journal.sharing = note }
                        Button("Edit") {
                            opened = nil
                            draft = note
                        }
                        Button("Delete") { journal.delete(note.id) }
                    }
                    .buttonStyle(.plain)
                    .textCase(.uppercase)
                    .font(theme.caps())
                    .tracking(1.2)
                    .foregroundStyle(theme.colors.accent.color)
                    .padding(.top, 2)
                }
            }
        }
        .padding(12)
        .background(theme.colors.panel.color, in: .rect(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.colors.accent.color.opacity(0.45)))
        .shadow(color: .black.opacity(0.45), radius: 12, y: 4)
        .allowsHitTesting(writingIt || note.id == opened)
    }

    // puts a card beside a point of the chart: right of it or left when there's no room, below it in the top half and above it in the bottom half
    private func float(_ card: some View, at anchor: CGPoint, in frame: ChartFrame) -> some View {
        let width = min(300, frame.width - 16)
        let right = anchor.x + 14 + width <= frame.width - 8
        let x = right ? anchor.x + 14 : max(8, anchor.x - 14 - width)
        let sized = card.frame(width: width, alignment: .leading)
        return Group {
            if anchor.y < frame.height / 2 {
                sized.offset(x: x, y: anchor.y + 14)
            } else {
                sized.frame(height: max(0, anchor.y - 14), alignment: .bottom).offset(x: x)
            }
        }
    }
}

// a bar's time in fixed english. days and weeks start at midnight utc, so theirs are utc dates
private func stamp(_ time: Int, _ format: Date.FormatString, utc: Bool = false) -> String {
    let style = Date.VerbatimFormatStyle(format: format, locale: Locale(identifier: "en_US"), timeZone: utc ? .gmt : .current, calendar: .current)
    return Date(timeIntervalSince1970: Double(time)).formatted(style)
}

// a bar's start in full: on your clock, with seconds below the minute timeframes, and the date alone for days and weeks
func barTime(_ time: Int, timeframe: Int) -> String {
    if timeframe >= 86400 { return stamp(time, "\(day: .twoDigits) \(month: .abbreviated) \(year: .defaultDigits)", utc: true) }
    if timeframe >= 60 { return stamp(time, "\(day: .twoDigits) \(month: .abbreviated) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)") }
    return stamp(time, "\(day: .twoDigits) \(month: .abbreviated) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)")
}

// the short stamp under the chart: the clock alone on the fast timeframes, the date once a bar is an hour or more
func axisTime(_ time: Int, timeframe: Int) -> String {
    if timeframe >= 604800 { return stamp(time, "\(month: .abbreviated) \(year: .defaultDigits)", utc: true) }
    if timeframe >= 86400 { return stamp(time, "\(day: .twoDigits) \(month: .abbreviated)", utc: true) }
    if timeframe >= 3600 { return barTime(time, timeframe: timeframe) }
    if timeframe >= 60 { return stamp(time, "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)") }
    return stamp(time, "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)")
}

// MARK: drawing

// draws one frame of the chart. the live chart and a note's share card both go through it, so they look the same
struct ChartPainter {
    let theme: Theme
    // nil until a price was seen
    let decimals: Int?
    let timeframe: Int

    // hidden axes give their space back to the chart. labels are 7 characters for prices of 1 and up
    // (80000.0, 99.7680), and "0." plus the decimals below that, so the axis grows for small coins
    var axisWidth: Double {
        guard theme.show.priceAxis else { return 0 }
        let characters = max(7, (decimals ?? 0) + 2)
        return max(70, Double(characters) * (theme.font.size - 2) * 0.62 + 16)
    }
    var axisHeight: Double { theme.show.timeAxis ? 20 : 0 }

    // hover is where the crosshair goes, level a note's price to rule across, studies the lines to draw over the bars
    func draw(_ points: [Point], _ frame: ChartFrame, crosshair hover: CGPoint?, level noted: Double?, studies: Studies = Studies(), in context: inout GraphicsContext) {
        let colors = theme.colors
        let show = theme.show
        let width = frame.width
        let height = frame.height
        guard width > 0, height > 0, !frame.visible.isEmpty else { return }
        let bars = frame.visible.map { (x: frame.x($0), point: points[$0]) }
        let barWidth = max(1, frame.spacing * theme.layout.candleWidth)
        let line = { (from: CGPoint, to: CGPoint) in Path { $0.move(to: from); $0.addLine(to: to) } }

        // maps a value into a band of the chart, margins are fractions of the height like lightweight-charts' scaleMargins
        func scale(_ top: Double, _ bottom: Double, _ low: Double, _ high: Double) -> (Double) -> Double {
            let y0 = height * top, y1 = height * (1 - bottom)
            let range = high - low == 0 ? 1 : high - low
            return { y1 - ($0 - low) / range * (y1 - y0) }
        }

        // everything is clipped to the plot so panned bars don't spill onto the axes
        var plot = context
        plot.clip(to: Path(CGRect(x: 0, y: 0, width: width, height: height)))

        // volume and delta share the bottom band
        let maxVolume = bars.map { $0.point.vbuy + $0.point.vsell }.max() ?? 0
        let volumeY = scale(0.84, 0, 0, maxVolume)
        for (x, point) in bars where maxVolume > 0 {
            let total = point.vbuy + point.vsell
            let delta = point.vbuy - point.vsell
            if show.volume {
                let rect = CGRect(x: x - barWidth / 2, y: volumeY(total), width: barWidth, height: volumeY(0) - volumeY(total))
                plot.fill(Path(rect), with: .color((point.vbuy > point.vsell ? colors.volumeUp : colors.volumeDown).color))
            }
            if show.delta {
                let rect = CGRect(x: x - barWidth / 2, y: volumeY(abs(delta)), width: barWidth, height: volumeY(0) - volumeY(abs(delta)))
                plot.fill(Path(rect), with: .color((delta > 0 ? colors.deltaUp : colors.deltaDown).color))
            }
        }

        // liquidations, buys up and sells down from a zero line
        let liqHigh = bars.map(\.point.lbuy).max() ?? 0
        let liqLow = -(bars.map(\.point.lsell).max() ?? 0)
        if show.liquidations && liqHigh - liqLow > 0 {
            let liqY = scale(0.75, 0.17, liqLow, liqHigh)
            for (x, point) in bars {
                if point.lbuy > 0 {
                    plot.fill(Path(CGRect(x: x - barWidth / 2, y: liqY(point.lbuy), width: barWidth, height: liqY(0) - liqY(point.lbuy))), with: .color(colors.liquidationBuy.color))
                }
                if point.lsell > 0 {
                    plot.fill(Path(CGRect(x: x - barWidth / 2, y: liqY(0), width: barWidth, height: liqY(-point.lsell) - liqY(0))), with: .color(colors.liquidationSell.color))
                }
            }
        }

        // cumulative volume delta over the volume band
        if show.cvd {
            let cvdValues = bars.map(\.point.cvd)
            let cvdY = scale(0.84, 0, cvdValues.min() ?? 0, cvdValues.max() ?? 0)
            plot.stroke(Path { path in
                for (index, bar) in bars.enumerated() {
                    let point = CGPoint(x: bar.x, y: cvdY(bar.point.cvd))
                    if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
            }, with: .color(colors.cvd.color), lineWidth: 1)
        }

        // a candle means a price was seen, which is what sets the decimals
        guard let range = frame.range, let decimals else { return }
        let y = { (price: Double) in frame.y(price, in: range) }
        let format = { (value: Double) in price(value, decimals: decimals) }

        // price grid and axis labels, about one line every 60 points
        let step = niceStep((range.upperBound - range.lowerBound) / max(2, (frame.bandBottom - frame.bandTop) / 60))
        var level = (frame.price(at: height, in: range) / step).rounded(.up) * step
        while y(level) >= 0 {
            if show.grid {
                plot.stroke(line(CGPoint(x: 0, y: y(level)), CGPoint(x: width, y: y(level))), with: .color(colors.grid.color))
            }
            // beside the rsi band the axis carries 70 and 30, a price label there would sit under them
            let besideRsi = frame.rsi && y(level) > frame.bandBottom && y(level) < height * 0.76
            if show.priceAxis && y(level) < height - 8 && y(level) > 8 && !besideRsi {
                context.draw(Text(format(level)).font(theme.mono(-2)).foregroundStyle(colors.muted.color), at: CGPoint(x: width + 6, y: y(level)), anchor: .leading)
            }
            level += step
        }

        if show.candles {
            for (x, point) in bars {
                guard let candle = point.candle else { continue }
                let up = candle.close >= candle.open
                plot.stroke(line(CGPoint(x: x, y: y(candle.high)), CGPoint(x: x, y: y(candle.low))), with: .color((up ? colors.wickUp : colors.wickDown).color))
                let top = y(max(candle.open, candle.close)), bottom = y(min(candle.open, candle.close))
                let body = CGRect(x: x - barWidth / 2, y: top, width: barWidth, height: max(1, bottom - top))
                plot.fill(Path(body), with: .color((up ? colors.candleUp : colors.candleDown).color))
                plot.stroke(Path(body), with: .color((up ? colors.candleUpBorder : colors.candleDownBorder).color), lineWidth: 0.5)
            }
        }

        // a study's line over the visible bars. it breaks where it has no value, and where it starts over (the day's vwap at midnight utc)
        func curve(_ values: [Double?], _ color: Color, resets: Int? = nil, to y: (Double) -> Double) {
            guard values.count == points.count else { return }
            var path = Path()
            var drawing = false
            for index in frame.visible {
                guard let value = values[index] else {
                    drawing = false
                    continue
                }
                if let resets, points[index].time % resets == 0 { drawing = false }
                let point = CGPoint(x: frame.x(index), y: y(value))
                if drawing { path.addLine(to: point) } else { path.move(to: point) }
                drawing = true
            }
            plot.stroke(path, with: .color(color), lineWidth: 1.2)
        }
        curve(studies.vwap, colors.accent.color, resets: 86400, to: y)
        curve(studies.anchored, colors.liquidationBuy.color, to: y)

        // rsi in its own band between the candles and the liquidations, 0 at the bottom and 100 at the top
        if studies.rsi.count == points.count {
            let rsiY = scale(0.62, 0.26, 0, 100)
            for mark in [30.0, 70.0] {
                plot.stroke(line(CGPoint(x: 0, y: rsiY(mark)), CGPoint(x: width, y: rsiY(mark))), with: .color(colors.muted.color.opacity(0.4)), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                if show.priceAxis {
                    tag("\(Int(mark))", at: CGPoint(x: width + 2, y: rsiY(mark)), fill: colors.panel.color, text: colors.muted.color, border: colors.border.color, in: &context)
                }
            }
            curve(studies.rsi, colors.text.color, to: rsiY)
            context.draw(Text("RSI 14").font(theme.caps()).foregroundStyle(colors.muted.color), at: CGPoint(x: 8, y: rsiY(100)), anchor: .topLeading)
        }

        // last price line, and its tag on the price axis, even when the newest bar is scrolled off screen
        if let last = points.last?.candle {
            let lastY = y(last.close)
            let color = (last.close >= last.open ? colors.candleUp : colors.candleDown).color
            if show.lastPriceLine {
                plot.stroke(line(CGPoint(x: 0, y: lastY), CGPoint(x: width, y: lastY)), with: .color(color.opacity(0.6)), style: StrokeStyle(lineWidth: 1, dash: [1, 3]))
            }
            // the tag steps aside for a note's tag at nearly the same price, two tags half over each other read as neither
            let underNote = noted.map { abs(y($0) - lastY) < 16 } ?? false
            if show.priceAxis && lastY > -8 && lastY < height + 8 && !underNote {
                tag(format(last.close), at: CGPoint(x: width + 2, y: lastY), fill: color, text: colors.priceTagText.color, in: &context)
            }
        }

        // time axis, a label roughly every 100 points on round bar times, 130 where the label carries a date and a clock
        if show.timeAxis {
            let every = max(1, Int((timeframe >= 3600 && timeframe < 86400 ? 130 : 100) / frame.spacing))
            for (x, point) in bars where (point.time / timeframe) % every == 0 && x > 20 && x < width - 20 {
                context.draw(Text(axisTime(point.time, timeframe: timeframe)).font(theme.mono(-2)).foregroundStyle(colors.muted.color), at: CGPoint(x: x, y: height + axisHeight / 2))
            }
        }

        // the price of the note in front, ruled across in the accent
        if let noted, y(noted) > 0, y(noted) < height {
            plot.stroke(line(CGPoint(x: 0, y: y(noted)), CGPoint(x: width, y: y(noted))), with: .color(colors.accent.color.opacity(0.7)), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            if show.priceAxis {
                tag(format(noted), at: CGPoint(x: width + 2, y: y(noted)), fill: colors.accent.color, text: colors.background.color, in: &context)
            }
        }

        // crosshair snaps to the hovered bar, with its price and time on the axes
        if show.crosshair, let hover, hover.x < width, hover.y < height, let index = frame.index(at: hover.x) {
            let x = frame.x(index)
            let dash = StrokeStyle(lineWidth: 1, dash: [3, 3])
            plot.stroke(line(CGPoint(x: x, y: 0), CGPoint(x: x, y: height)), with: .color(colors.crosshair.color), style: dash)
            plot.stroke(line(CGPoint(x: 0, y: hover.y), CGPoint(x: width, y: hover.y)), with: .color(colors.crosshair.color), style: dash)
            if show.priceAxis {
                tag(format(frame.price(at: hover.y, in: range)), at: CGPoint(x: width + 2, y: hover.y), fill: colors.panel.color, text: colors.text.color, border: colors.border.color, in: &context)
            }
            if show.timeAxis {
                let label = Text(barTime(points[index].time, timeframe: timeframe)).font(theme.mono(-2)).foregroundStyle(colors.text.color)
                let size = context.resolve(label).measure(in: CGSize(width: 300, height: 30))
                let box = CGRect(x: min(max(0, x - size.width / 2 - 6), width - size.width - 12), y: height + 2, width: size.width + 12, height: axisHeight - 4)
                context.fill(Path(roundedRect: box, cornerRadius: 1.5), with: .color(colors.panel.color))
                context.stroke(Path(roundedRect: box, cornerRadius: 1.5), with: .color(colors.border.color))
                context.draw(label, at: CGPoint(x: box.midX, y: box.midY))
            }
        }
    }

    // a price label box on the price axis
    private func tag(_ text: String, at point: CGPoint, fill: Color, text color: Color, border: Color? = nil, in context: inout GraphicsContext) {
        let box = CGRect(x: point.x, y: point.y - 8, width: axisWidth - 4, height: 16)
        context.fill(Path(roundedRect: box, cornerRadius: 1.5), with: .color(fill))
        if let border { context.stroke(Path(roundedRect: box, cornerRadius: 1.5), with: .color(border)) }
        context.draw(Text(text).font(theme.mono(-2, weight: .semibold)).foregroundStyle(color), at: CGPoint(x: box.midX, y: box.midY))
    }
}

// MARK: appkit input

enum ChartInput {
    case hover(CGPoint?)
    case press(CGPoint, clicks: Int)
    case drag(CGSize)
    case release
    case scroll(dx: Double, dy: Double, precise: Bool, at: CGPoint)
    case pinch(Double, at: CGPoint)
    case reset
}

// swiftui doesn't see scroll wheels, trackpad swipes or pinches anchored at the pointer on macos, so a plain nsview catches them
struct ChartInputView: NSViewRepresentable {
    // where the price axis and the time axis start, for the cursors
    let axisX: Double
    let axisY: Double
    let menu: (CGPoint) -> NSMenu?
    let send: (ChartInput) -> Void

    func makeNSView(context: Context) -> InputView {
        InputView()
    }

    func updateNSView(_ view: InputView, context: Context) {
        view.send = send
        view.contextMenu = menu
        view.axisX = axisX
        view.axisY = axisY
    }

    final class InputView: NSView {
        var send: (ChartInput) -> Void = { _ in }
        var contextMenu: (CGPoint) -> NSMenu? = { _ in nil }
        var axisX = 0.0
        var axisY = 0.0
        private var pressed: CGPoint?

        override var isFlipped: Bool { true }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func updateTrackingAreas() {
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
            super.updateTrackingAreas()
        }

        private func location(_ event: NSEvent) -> CGPoint {
            convert(event.locationInWindow, from: nil)
        }

        private func cursor(at point: CGPoint) -> NSCursor {
            point.x > axisX ? .resizeUpDown : point.y > axisY ? .resizeLeftRight : .crosshair
        }

        override func mouseMoved(with event: NSEvent) {
            cursor(at: location(event)).set()
            send(.hover(location(event)))
        }

        override func mouseExited(with event: NSEvent) {
            NSCursor.arrow.set()
            send(.hover(nil))
        }

        override func mouseDown(with event: NSEvent) {
            // ctrl click is a right click
            if event.modifierFlags.contains(.control) { return rightMouseDown(with: event) }
            let point = location(event)
            pressed = point
            if point.x <= axisX && point.y <= axisY { NSCursor.closedHand.set() }
            send(.press(point, clicks: event.clickCount))
        }

        override func mouseDragged(with event: NSEvent) {
            guard let pressed else { return }
            let point = location(event)
            send(.drag(CGSize(width: point.x - pressed.x, height: point.y - pressed.y)))
        }

        override func mouseUp(with event: NSEvent) {
            pressed = nil
            cursor(at: location(event)).set()
            send(.release)
            send(.hover(location(event)))
        }

        override func scrollWheel(with event: NSEvent) {
            send(.scroll(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY, precise: event.hasPreciseScrollingDeltas, at: location(event)))
        }

        override func magnify(with event: NSEvent) {
            send(.pinch(event.magnification, at: location(event)))
        }

        override func smartMagnify(with event: NSEvent) {
            send(.reset)
        }

        // right click, two-finger click and ctrl click. popped up by hand instead of through menu(for:),
        // so it doesn't depend on swiftui's hosting view passing the event on
        override func rightMouseDown(with event: NSEvent) {
            guard let menu = contextMenu(location(event)) else { return }
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }
    }
}

// a menu item that runs a closure, for the chart's right-click menu
private final class ActionItem: NSMenuItem {
    private let run: () -> Void

    init(_ title: String, checked: Bool = false, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        state = checked ? .on : .off
    }

    required init(coder: NSCoder) {
        preconditionFailure("menu items here are never decoded")
    }

    @objc private func fire() {
        run()
    }
}
