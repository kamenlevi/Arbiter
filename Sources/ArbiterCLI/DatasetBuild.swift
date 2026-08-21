import ArbiterKit
import ArgumentParser
import Foundation

/// Manufactures the fine-tune dataset through the real pipeline: the teacher
/// model generates questions per game, answers them under the production
/// contracts, and ONLY examples that survive mechanical verification become
/// training rows — in the exact input/output format the student will serve.
struct DatasetBuild: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "dataset-build",
        abstract: "Generate fine-tune training data from indexed rulebooks (maintainer tool)."
    )

    @Option(name: .long, help: "Output directory.")
    var out: String = "~/.arbiter/dataset"

    @Option(name: .long, help: "Only games whose name contains this (case-insensitive) — for pilots.")
    var game: String?

    @Option(name: .long, help: "Max games to process this run (0 = all).")
    var maxGames: Int = 0

    @Flag(name: .long, help: "Tiny per-game counts to validate plumbing cheaply.")
    var pilot = false

    @Option(name: .long, help: "Teacher provider override: anthropic | lmstudio (default: the configured provider).")
    var teacher: String?

    @Flag(name: .customLong("rulings-only"), help: "Skip teaching entirely.")
    var rulingsOnly = false

    @Flag(name: .customLong("draft-teaching"), help: "Teaching answers become DRAFTS in dataset/drafts/ (plus a per-game mechanics brief) for later curation, instead of dataset rows.")
    var draftTeaching = false

    // Per-game question counts (full run).
    var lookupCount: Int { pilot ? 3 : 12 }
    var edgeCaseCount: Int { pilot ? 2 : 10 }
    var unanswerableCount: Int { pilot ? 2 : 6 }
    var teachingCount: Int { pilot ? 2 : 6 }

    struct QuestionSet: Codable {
        var lookups: [String]
        var edge_cases: [String]
        var unanswerable: [String]
        var teaching: [String]
    }

    struct Row: Codable {
        struct Message: Codable {
            var role: String
            var content: String
        }
        var messages: [Message]
    }

    struct Progress: Codable {
        var doneBggIDs: [Int] = []
        var rulingRows = 0
        var teachingRows = 0
        var rejected = 0
    }

    func run() async throws {
        let outDirectory = URL(fileURLWithPath: (out as NSString).expandingTildeInPath, isDirectory: true)
        let rowsDirectory = outDirectory.appendingPathComponent("rows", isDirectory: true)
        let rulebooksDirectory = outDirectory.appendingPathComponent("rulebooks", isDirectory: true)
        for directory in [outDirectory, rowsDirectory, rulebooksDirectory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let progressPath = outDirectory.appendingPathComponent("progress.json")
        var progress = (try? JSONDecoder().decode(Progress.self, from: Data(contentsOf: progressPath))) ?? Progress()

        var config = ArbiterConfig.load()
        if let teacher {
            guard let choice = ArbiterConfig.ProviderChoice(rawValue: teacher) else {
                throw ValidationError("Unknown teacher '\(teacher)'. Use 'anthropic' or 'lmstudio'.")
            }
            config.provider = choice // this run only; the app config is untouched
        }
        let provider = try config.makeProvider()
        Terminal.info("Teacher: \(provider.name)\(provider.name == "anthropic" ? " (\(config.anthropic.model))" : "")")
        if provider.name != "anthropic" {
            Terminal.warn("Teacher is the local model — fine for plumbing tests; use the Anthropic provider for the real dataset.")
        }

        // Games come from the curated index (repo copy preferred).
        let indexURL = URL(fileURLWithPath: "data/rulebook-index.json")
        guard let index = RulebookIndex.load(from: indexURL) ?? RulebookIndex.load(from: ArbiterConfig.dataDirectory.appendingPathComponent("rulebook-index.json")) else {
            throw ValidationError("No rulebook index found. Run 'arbiter index-build' first.")
        }

        var entries = index.entries
        if let filter = game?.lowercased() {
            entries = entries.filter { $0.name.lowercased().contains(filter) }
        }
        entries = entries.filter { !progress.doneBggIDs.contains($0.bggID) }
        // Never clobber curated work: skip games that already have assembled
        // rows or hand-authored files.
        let authoredDirectory = outDirectory.appendingPathComponent("authored", isDirectory: true)
        entries = entries.filter { entry in
            !FileManager.default.fileExists(atPath: rowsDirectory.appendingPathComponent("\(entry.bggID).jsonl").path)
                && !FileManager.default.fileExists(atPath: authoredDirectory.appendingPathComponent("\(entry.bggID).json").path)
        }
        if maxGames > 0 { entries = Array(entries.prefix(maxGames)) }
        guard !entries.isEmpty else {
            Terminal.success("Nothing to do — all matching games already processed.")
            try mergeAndSplit(outDirectory: outDirectory, rowsDirectory: rowsDirectory, progress: progress)
            return
        }
        Terminal.info("Games this run: \(entries.count)")

        let oracle = Oracle(provider: provider)
        let store = RulebookStore()

        for entry in entries {
            let gameLabel = "\(entry.name) (bgg \(entry.bggID))"
            Terminal.info("=== \(gameLabel)")

            // 1. Rulebook text (download from the verified index URL if needed).
            let pdfPath = rulebooksDirectory.appendingPathComponent("\(entry.bggID).pdf")
            if !FileManager.default.fileExists(atPath: pdfPath.path) {
                guard let url = URL(string: entry.url),
                      let (data, response) = try? await URLSession.shared.data(from: url),
                      (response as? HTTPURLResponse)?.statusCode == 200,
                      data.prefix(4) == Data("%PDF".utf8) else {
                    Terminal.warn("  Couldn't download rulebook; skipping game.")
                    progress.doneBggIDs.append(entry.bggID)
                    try save(progress, to: progressPath)
                    continue
                }
                try data.write(to: pdfPath)
            }
            guard let pages = try? store.extractPages(from: pdfPath), !pages.isEmpty else {
                Terminal.warn("  Rulebook text extraction failed; skipping game.")
                progress.doneBggIDs.append(entry.bggID)
                try save(progress, to: progressPath)
                continue
            }
            let gameModel = Game(bggID: entry.bggID, name: entry.name, yearPublished: entry.yearPublished)

            // 2. Teacher generates the question set.
            guard let questions = try? await generateQuestions(for: gameModel, pages: pages, provider: provider) else {
                Terminal.warn("  Question generation failed; skipping game.")
                continue // retryable next run: not marked done
            }
            Terminal.info("  Questions: \(questions.lookups.count) lookups, \(questions.edge_cases.count) edge cases, \(questions.unanswerable.count) unanswerable, \(questions.teaching.count) teaching")

            var rows: [Row] = []
            var rejected = 0

            // 3. Ruling rows — answer, verify, keep only what survives.
            for (question, expectAnswerable) in (questions.lookups + questions.edge_cases).map({ ($0, true) })
                + questions.unanswerable.map({ ($0, false) }) {
                let hits = Oracle.retrieve(question: question, pages: pages)
                guard !hits.isEmpty || !expectAnswerable else { rejected += 1; continue }
                let userMessage = Oracle.rulingUserMessage(question: question, game: gameModel, hits: hits)
                do {
                    let outcome = try await oracle.ask(question: question, game: gameModel, pages: pages, audit: false)
                    let ruling = outcome.ruling
                    let acceptable: Bool
                    if expectAnswerable {
                        acceptable = (ruling.verdict == .foundInRulebook || ruling.verdict == .conflicting)
                            && ruling.sources.contains(where: \.verified)
                    } else {
                        acceptable = ruling.verdict == .notFound
                    }
                    guard acceptable else { rejected += 1; continue }
                    let target = try Oracle.canonicalModelJSON(for: ruling)
                    rows.append(Row(messages: [
                        .init(role: "system", content: Oracle.rulingSystemPrompt),
                        .init(role: "user", content: userMessage),
                        .init(role: "assistant", content: target),
                    ]))
                } catch {
                    rejected += 1
                }
            }

            // 4. Teaching — either full gated rows, drafts for curation, or skipped.
            if draftTeaching && !rulingsOnly {
                var drafts: [TeachingDraft] = []
                for question in questions.teaching {
                    guard let outcome = try? await oracle.teach(question: question, game: gameModel, pages: pages) else { continue }
                    drafts.append(TeachingDraft(
                        question: question,
                        draft: outcome.text,
                        citedPages: outcome.citedPages,
                        invalidCitations: outcome.invalidCitations,
                        characterCount: outcome.text.count
                    ))
                }
                // A mechanics brief to orient the curator without re-reading the book.
                let brief = (try? await generateBrief(for: gameModel, pages: pages, provider: provider)) ?? ""
                let draftsDirectory = outDirectory.appendingPathComponent("drafts", isDirectory: true)
                try FileManager.default.createDirectory(at: draftsDirectory, withIntermediateDirectories: true)
                let draftFile = GameDrafts(bggID: entry.bggID, name: entry.name, yearPublished: entry.yearPublished,
                                           brief: brief, teaching: drafts)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(draftFile).write(to: draftsDirectory.appendingPathComponent("\(entry.bggID).json"))
                Terminal.info("  \(drafts.count) teaching draft(s) + brief → drafts/\(entry.bggID).json")
            } else if !rulingsOnly {
                for question in questions.teaching {
                    let (userMessage, _) = Oracle.teachingUserMessage(question: question, game: gameModel, pages: pages)
                    do {
                        let outcome = try await oracle.teach(question: question, game: gameModel, pages: pages)
                        guard outcome.text.count >= 600,
                              !outcome.citedPages.isEmpty,
                              outcome.invalidCitations.isEmpty else { rejected += 1; continue }
                        rows.append(Row(messages: [
                            .init(role: "system", content: Oracle.teachingSystemPromptPublic),
                            .init(role: "user", content: userMessage),
                            .init(role: "assistant", content: outcome.text),
                        ]))
                    } catch {
                        rejected += 1
                    }
                }
            }

            // 5. Persist per-game rows; mark done.
            let encoder = JSONEncoder()
            var fileData = Data()
            for row in rows {
                fileData.append(try encoder.encode(row))
                fileData.append(Data("\n".utf8))
            }
            try fileData.write(to: rowsDirectory.appendingPathComponent("\(entry.bggID).jsonl"))

            let teachingRowCount = rows.filter { $0.messages.first?.content == Oracle.teachingSystemPromptPublic }.count
            progress.doneBggIDs.append(entry.bggID)
            progress.rulingRows += rows.count - teachingRowCount
            progress.teachingRows += teachingRowCount
            progress.rejected += rejected
            try save(progress, to: progressPath)
            Terminal.success("  Kept \(rows.count) rows (\(rejected) rejected by verification). Totals: \(progress.rulingRows) ruling / \(progress.teachingRows) teaching.")
        }

        try mergeAndSplit(outDirectory: outDirectory, rowsDirectory: rowsDirectory, progress: progress)
    }

    struct TeachingDraft: Codable {
        var question: String
        var draft: String
        var citedPages: [Int]
        var invalidCitations: [Int]
        var characterCount: Int
    }

    struct GameDrafts: Codable {
        var bggID: Int
        var name: String
        var yearPublished: Int?
        var brief: String
        var teaching: [TeachingDraft]
    }

    static let briefSystemPrompt = """
    You write orientation briefs about board game rulebooks for an editor who will polish rules explanations without re-reading the whole book. Be dense and factual.
    """

    func generateBrief(for game: Game, pages: [RulebookPage], provider: LLMProvider) async throws -> String {
        var material = ""
        for page in pages {
            material += "=== page \(page.pageNumber) ===\n\(page.text)\n\n"
            if material.count > 150_000 { break }
        }
        let userMessage = """
        Game: \(game.displayName)

        Rulebook:
        \(material)

        Write a 250-400 word brief: core loop in 2-3 sentences, the key mechanics with their exact game terms and important numbers, the most rules-dense/confusing areas, and a topic → page map (e.g. "setup: p. 2-3, combat: p. 7"). Plain text.
        """
        return try await provider.complete(system: Self.briefSystemPrompt,
                                           messages: [ChatMessage(role: "user", content: userMessage)])
    }

    // MARK: - Question generation

    static let questionGenSystemPrompt = """
    You create training questions for a board game rules assistant, based on a rulebook you are given. Questions must sound like real players at the table — short, natural, specific to THIS game (use its actual component and action names).

    Respond with a single JSON object, no markdown fences:
    {"lookups": [...], "edge_cases": [...], "unanswerable": [...], "teaching": [...]}

    - "lookups": questions answered directly by a single passage (costs, limits, sequencing, what a component does).
    - "edge_cases": tricky interactions of two or more rules that the rulebook does resolve.
    - "unanswerable": plausible questions this rulebook does NOT answer (component trivia beyond the rules, designer intent, situations the book is silent on). They must sound just as natural.
    - "teaching": broad asks at different depths — a full teach-me-the-game, setup only, one mechanism explained deeply, scoring, a two-minute overview, and a "go deeper on X" style follow-up.
    """

    func generateQuestions(for game: Game, pages: [RulebookPage], provider: LLMProvider) async throws -> QuestionSet {
        var material = ""
        for page in pages {
            material += "=== page \(page.pageNumber) ===\n\(page.text)\n\n"
            if material.count > 150_000 { break }
        }
        let userMessage = """
        Game: \(game.displayName)

        Rulebook:
        \(material)

        Generate exactly \(lookupCount) lookups, \(edgeCaseCount) edge_cases, \(unanswerableCount) unanswerable, \(teachingCount) teaching.
        """
        let raw = try await provider.complete(system: Self.questionGenSystemPrompt,
                                              messages: [ChatMessage(role: "user", content: userMessage)])
        guard let start = raw.firstIndex(of: "{"), let end = raw.lastIndex(of: "}"), start < end,
              let data = String(raw[start...end]).data(using: .utf8) else {
            throw ArbiterError.llmResponseUnparseable("Question set was not JSON.")
        }
        return try JSONDecoder().decode(QuestionSet.self, from: data)
    }

    // MARK: - Merge & split

    func mergeAndSplit(outDirectory: URL, rowsDirectory: URL, progress: Progress) throws {
        let files = (try? FileManager.default.contentsOfDirectory(at: rowsDirectory, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "jsonl" } ?? []
        var lines: [String] = []
        for file in files {
            let content = try String(contentsOf: file, encoding: .utf8)
            lines += content.split(separator: "\n").map(String.init)
        }
        guard !lines.isEmpty else { return }

        // Deterministic shuffle so reruns produce the same split.
        var generator = SeededGenerator(seed: 42)
        lines.shuffle(using: &generator)
        let validCount = min(max(lines.count / 20, 4), lines.count / 4 + 1)
        let valid = lines.prefix(validCount)
        let train = lines.dropFirst(validCount)

        try train.joined(separator: "\n").appending("\n")
            .write(to: outDirectory.appendingPathComponent("train.jsonl"), atomically: true, encoding: .utf8)
        try valid.joined(separator: "\n").appending("\n")
            .write(to: outDirectory.appendingPathComponent("valid.jsonl"), atomically: true, encoding: .utf8)
        Terminal.success("Dataset: \(train.count) train / \(valid.count) valid rows → \(outDirectory.path)")
        Terminal.info("Totals so far: \(progress.rulingRows) ruling rows, \(progress.teachingRows) teaching rows, \(progress.rejected) rejected by verification.")
    }

    func save(_ progress: Progress, to url: URL) throws {
        try JSONEncoder().encode(progress).write(to: url)
    }

    struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
    }
}
