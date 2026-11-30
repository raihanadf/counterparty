import Foundation

// one market's bar from aggr's history api, volumes in usd like aggr stores them
public struct HistoryBar: Sendable, Codable {
    public struct Price: Sendable, Codable {
        public let open: Double
        public let high: Double
        public let low: Double
        public let close: Double
    }

    // bar start, unix seconds
    public let time: Int
    public let market: String
    // nil when the market traded nothing in the bar and only had liquidations
    public let price: Price?
    public let vbuy: Double
    public let vsell: Double
    public let lbuy: Double
    public let lsell: Double
}

private struct HistoryResponse: Decodable {
    let format: String
    let columns: [String: Int]
    let results: [JSON]
}

struct HistoryError: LocalizedError {
    let errorDescription: String?
}

// aggr answered 429, it was asked too often. `until` is when it says it answers again,
// nil when it didn't say
public struct HistoryBusy: Error {
    public let until: Date?
}

// the bars of a coin's last load, kept on disk. closed bars never change, so the next launch shows
// them at once and only asks aggr for what came after. one file per coin and timeframe
private struct HistoryFile: Codable {
    // the markets the bars were asked for, a coin that gained or lost a perp starts over
    let markets: [String]
    let bars: [HistoryBar]
}

private func historyFile(_ coin: String, _ timeframe: Int) -> URL {
    URL.cachesDirectory.appending(path: "Counterparty/history/\(coin)-\(timeframe).json")
}

// nil when nothing readable is kept for these markets, the load then asks aggr for everything
public func readHistory(coin: String, timeframe: Int, markets: [String]) async -> [HistoryBar]? {
    guard let data = try? Data(contentsOf: historyFile(coin, timeframe)),
          let file = try? JSONDecoder().decode(HistoryFile.self, from: data),
          file.markets == markets else { return nil }
    return file.bars
}

public func writeHistory(_ bars: [HistoryBar], coin: String, timeframe: Int, markets: [String]) async throws {
    let file = historyFile(coin, timeframe)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder().encode(HistoryFile(markets: markets, bars: bars)).write(to: file, options: .atomic)
}

// whether the kept bars were written less than `window` seconds ago, recent enough to pick up from
public func historyKept(coin: String, timeframe: Int, within window: Int) -> Bool {
    guard let written = try? historyFile(coin, timeframe).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else {
        return false
    }
    return Date.now.timeIntervalSince(written) < Double(window)
}

// the start of the bar a moment falls in, unix seconds. weeks start on monday 00:00 utc like every exchange's,
// the epoch was a thursday so they sit four days off a plain multiple
public func barStart(_ time: Int, timeframe: Int) -> Int {
    let shift = timeframe == 604800 ? 345600 : 0
    return time - (time - shift) % timeframe
}

// same request aggr's chart makes: /historical/{from ms}/{to ms}/{timeframe ms}/{markets joined by +}.
// aggr has no weekly bars, so a week is asked for as its days, which land in the same weekly bar
public func fetchHistory(markets: [String], timeframe: Int, from: Date, to: Date) async throws -> [HistoryBar] {
    let joined = markets.joined(separator: "+").addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_.")))!
    let asked = min(timeframe, 86400)
    let url = URL(string: "https://api.aggr.trade/historical/\(Int(from.timeIntervalSince1970 * 1000))/\(Int(to.timeIntervalSince1970 * 1000))/\(asked * 1000)/\(joined)")!
    let (data, response) = try await URLSession.shared.data(from: url)
    if let http = response as? HTTPURLResponse, http.statusCode == 429 {
        // unix seconds
        let reset = http.value(forHTTPHeaderField: "x-ratelimit-reset").flatMap(Double.init)
        throw HistoryBusy(until: reset.map { Date(timeIntervalSince1970: $0) })
    }
    if let http = response as? HTTPURLResponse, http.statusCode != 200 {
        throw HistoryError(errorDescription: "history answered \(http.statusCode): \(String(decoding: data, as: UTF8.self))")
    }
    let history = try JSONDecoder().decode(HistoryResponse.self, from: data)
    guard history.format == "point" else { throw HistoryError(errorDescription: "history came in format \(history.format)") }

    return try history.results.map { row in
        // closed bars are arrays in seconds, the pending bar of each market is an object in milliseconds
        let pending = row["market"] != nil
        let field = { (name: String) -> JSON? in
            pending ? row[name] : history.columns[name].flatMap { row[$0] }
        }
        guard let time = field("time")?.number, let market = field("market")?.string else {
            throw HistoryError(errorDescription: "history row without time or market: \(row)")
        }
        var price: HistoryBar.Price?
        if let open = field("open")?.number, let high = field("high")?.number,
           let low = field("low")?.number, let close = field("close")?.number {
            price = HistoryBar.Price(open: open, high: high, low: low, close: close)
        }
        let seconds = Int(pending ? time / 1000 : time)
        return HistoryBar(
            time: barStart(seconds, timeframe: timeframe),
            market: market,
            price: price,
            // empty volume and liquidation columns come as null
            vbuy: field("vbuy")?.number ?? 0,
            vsell: field("vsell")?.number ?? 0,
            lbuy: field("lbuy")?.number ?? 0,
            lsell: field("lsell")?.number ?? 0
        )
    }
}
