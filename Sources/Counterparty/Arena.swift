import CounterpartyKit
import SwiftUI

// who stands at the stall. twelve pixels wide, drawn facing right with the hands on the right edge of row 8:
// # is the side's colour, - the same colour dimmed, + the theme's accent
enum Fighter: String, CaseIterable, Identifiable {
    case merchant, knight

    var id: Self { self }

    var title: String {
        switch self {
        case .merchant: "Merchants"
        case .knight: "Knights"
        }
    }

    var sprite: [String] {
        switch self {
        case .merchant: [
            "   ++++     ",
            "  ++++++    ",
            " #########  ",
            "   #####    ",
            "   #####    ",
            "    ###     ",
            "  #######   ",
            " #########  ",
            " ###########",
            " ########   ",
            "  ###+###   ",
            "  ##+++##   ",
            "  -------   ",
            "  --   --   ",
            "  --   --   ",
            " ---   ---  "
        ]
        case .knight: [
            "      +     ",
            "    +++     ",
            "   #####    ",
            "  #######   ",
            "  ####---   ",
            "  #######   ",
            "   #####    ",
            " #########  ",
            " ###########",
            " #########  ",
            "  #######   ",
            "  +++++++   ",
            "  ###-###   ",
            "  ##   ##   ",
            "  --   --   ",
            " ---   ---  "
        ]
        }
    }
}

// something thrown over the counter: a market buy is the buyer's coin, a market sell the seller's goods
struct Toss {
    let side: Side
    // the arena's clock when it left the hand
    let at: Double
    // 0 to 1, the volume behind it against what's usual here
    let size: Double
}

// the trade at one market's stall. what flies over the counter is the volume each side takes at
// market, the scale on the counter is the price: it tips toward whoever is moving it. a round is
// won when the price has gone a full `reach` from where the round began, and the next starts there
@MainActor @Observable
final class Arena {
    // seconds a toss is in the air
    static let flight = 0.6

    // which way the scale tips: 0 level, 1 all the way to the buyer (price up), -1 to the seller
    private(set) var tilt = 0.0
    // how hard each side trades, 0 to 1: its volume of the last seconds against what's usual here
    private(set) var buyPull = 0.0
    private(set) var sellPull = 0.0
    // the haggle: both sides trading hard at once, 0 to 1. zero in an ordinary market
    private(set) var haggle = 0.0
    private(set) var buyWins = 0
    private(set) var sellWins = 0
    // the last round: who took it, when, and how many in a row that makes
    private(set) var winner: Side?
    private(set) var wonAt = -Double.infinity
    private(set) var streak = 0
    // seconds since the stall opened, what the animation runs on. it changes every step,
    // so whatever is drawn from the unobserved values below is redrawn with it
    private(set) var clock = 0.0

    // what's in the air right now
    @ObservationIgnored private(set) var tosses: [Toss] = []
    // volume taken since each side's last toss
    @ObservationIgnored private var owed = Flow()
    // the price the round began at
    @ObservationIgnored private var start: Double?
    @ObservationIgnored private var seen: Flow?
    // volume taken by each side, fading by half every 1.5s, and the slow average of their sum
    @ObservationIgnored private var buys = 0.0
    @ObservationIgnored private var sells = 0.0
    @ObservationIgnored private var usual = 0.0
    // how far the mid moves in a second on average, over about the last 30 samples
    @ObservationIgnored private var pace: Double?
    @ObservationIgnored private var samples = 0.0
    @ObservationIgnored private var sampled: (price: Double, at: Double)?

