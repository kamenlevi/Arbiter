import Foundation
import PDFKit

/// Finds and downloads official rulebook PDFs from the web.
///
/// Pipeline: DuckDuckGo search → candidate scoring (direct .pdf links, junk
/// domains excluded) → capped download → PDF magic-byte check → the trust gate:
/// the game's name must actually appear in the extracted text, or the file is
/// rejected. A curated verified-URL index for popular games layers on later.
public struct RulebookDiscovery: Sendable {
    /// Domains that never host a usable direct rulebook PDF.
    static let blockedDomains = [
        "boardgamegeek.com", // files section requires login
        "youtube.com", "reddit.com", "facebook.com", "instagram.com",
        "amazon.", "ebay.", "pinterest.", "tiktok.com", "scribd.com",
    ]

    static let maxDownloadBytes = 80 * 1024 * 1024

    public struct Candidate: Sendable {
        public var result: SearchResult
        public var score: Int
    }

    public struct DiscoveredRulebook: Sendable {
        /// Where the PDF came from (show this to the user — provenance matters).
        public var sourceURL: URL
        /// The downloaded file inside the session cache.
        public var localFile: URL
        public var pageCount: Int
    }

    let search: DDGSearchClient

    public init(search: DDGSearchClient = DDGSearchClient()) {
        self.search = search
    }

    /// Searches for the game's rulebook, downloads the best verified candidate
    /// into `directory`, and returns it. Returns nil when nothing verifiable is found.
    public func findAndDownloadRulebook(
        for game: Game,
        into directory: URL,
        onProgress: @Sendable (String) -> Void = { _ in }
    ) async throws -> DiscoveredRulebook? {
        let queries = [
            "\(game.name) rulebook pdf",
            "\(game.name) official rules pdf",
        ]

        var seen = Set<String>()
        var candidates: [Candidate] = []
        for query in queries {
            let results = (try? await search.search(query, count: 12)) ?? []
            for result in results {
                let key = result.url.absoluteString
                guard !seen.contains(key) else { continue }
                seen.insert(key)
                if let candidate = Self.score(result, game: game) {
                    candidates.append(candidate)
                }
            }
        }
        candidates.sort { $0.score > $1.score }

        guard !candidates.isEmpty else {
            onProgress("No promising rulebook links found.")
            return nil
        }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        for candidate in candidates.prefix(6) {
            let url = candidate.result.url
            onProgress("Trying \(url.host ?? url.absoluteString)…")
            guard let data = try? await download(url) else { continue }
            guard Self.looksLikePDF(data) else { continue }

            guard let document = PDFDocument(data: data), document.pageCount > 0 else { continue }
            let sampleText = Self.extractSample(from: document, maxPages: 6)
            guard Self.textMentionsGame(sampleText, game: game) else {
                onProgress("Rejected \(url.lastPathComponent): doesn't look like the \(game.name) rulebook.")
                continue
            }
            guard Self.looksEnglish(sampleText) else {
                onProgress("Rejected \(url.lastPathComponent): not in English.")
                continue
            }

            let fileName = Self.sanitizedFileName(for: game, from: url)
            let destination = directory.appendingPathComponent(fileName)
            try data.write(to: destination)
            return DiscoveredRulebook(sourceURL: url, localFile: destination, pageCount: document.pageCount)
        }

        onProgress("No candidate survived verification.")
        return nil
    }

