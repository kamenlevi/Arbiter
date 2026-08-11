import Foundation

public struct CatalogGame: Codable, Sendable, Identifiable, Hashable {
    public var bggID: Int
    public var name: String
    public var yearPublished: Int?
    public var rank: Int

    public var id: Int { bggID }

    public var asGame: Game {
        Game(bggID: bggID, name: name, yearPublished: yearPublished)
    }

    public var displayName: String {
        yearPublished.map { "\(name) (\($0))" } ?? name
    }
}

/// The full BGG ranked-games list (~thousands of games), used for search
/// suggestions and by the index builder. Source: the daily rankings CSVs of
/// beefsack/bgg-ranking-historicals — the open substitute for BGG's
/// token-locked API. Cached locally for 30 days.
public enum GameCatalog {
    static var cachePath: URL {
        ArbiterConfig.dataDirectory.appendingPathComponent("bgg-rankings.csv")
    }

    static let cacheMaxAge: TimeInterval = 30 * 24 * 3600

    public static func loadOrFetch() async -> [CatalogGame] {
        if let attributes = try? FileManager.default.attributesOfItem(atPath: cachePath.path),
           let modified = attributes[.modificationDate] as? Date,
           Date().timeIntervalSince(modified) < cacheMaxAge,
           let csv = try? String(contentsOf: cachePath, encoding: .utf8) {
            return parse(csv: csv)
        }
        guard let csv = try? await fetchLatestCSV() else {
            // Stale cache still beats nothing.
            if let csv = try? String(contentsOf: cachePath, encoding: .utf8) { return parse(csv: csv) }
            return []
        }
        try? FileManager.default.createDirectory(at: ArbiterConfig.dataDirectory, withIntermediateDirectories: true)
        try? csv.write(to: cachePath, atomically: true, encoding: .utf8)
        return parse(csv: csv)
    }

    /// The dataset publishes one CSV per day; walk back from today.
    public static func fetchLatestCSV() async throws -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = TimeZone(identifier: "UTC")
        for daysBack in 0..<7 {
            let date = Date().addingTimeInterval(-Double(daysBack) * 86400)
            let url = URL(string: "https://raw.githubusercontent.com/beefsack/bgg-ranking-historicals/master/\(formatter.string(from: date)).csv")!
            if let (data, response) = try? await URLSession.shared.data(from: url),
               (response as? HTTPURLResponse)?.statusCode == 200,
               let text = String(data: data, encoding: .utf8) {
                return text
            }
        }
        throw ArbiterError.network("Couldn't fetch a recent BGG rankings CSV.")
    }

    /// CSV columns: ID,Name,Year,Rank,Average,Bayes average,Users rated,URL,Thumbnail
    public static func parse(csv: String) -> [CatalogGame] {
        var games: [CatalogGame] = []
        for line in csv.split(separator: "\n").dropFirst() {
            let fields = parseCSVLine(String(line))
            guard fields.count >= 4,
                  let id = Int(fields[0]),
                  let rank = Int(fields[3]) else { continue }
            games.append(CatalogGame(bggID: id, name: fields[1], yearPublished: Int(fields[2]), rank: rank))
        }
        games.sort { $0.rank < $1.rank }
        return games
    }

    public static func parseCSVLine(_ line: String) -> [String] {
        var fields: [String] = []
        var current = ""
        var inQuotes = false
        for character in line {
            switch character {
            case "\"":
                inQuotes.toggle()
            case "," where !inQuotes:
                fields.append(current)
                current = ""
            default:
                current.append(character)
            }
        }
        fields.append(current.trimmingCharacters(in: .whitespaces))
        return fields
    }

    /// Search suggestions: name-prefix matches first (best rank first), then
    /// word-prefix and substring matches, all rank-ordered.
    public static func suggest(_ query: String, in games: [CatalogGame], limit: Int = 8) -> [CatalogGame] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.count >= 2 else { return [] }

        var prefixMatches: [CatalogGame] = []
        var wordMatches: [CatalogGame] = []
        var substringMatches: [CatalogGame] = []

        for game in games { // games are rank-sorted already
            let name = game.name.lowercased()
            if name.hasPrefix(trimmed) {
                prefixMatches.append(game)
            } else if name.split(separator: " ").contains(where: { $0.hasPrefix(trimmed) }) {
                wordMatches.append(game)
            } else if name.contains(trimmed) {
                substringMatches.append(game)
            }
            if prefixMatches.count >= limit { break }
        }
        return Array((prefixMatches + wordMatches + substringMatches).prefix(limit))
    }
}