    func step(_ dt: Double, book: Book, flow: Flow) {
        guard let mid = book.mid, let spread = book.spread else { return }
        clock += dt

        let last = seen ?? flow
        seen = flow
        let fade = pow(0.5, dt / 1.5)
        buys = buys * fade + flow.buys - last.buys
        sells = sells * fade + flow.sells - last.sells
        // a plain average for the first minute, so the start isn't measured against zero
        usual += (buys + sells - usual) * (1 - exp(-dt / min(60, clock)))
        // an even market at its usual volume gives each side 0.2. the haggle starts at 0.25 a side
        // (about 2.5× the usual volume, two-sided) and is full at 0.75 (12×)
        buyPull = usual > 0 ? buys / (buys + 2 * usual) : 0
        sellPull = usual > 0 ? sells / (sells + 2 * usual) : 0
        haggle = max(0, min(1, (min(buyPull, sellPull) - 0.25) / 0.5))

        // one toss a side every 0.12s at most, carrying everything taken since the last one:
        // a busy market throws bigger things, not more of them
        owed.buys += flow.buys - last.buys
        owed.sells += flow.sells - last.sells
        tosses.removeAll { clock - $0.at > Arena.flight }
        if owed.buys > 0, !tosses.contains(where: { $0.side == .buy && clock - $0.at < 0.12 }) {
            tosses.append(Toss(side: .buy, at: clock, size: owed.buys / (owed.buys + usual)))
            owed.buys = 0
        }
        if owed.sells > 0, !tosses.contains(where: { $0.side == .sell && clock - $0.at < 0.12 }) {
            tosses.append(Toss(side: .sell, at: clock, size: owed.sells / (owed.sells + usual)))
            owed.sells = 0
        }

        guard let sample = sampled else {
            sampled = (mid, clock)
            return
        }
        if clock - sample.at >= 1 {
            samples = min(30, samples + 1)
            let move = abs(mid - sample.price)
            pace = pace.map { $0 + (move - $0) / samples } ?? move
            sampled = (mid, clock)
        }
        // four seconds' worth of ordinary movement, and never less than two spreads: a quiet market
        // gives a round every quarter minute or so, a sudden move wins several in a row
        guard let pace, let start else {
            start = mid
            return
        }
        let reach = max(4 * pace, 2 * spread)
        guard reach > 0 else { return }

        let target = max(-1, min(1, (mid - start) / reach))
        tilt += (target - tilt) * min(1, dt * 8)
        // the winner gets a moment to cheer before the next round can be taken
        guard abs(mid - start) >= reach, clock - wonAt > 0.9 else { return }
        let side: Side = mid > start ? .buy : .sell
        streak = side == winner ? streak + 1 : 1
        winner = side
        wonAt = clock
        self.start = mid
        if side == .buy { buyWins += 1 } else { sellWins += 1 }
    }
}

// the strip under the book's label: the buyer on the left, the seller on the right, the counter between them
struct ArenaView: View {
    let session: CoinSession
    let market: String
    let theme: Theme

    @AppStorage(Keys.arenaFighter) private var fighter = Fighter.merchant
    @AppStorage(Keys.arenaSound) private var sound = true
    @AppStorage(Keys.arenaVolume) private var volume = 0.5
    @State private var arena = Arena()