    /// Downloads a rulebook already resolved by the curated index. Integrity is
    /// still checked: PDF magic bytes, the game-name gate, and the recorded
    /// checksum (a mismatch is reported but tolerated if the content gates pass,
    /// since publishers do re-upload revised rulebooks).
    public func downloadFromIndex(
        entry: RulebookIndexEntry,
        game: Game,
        into directory: URL,
        onProgress: @Sendable (String) -> Void = { _ in }
    ) async throws -> DiscoveredRulebook? {
        guard let url = URL(string: entry.url) else { return nil }
        onProgress("Curated index has this rulebook: \(url.host ?? entry.url)")
        guard let data = try? await download(url), Self.looksLikePDF(data) else {
            onProgress("Index URL no longer serves a PDF; falling back to web search.")
            return nil
        }
        if RulebookIndex.sha256Hex(of: data) != entry.sha256 {
            onProgress("Note: the file changed since it was indexed (publisher update?). Re-verifying…")
        }
        guard let document = PDFDocument(data: data), document.pageCount > 0,
              Self.textMentionsGame(Self.extractSample(from: document, maxPages: 6), game: game) else {
            onProgress("Index URL failed verification; falling back to web search.")
            return nil
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(Self.sanitizedFileName(for: game, from: url))
        try data.write(to: destination)
        return DiscoveredRulebook(sourceURL: url, localFile: destination, pageCount: document.pageCount)
    }

    // MARK: - Candidate scoring

    /// Nil means "not worth trying at all".
    static func score(_ result: SearchResult, game: Game) -> Candidate? {
        let urlString = result.url.absoluteString.lowercased()
        guard let host = result.url.host?.lowercased() else { return nil }
        if blockedDomains.contains(where: { host.contains($0) }) { return nil }

        var score = 0
        let isDirectPDF = result.url.path.lowercased().hasSuffix(".pdf")
        // v1 only follows direct PDF links; HTML pages that merely link to a
        // PDF are a later improvement.
        guard isDirectPDF else { return nil }
        score += 3

        if urlString.contains("rule") || urlString.contains("rulebook") { score += 2 }
        let titleLowered = result.title.lowercased()
        if titleLowered.contains("rulebook") || titleLowered.contains("rules") { score += 1 }

        let nameTokens = significantTokens(of: game.name)
        let inURL = nameTokens.filter { urlString.contains($0) }.count
        let inTitle = nameTokens.filter { titleLowered.contains($0) }.count
        score += min(inURL + inTitle, 3)

        return Candidate(result: result, score: score)
    }

    // MARK: - Verification

    static func looksLikePDF(_ data: Data) -> Bool {
        data.count > 4 && data.prefix(4) == Data("%PDF".utf8)
    }

    static func extractSample(from document: PDFDocument, maxPages: Int) -> String {
        var text = ""
        for index in 0..<min(document.pageCount, maxPages) {
            text += document.page(at: index)?.string ?? ""
            text += "\n"
        }
        return text
    }

    /// Cheap language gate: reject rulebooks that are mostly non-Latin script
    /// (translations hosted by regional shops pass the name check otherwise).
    static func looksEnglish(_ text: String) -> Bool {
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        guard letters.count > 200 else { return true } // too little text to judge
        let nonLatin = letters.filter { $0.value > 0x24F }.count
        return Double(nonLatin) / Double(letters.count) < 0.2
    }

    /// The downloaded PDF must mention the game by name in its opening pages.
    static func textMentionsGame(_ text: String, game: Game) -> Bool {
        let haystack = QuoteVerifier.normalize(text)
        let tokens = significantTokens(of: game.name)
        guard !tokens.isEmpty else { return false }
        let matched = tokens.filter { haystack.contains($0) }.count
        // Short names must match fully; longer names tolerate a missing token
        // (subtitles, editions).
        return tokens.count <= 2 ? matched == tokens.count : matched * 3 >= tokens.count * 2
    }

    static func significantTokens(of name: String) -> [String] {
        let stopWords: Set<String> = ["the", "of", "and", "a", "an", "game", "edition"]
        return TextIndex.tokenize(name).filter { !stopWords.contains($0) }
    }

    static func sanitizedFileName(for game: Game, from url: URL) -> String {
        let last = url.lastPathComponent
        if last.lowercased().hasSuffix(".pdf") && last.count > 4 { return last }
        let slug = significantTokens(of: game.name).joined(separator: "-")
        return "\(slug.isEmpty ? "rulebook" : slug)-rulebook.pdf"
    }

    // MARK: - Download

    func download(_ url: URL) async throws -> Data? {
        var request = URLRequest(url: url)
        request.setValue(DDGSearchClient.userAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 60
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        guard data.count <= Self.maxDownloadBytes else { return nil }
        return data
    }
}
