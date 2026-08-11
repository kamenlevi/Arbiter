import ArbiterKit
import ArgumentParser
import Foundation

/// Batch-builds the curated rulebook index by running the discovery pipeline
/// over the BGG top-N ranking. Throttled to stay polite to DuckDuckGo, and
/// resumable: already-resolved and known-failed games are skipped on rerun.
struct IndexBuild: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "index-build",
        abstract: "Build/extend the curated rulebook index from the BGG top-N ranking (maintainer tool)."
    )

    @Option(name: .long, help: "How many top-ranked games to cover.")
    var top: Int = 25

    @Option(name: .long, help: "Output index file.")
    var out: String = "data/rulebook-index.json"

    @Option(name: .long, help: "Rankings CSV (path or URL). Default: latest from beefsack/bgg-ranking-historicals.")
    var rankings: String?

    @Option(name: .long, help: "Seconds to sleep between games (DDG politeness).")
    var throttle: Double = 6

    @Flag(name: .long, help: "Retry games previously recorded as unresolved.")
    var retryFailed = false

    func run() async throws {
        let games = try await loadRankings(limit: top)
        Terminal.info("Rankings loaded: top \(games.count) games.")

        let outURL = URL(fileURLWithPath: (out as NSString).expandingTildeInPath)
        var index = RulebookIndex.load(from: outURL) ?? RulebookIndex()
        if retryFailed { index.unresolved = [] }

        let resolvedIDs = Set(index.entries.map(\.bggID))
        let failedIDs = Set(index.unresolved)
        let discovery = RulebookDiscovery()
        let workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("arbiter-index-build", isDirectory: true)

        var built = 0
        var failed = 0
        var skipped = 0

        for (rank, game) in games {
            guard let bggID = game.bggID else { continue }
            if resolvedIDs.contains(bggID) || failedIDs.contains(bggID) {
                skipped += 1
                continue
            }

            print("[\(rank)] \(game.displayName)…")
            let discovered = try? await discovery.findAndDownloadRulebook(
                for: game,
                into: workDirectory,
                onProgress: { message in Terminal.info("    \(message)") }
            )

            if let discovered, let data = try? Data(contentsOf: discovered.localFile) {
                index.entries.append(RulebookIndexEntry(
                    bggID: bggID,
                    name: game.name,
                    yearPublished: game.yearPublished,
                    rank: rank,
                    url: discovered.sourceURL.absoluteString,
                    sha256: RulebookIndex.sha256Hex(of: data),
                    pageCount: discovered.pageCount,
                    fetchedAt: Date()
                ))
                built += 1
                Terminal.success("    ✔ \(discovered.sourceURL.host ?? "") (\(discovered.pageCount) pages)")
                try? FileManager.default.removeItem(at: discovered.localFile)
            } else {
                index.unresolved.append(bggID)
                failed += 1
                Terminal.warn("    ✘ no verifiable rulebook found")
            }

            index.updatedAt = Date()
            index.entries.sort { ($0.rank ?? .max) < ($1.rank ?? .max) }
            try FileManager.default.createDirectory(
                at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try index.encoded().write(to: outURL)

            try? await Task.sleep(nanoseconds: UInt64((throttle + Double.random(in: 0...2)) * 1_000_000_000))
        }

        try? FileManager.default.removeItem(at: workDirectory)
        Terminal.success("Done. \(built) new, \(failed) failed, \(skipped) already handled. Index now has \(index.entries.count) rulebooks (\(index.unresolved.count) unresolved).")
    }

    // MARK: - Rankings

    /// Returns (rank, game) pairs for the top N ranked games.
    func loadRankings(limit: Int) async throws -> [(Int, Game)] {
        let csv: String
        if let rankings {
            if rankings.hasPrefix("http") {
                let (data, _) = try await URLSession.shared.data(from: URL(string: rankings)!)
                csv = String(data: data, encoding: .utf8) ?? ""
            } else {
                csv = try String(contentsOfFile: (rankings as NSString).expandingTildeInPath, encoding: .utf8)
            }
        } else {
            csv = try await GameCatalog.fetchLatestCSV()
        }
        return GameCatalog.parse(csv: csv).prefix(limit).map { ($0.rank, $0.asGame) }
    }
}