    var body: some View {
        let loud = sound ? volume : 0
        Canvas { context, size in draw(&context, size) }
            .frame(height: 72)
            .background(theme.colors.background.color)
            .overlay(alignment: .bottom) { theme.colors.border.color.frame(height: 1) }
            .explain(Hint(
                "The trade on this market, acted out. The buyer is on the left, the seller on the right. Every market buy is a coin the buyer throws over the counter, every market sell is goods the seller throws back; the bigger the thing, the more volume behind it against what's usual here. The scale on the counter is the price: it tips toward the buyer when the mid goes up and toward the seller when it goes down. A round is won when the price has moved about four seconds' worth of normal movement from where the round began; the numbers in the corners count rounds won since the book opened.",
                example: "Strong: big coins keep flying, the scale tips to the buyer and he takes round after round, the chime climbing. Effort and result agree. Warning: one side throws big and the scale stays level. His market orders are being absorbed by resting orders. Both leaning over the counter and arguing is heavy two-sided volume going nowhere, it usually ends with a fast move when one side gives up."
            ))
            .task(id: market) {
                arena = Arena()
                var last = ContinuousClock.now
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(33))
                    let now = ContinuousClock.now
                    let dt = (now - last) / .seconds(1)
                    last = now
                    // the book of the venue before this one can still be the one on show for a moment
                    guard let book = session.book.book, book.market == market else { continue }
                    // a market that hasn't traded since the tab opened has no flow yet, which is zero
                    arena.step(dt, book: book, flow: session.flows[market, default: Flow()])
                }
            }
            .onChange(of: arena.wonAt) {
                let buyer = arena.winner == .buy
                ArenaSound.shared.win(buyer: buyer, streak: arena.streak, force: buyer ? arena.buyPull : arena.sellPull, volume: loud)
            }
            .onChange(of: [arena.haggle, loud]) {
                ArenaSound.shared.haggle(arena.haggle, volume: loud)
            }
            .onDisappear { ArenaSound.shared.silence() }
    }

    private func draw(_ context: inout GraphicsContext, _ size: CGSize) {
        let colors = theme.colors
        let pixel = 3.0
        let ground = size.height - 8
        let centre = size.width / 2
        // from the middle of the counter to each one's hands
        let gap = min(90, size.width * 0.24)
        let sinceWin = arena.clock - arena.wonAt
        let cheering = sinceWin < 0.9

        context.fill(Path(CGRect(x: 0, y: ground, width: size.width, height: 1)), with: .color(colors.grid.color))

        // the counter, and on it the scale: a post, a beam that tips toward whoever moves the price, a pan each end
        let top = ground - 14
        context.fill(Path(CGRect(x: centre - 22, y: top, width: 44, height: 3)), with: .color(colors.muted.color))
        context.fill(Path(CGRect(x: centre - 18, y: top + 3, width: 2, height: 11)), with: .color(colors.muted.color.opacity(0.6)))
        context.fill(Path(CGRect(x: centre + 16, y: top + 3, width: 2, height: 11)), with: .color(colors.muted.color.opacity(0.6)))
        let pivot = CGPoint(x: centre, y: top - 20)
        context.fill(Path(CGRect(x: centre - 0.5, y: pivot.y, width: 1, height: 20)), with: .color(colors.accent.color))
        let angle = arena.tilt * 0.4
        var scale = Path()
        for (end, color) in [(-1.0, colors.buy.color), (1.0, colors.sell.color)] {
            // the buyer's end goes down as the price goes up
            let tip = CGPoint(x: pivot.x + end * 16 * cos(angle), y: pivot.y - end * 16 * sin(angle))
            scale.move(to: pivot)
            scale.addLine(to: tip)
            scale.move(to: tip)
            scale.addLine(to: CGPoint(x: tip.x, y: tip.y + 8))
            context.fill(Path(CGRect(x: tip.x - 4, y: tip.y + 8, width: 8, height: 2)), with: .color(color))
        }
        context.stroke(scale, with: .color(colors.accent.color), lineWidth: 1)

        // draws one of the two and returns where his hands are. everything is worked out for the
        // buyer, facing right; the seller is the same picture mirrored
        func stand(_ side: Side) -> CGPoint {
            let facing = side == .buy ? 1.0 : -1.0
            let won = cheering && arena.winner == side
            let lost = cheering && arena.winner != side
            // leans over the counter and shakes while they haggle, the loser of a round falls on his face and gets up
            let lean = arena.haggle * (0.25 + 0.06 * sin(arena.clock * 40 + facing))
            let angle = lean + (lost ? 1.2 * sin(.pi * sinceWin / 0.9) : 0)
            let hop = won ? 10 * abs(sin(.pi * sinceWin / 0.3)) : 0
            // the feet are under column 5, the hands 7 columns in front and 7.5 rows up
            let feet = CGPoint(x: centre - facing * (gap + 7 * pixel), y: ground - hop)
            let color = (side == .buy ? colors.buy : colors.sell).color

            var layer = context
            layer.translateBy(x: feet.x, y: feet.y)
            layer.scaleBy(x: facing, y: 1)
            layer.rotate(by: .radians(angle))
            for (row, line) in fighter.sprite.enumerated() {
                for (column, mark) in line.enumerated() where mark != " " {
                    layer.fill(
                        Path(CGRect(x: (Double(column) - 5) * pixel, y: (Double(row) - 16) * pixel, width: pixel, height: pixel)),
                        with: .color(mark == "+" ? colors.accent.color : mark == "-" ? color.opacity(0.55) : color)
                    )
                }
            }
            let hand = CGPoint(x: 7 * pixel, y: -7.5 * pixel)
            return CGPoint(
                x: feet.x + facing * (hand.x * cos(angle) - hand.y * sin(angle)),
                y: feet.y + hand.x * sin(angle) + hand.y * cos(angle)
            )
        }
        let buyerHands = stand(.buy)
        let sellerHands = stand(.sell)

        // what's in the air: round coins from the buyer, square sacks from the seller, in an arc over the scale
        for toss in arena.tosses {
            let progress = (arena.clock - toss.at) / Arena.flight
            let (from, to) = toss.side == .buy ? (buyerHands, sellerHands) : (sellerHands, buyerHands)
            let width = 3 + 5 * toss.size
            let box = CGRect(
                x: from.x + (to.x - from.x) * progress - width / 2,
                y: from.y + (to.y - from.y) * progress - 26 * 4 * progress * (1 - progress) - width / 2,
                width: width,
                height: width
            )
            if toss.side == .buy {
                context.fill(Path(ellipseIn: box), with: .color(colors.buy.color))
            } else {
                context.fill(Path(box), with: .color(colors.sell.color))
            }
        }

        context.draw(
            Text("\(arena.buyWins)").font(theme.mono(-1, weight: .medium)).foregroundStyle(colors.buy.color),
            at: CGPoint(x: 12, y: 12), anchor: .leading
        )
        context.draw(
            Text("\(arena.sellWins)").font(theme.mono(-1, weight: .medium)).foregroundStyle(colors.sell.color),
            at: CGPoint(x: size.width - 12, y: 12), anchor: .trailing
        )
    }
}
