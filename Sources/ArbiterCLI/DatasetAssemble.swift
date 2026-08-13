import ArbiterKit
import ArgumentParser
import Foundation

/// Turns rulebooks into plain-text files an author (human or Claude) can read.
struct DatasetPrepare: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "dataset-prepare",
        abstract: "Download indexed rulebooks and write their text to ~/.arbiter/dataset/text/ for authoring."
    )

    @Option(name: .long, help: "Max games (0 = all indexed).")
    var maxGames: Int = 0

    @Option(name: .long, help: "Only games whose name contains this.")
    var game: String?

    func run() async throws {
        let base = URL(fileURLWithPath: ("~/.arbiter/dataset" as NSString).expandingTildeInPath, isDirectory: true)
        let textDirectory = base.appendingPathComponent("text", isDirectory: true)
        let rulebooksDirectory = base.appendingPathComponent("rulebooks", isDirectory: true)
        try FileManager.default.createDirectory(at: textDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rulebooksDirectory, withIntermediateDirectories: true)

        guard let index = RulebookIndex.load(from: URL(fileURLWithPath: "data/rulebook-index.json"))
            ?? RulebookIndex.load(from: ArbiterConfig.dataDirectory.appendingPathComponent("rulebook-index.json")) else {
            throw ValidationError("No rulebook index found.")
        }
        var entries = index.entries
        if let filter = game?.lowercased() {
            entries = entries.filter { $0.name.lowercased().contains(filter) }
        }
        if maxGames > 0 { entries = Array(entries.prefix(maxGames)) }

        let store = RulebookStore()
        var written = 0
        for entry in entries {
            let textPath = textDirectory.appendingPathComponent("\(entry.bggID).txt")
            if FileManager.default.fileExists(atPath: textPath.path) { written += 1; continue }

            let pdfPath = rulebooksDirectory.appendingPathComponent("\(entry.bggID).pdf")
            if !FileManager.default.fileExists(atPath: pdfPath.path) {
                guard let url = URL(string: entry.url),
                      let (data, response) = try? await URLSession.shared.data(from: url),
                      (response as? HTTPURLResponse)?.statusCode == 200,
                      data.prefix(4) == Data("%PDF".utf8) else {
                    Terminal.warn("✘ \(entry.name): download failed")
                    continue
                }
                try data.write(to: pdfPath)
            }
            guard let pages = try? store.extractPages(from: pdfPath) else {
                Terminal.warn("✘ \(entry.name): extraction failed")
                continue
            }
            var text = "GAME: \(entry.name) (\(entry.yearPublished.map(String.init) ?? "?")) | bggID: \(entry.bggID)\n\n"
            for page in pages {
                text += "=== page \(page.pageNumber) ===\n\(page.text)\n\n"
            }
            try text.write(to: textPath, atomically: true, encoding: .utf8)
            written += 1
            Terminal.success("✔ \(entry.name) → text/\(entry.bggID).txt (\(pages.count) pages)")
        }
        Terminal.info("\(written) game text file(s) ready in \(textDirectory.path)")
    }
}

