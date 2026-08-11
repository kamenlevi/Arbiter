import CryptoKit
import Foundation

/// One curated, pre-verified rulebook: game → official PDF URL + integrity info.
public struct RulebookIndexEntry: Codable, Sendable {
    public var bggID: Int
    public var name: String
    public var yearPublished: Int?
    public var rank: Int?
    public var url: String
    public var sha256: String
    public var pageCount: Int
    public var fetchedAt: Date

    public init(bggID: Int, name: String, yearPublished: Int?, rank: Int?,
                url: String, sha256: String, pageCount: Int, fetchedAt: Date) {
        self.bggID = bggID
        self.name = name
        self.yearPublished = yearPublished
        self.rank = rank
        self.url = url
        self.sha256 = sha256
        self.pageCount = pageCount
        self.fetchedAt = fetchedAt
    }
}

/// The curated rulebook index: popular games resolved to verified rulebook URLs
/// ahead of time, so sessions skip the live web search. Built by
/// `arbiter index-build`, shipped in the repo, refreshed from GitHub.
public struct RulebookIndex: Codable, Sendable {
    public var version: Int
    public var updatedAt: Date
    public var entries: [RulebookIndexEntry]
    /// BGG ids the builder tried and failed to resolve (so reruns skip them).
    /// Consumers ignore this.
    public var unresolved: [Int]

    public init(version: Int = 1, updatedAt: Date = Date(),
                entries: [RulebookIndexEntry] = [], unresolved: [Int] = []) {
        self.version = version
        self.updatedAt = updatedAt
        self.entries = entries
        self.unresolved = unresolved
    }

    public static let remoteURL = URL(string: "https://raw.githubusercontent.com/kamenlevi/Arbiter/main/data/rulebook-index.json")!

    static var cachePath: URL {
        ArbiterConfig.dataDirectory.appendingPathComponent("rulebook-index.json")
    }

    static let cacheMaxAge: TimeInterval = 7 * 24 * 3600

    static func decode(_ data: Data) throws -> RulebookIndex {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(RulebookIndex.self, from: data)
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    public static func load(from fileURL: URL) -> RulebookIndex? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? decode(data)
    }

    /// Cached-local-then-remote load. Never throws: a missing index just means
    /// falling back to live web search.
    public static func loadOrFetch() async -> RulebookIndex? {
        if let attributes = try? FileManager.default.attributesOfItem(atPath: cachePath.path),
           let modified = attributes[.modificationDate] as? Date,
           Date().timeIntervalSince(modified) < cacheMaxAge,
           let cached = load(from: cachePath) {
            return cached
        }
        var request = URLRequest(url: remoteURL)
        request.timeoutInterval = 15
        if let (data, response) = try? await URLSession.shared.data(for: request),
           (response as? HTTPURLResponse)?.statusCode == 200,
           let index = try? decode(data) {
            try? FileManager.default.createDirectory(at: ArbiterConfig.dataDirectory, withIntermediateDirectories: true)
            try? data.write(to: cachePath)
            return index
        }
        // Remote failed; a stale cache still beats nothing.
        return load(from: cachePath)
    }

    /// Match by BGG id when known, otherwise by normalized name (+ year when both have one).
    public func lookup(game: Game) -> RulebookIndexEntry? {
        if let id = game.bggID, let match = entries.first(where: { $0.bggID == id }) {
            return match
        }
        let wanted = Self.normalizedName(game.name)
        let byName = entries.filter { Self.normalizedName($0.name) == wanted }
        guard !byName.isEmpty else { return nil }
        if let year = game.yearPublished, let exact = byName.first(where: { $0.yearPublished == year }) {
            return exact
        }
        return byName.first
    }

    static func normalizedName(_ name: String) -> String {
        TextIndex.tokenize(name).joined(separator: " ")
    }

    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