/// Assembles authored Q&A files into verified training rows.
///
/// Authored format (one JSON per game at ~/.arbiter/dataset/authored/<bggID>.json):
/// {
///   "bggID": 266192, "name": "Wingspan", "yearPublished": 2019,
///   "rulings": [
///     {"question": "...", "verdict": "FOUND_IN_RULEBOOK", "answer": "...",
///      "quotes": [{"page": 4, "quote": "verbatim text"}], "notes": null},
///     {"question": "...", "verdict": "NOT_FOUND", "answer": null, "quotes": [], "notes": "..."}
///   ],
///   "teaching": [
///     {"question": "teach me the game", "answer": "markdown with [p. N] citations"}
///   ]
/// }
///
/// Every quote is mechanically verified against the rulebook text, and the
/// quoted evidence must actually appear in the excerpts the retrieval step
/// puts in the training input — rows that fail either gate are rejected.
struct DatasetAssemble: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "dataset-assemble",
        abstract: "Verify authored Q&A files and assemble them into training rows."
    )

    /// Wide-retrieval teaching context sized for the 4B student (~17k chars of
    /// material): one chunk from each cited page first, then top BM25 hits.
    static func studentTeachingMessage(question: String, game: Game, pages: [RulebookPage], citedPages: [Int]) -> String {
        let index = TextIndex(pages: pages)
        var chunks: [TextChunk] = []
        for page in citedPages.sorted() {
            if let chunk = index.chunks.first(where: { $0.pageNumber == page }) {
                chunks.append(chunk)
            }
        }
        for hit in index.search(question, topK: 20) where chunks.count < 14 {
            if !chunks.contains(where: { $0.pageNumber == hit.pageNumber && $0.text == hit.text }) {
                chunks.append(hit)
            }
        }
        let ordered = chunks.prefix(14).sorted { $0.pageNumber < $1.pageNumber }

        var material = ""
        for chunk in ordered {
            material += "=== \(chunk.documentName) — page \(chunk.pageNumber) ===\n\(chunk.text)\n\n"
        }
        return """
        Game: \(game.displayName)

        Complete rulebook text (most relevant sections):
        \(material)

        Request: \(question)

        Reminder: answer the request directly at the depth asked, use this game's actual terms and numbers, and cite pages inline as [p. N] (the page numbers from the === headers above) after the claims they support.
        """
    }

    struct AuthoredQuote: Codable {
        var page: Int
        var quote: String
    }

    struct AuthoredRuling: Codable {
        var question: String
        var verdict: String
        var answer: String?
        var quotes: [AuthoredQuote]
        var notes: String?
    }

    struct AuthoredTeaching: Codable {
        var question: String
        var answer: String
    }

    struct AuthoredGame: Codable {
        var bggID: Int
        var name: String
        var yearPublished: Int?
        var rulings: [AuthoredRuling]
        var teaching: [AuthoredTeaching]
    }

    func run() async throws {
        let base = URL(fileURLWithPath: ("~/.arbiter/dataset" as NSString).expandingTildeInPath, isDirectory: true)
        let authoredDirectory = base.appendingPathComponent("authored", isDirectory: true)
        let rowsDirectory = base.appendingPathComponent("rows", isDirectory: true)
        let rulebooksDirectory = base.appendingPathComponent("rulebooks", isDirectory: true)
        try FileManager.default.createDirectory(at: rowsDirectory, withIntermediateDirectories: true)

        let files = ((try? FileManager.default.contentsOfDirectory(at: authoredDirectory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else {
            throw ValidationError("No authored files in \(authoredDirectory.path).")
        }

        let store = RulebookStore()
        var totalRows = 0
        var totalRejected = 0

        for file in files {
            let authored: AuthoredGame
            do {
                authored = try JSONDecoder().decode(AuthoredGame.self, from: Data(contentsOf: file))
            } catch {
                Terminal.warn("✘ \(file.lastPathComponent): invalid JSON — \(error.localizedDescription)")
                continue
            }
            let pdfPath = rulebooksDirectory.appendingPathComponent("\(authored.bggID).pdf")
            guard let pages = try? store.extractPages(from: pdfPath) else {
                Terminal.warn("✘ \(authored.name): no rulebook at \(pdfPath.lastPathComponent) — run dataset-prepare.")
                continue
            }
            let game = Game(bggID: authored.bggID, name: authored.name, yearPublished: authored.yearPublished)
            let pagesByNumber = Dictionary(grouping: pages, by: \.pageNumber)
            let existingPages = Set(pages.map(\.pageNumber))

            var rows: [DatasetBuild.Row] = []
            var rejected: [String] = []

            for ruling in authored.rulings {
                guard let verdict = Verdict(rawValue: ruling.verdict) else {
                    rejected.append("\(ruling.question) — bad verdict '\(ruling.verdict)'")
                    continue
                }

                // Gate 1: every quote must verify verbatim on its claimed page
                // (neighbors tolerated, page corrected).
                var verifiedSources: [RulingSource] = []
                var quoteFailed = false
                for quote in ruling.quotes {
                    let candidates = [quote.page, quote.page - 1, quote.page + 1].flatMap { pagesByNumber[$0] ?? [] }
                    if let match = candidates.first(where: { QuoteVerifier.verify(quote: quote.quote, in: $0.text) })
                        ?? pages.first(where: { QuoteVerifier.verify(quote: quote.quote, in: $0.text) }) {
                        verifiedSources.append(RulingSource(kind: .rulebook, reference: match.documentName,
                                                            page: match.pageNumber, quote: quote.quote, verified: true))
                    } else {
                        quoteFailed = true
                        rejected.append("\(ruling.question) — quote failed verification: \"\(quote.quote.prefix(60))…\"")
                        break
                    }
                }
                if quoteFailed { continue }
                if (verdict == .foundInRulebook || verdict == .conflicting) && verifiedSources.isEmpty {
                    rejected.append("\(ruling.question) — found-verdict with no quotes")
                    continue
                }

                // Build the production input.
                let hits = Oracle.retrieve(question: ruling.question, pages: pages)
                let userMessage = Oracle.rulingUserMessage(question: ruling.question, game: game, hits: hits)

                // Gate 2: the quoted evidence must be present in the excerpts the
                // student will actually see, or the row teaches clairvoyance.
                if verdict == .foundInRulebook || verdict == .conflicting {
                    let excerptText = hits.map(\.text).joined(separator: "\n")
                    let allPresent = verifiedSources.allSatisfy { QuoteVerifier.verify(quote: $0.quote, in: excerptText) }
                    guard allPresent else {
                        rejected.append("\(ruling.question) — evidence not in retrieved excerpts (retrieval mismatch)")
                        continue
                    }
                }

                let finalRuling = Ruling(verdict: verdict, answer: ruling.answer, sources: verifiedSources, notes: ruling.notes)
                let target = try Oracle.canonicalModelJSON(for: finalRuling)
                rows.append(.init(messages: [
                    .init(role: "system", content: Oracle.rulingSystemPrompt),
                    .init(role: "user", content: userMessage),
                    .init(role: "assistant", content: target),
                ]))
            }

            for teaching in authored.teaching {
                let cited = Oracle.extractCitedPages(from: teaching.answer)
                let invalid = cited.filter { !existingPages.contains($0) }
                guard teaching.answer.count >= 500, !cited.isEmpty, invalid.isEmpty else {
                    rejected.append("\(teaching.question) — teaching gates failed (length \(teaching.answer.count), cited \(cited.count), invalid \(invalid))")
                    continue
                }
                // Student-sized context: full rulebooks blow the 4B's training
                // sequence budget, so teaching rows train on wide retrieval —
                // top-ranked chunks PLUS one chunk from every cited page, so the
                // answer never references material outside its own context.
                let userMessage = Self.studentTeachingMessage(question: teaching.question, game: game,
                                                              pages: pages, citedPages: cited)
                rows.append(.init(messages: [
                    .init(role: "system", content: Oracle.teachingSystemPromptPublic),
                    .init(role: "user", content: userMessage),
                    .init(role: "assistant", content: teaching.answer),
                ]))
            }

            let encoder = JSONEncoder()
            var fileData = Data()
            for row in rows {
                fileData.append(try encoder.encode(row))
                fileData.append(Data("\n".utf8))
            }
            // "-authored" suffix so curated teaching rows coexist with (never
            // overwrite) machine-generated ruling rows for the same game.
            try fileData.write(to: rowsDirectory.appendingPathComponent("\(authored.bggID)-authored.jsonl"))
            totalRows += rows.count
            totalRejected += rejected.count

            Terminal.success("✔ \(authored.name): \(rows.count) rows (\(rejected.count) rejected)")
            for reason in rejected {
                Terminal.warn("    ✘ \(reason)")
            }
        }

        // Reuse DatasetBuild's merge/split.
        var builder = DatasetBuild()
        builder.out = base.path
        try builder.mergeAndSplit(outDirectory: base, rowsDirectory: rowsDirectory,
                                  progress: DatasetBuild.Progress(doneBggIDs: [], rulingRows: totalRows, teachingRows: 0, rejected: totalRejected))
    }
}
