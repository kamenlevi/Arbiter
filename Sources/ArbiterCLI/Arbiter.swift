import ArgumentParser
import ArbiterKit
import Foundation

@main
struct Arbiter: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "arbiter",
        abstract: "A board game rules judge. Ask a rules question, get a cited, verified answer.",
        version: "0.1.0",
        subcommands: [New.self, Ask.self, Retrieve.self, Fetch.self, AddPDF.self, AddPhotos.self, Sessions.self, Use.self, Config.self, IndexBuild.self, DatasetBuild.self, DatasetPrepare.self, DatasetAssemble.self],
        defaultSubcommand: Ask.self
    )
}

// MARK: - arbiter new

struct New: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Start a session for the game you're playing (looks it up on BoardGameGeek)."
    )

    @Argument(parsing: .remaining, help: "Name of the game, e.g. 'wingspan'.")
    var gameName: [String]

    @Option(name: .long, help: "Pick the nth search result instead of the best match (1-based).")
    var pick: Int?

    @Flag(name: .customLong("no-fetch"), help: "Skip the automatic online rulebook search.")
    var noFetch = false

    func run() async throws {
        let query = gameName.joined(separator: " ")
        guard !query.isEmpty else {
            throw ValidationError("Give me a game name: arbiter new wingspan")
        }

        Terminal.info("Searching BoardGameGeek for '\(query)'…")
        let matches: [Game]
        do {
            matches = try await BGGClient(token: ArbiterConfig.load().resolvedBGGToken).search(name: query)
        } catch {
            // BGG being unreachable (or unauthorized) shouldn't block a game night.
            let session = try SessionStore().createSession(game: Game(bggID: nil, name: query, yearPublished: nil))
            Terminal.warn("BGG lookup failed: \(error.localizedDescription)")
            Terminal.warn("Created session '\(session.id)' without BGG metadata.")
            if !noFetch { await Fetcher.autoFetch(sessionID: session.id) }
            return
        }
        guard !matches.isEmpty else {
            // Still allow an offline/unknown game: create the session anyway.
            let session = try SessionStore().createSession(game: Game(bggID: nil, name: query, yearPublished: nil))
            Terminal.warn("No BGG match found. Created session '\(session.id)' anyway — attach a rulebook with 'arbiter add-pdf <file>'.")
            return
        }

        let choiceIndex = (pick.map { $0 - 1 }) ?? 0
        guard matches.indices.contains(choiceIndex) else {
            throw ValidationError("--pick \(pick ?? 0) is out of range; only \(matches.count) results.")
        }
        let game = matches[choiceIndex]
        let session = try SessionStore().createSession(game: game)

        Terminal.success("Session '\(session.id)' started for \(game.displayName).")
        if matches.count > 1, pick == nil {
            let alternatives = matches.dropFirst().prefix(4)
                .enumerated()
                .map { "  \($0.offset + 2). \($0.element.displayName)" }
                .joined(separator: "\n")
            print("Other matches (rerun with --pick N if I chose wrong):\n\(alternatives)")
        }

        if noFetch {
            print("Next: 'arbiter fetch' to find the rulebook online, or 'arbiter add-pdf <file.pdf>'.")
        } else {
            await Fetcher.autoFetch(sessionID: session.id)
        }
    }
}

/// Shared rulebook-discovery flow used by `new` and `fetch`.
enum Fetcher {
    static func autoFetch(sessionID: String) async {
        do {
            try await fetch(sessionID: sessionID)
        } catch {
            Terminal.warn("Rulebook search failed: \(error.localizedDescription)")
            Terminal.warn("You can attach one manually: arbiter add-pdf <file.pdf>")
        }
    }

    static func fetch(sessionID: String) async throws {
        let store = SessionStore()
        guard var session = store.findSession(sessionID) else {
            throw ValidationError("No session matching '\(sessionID)'.")
        }

        let rulebooks = RulebookStore()
        let directory = rulebooks.cacheDirectory(forSession: session.id)
        let discovery = RulebookDiscovery()
        var discovered: RulebookDiscovery.DiscoveredRulebook?

        // Curated index first: pre-verified URL, no search roulette.
        if let index = await RulebookIndex.loadOrFetch(), let entry = index.lookup(game: session.game) {
            discovered = try await discovery.downloadFromIndex(
                entry: entry,
                game: session.game,
                into: directory,
                onProgress: { message in Terminal.info("  \(message)") }
            )
        }

        if discovered == nil {
            Terminal.info("Searching the web for the \(session.game.name) rulebook…")
            discovered = try await discovery.findAndDownloadRulebook(
                for: session.game,
                into: directory,
                onProgress: { message in Terminal.info("  \(message)") }
            )
        }

        guard let discovered else {
            Terminal.warn("Couldn't find a verifiable rulebook PDF online for '\(session.game.name)'.")
            Terminal.warn("Attach one manually with 'arbiter add-pdf <file.pdf>'.")
            return
        }

        let pages = try rulebooks.extractPages(from: discovered.localFile)
        if !session.pdfPaths.contains(discovered.localFile.path) {
            session.pdfPaths.append(discovered.localFile.path)
            try store.update(session)
        }
        Terminal.success("Downloaded and indexed \(discovered.localFile.lastPathComponent) (\(pages.count) pages).")
        print("Source: \(discovered.sourceURL.absoluteString)")
        print("Ready: arbiter ask \"<your question>\"")
    }
}


// MARK: - arbiter retrieve

/// Retrieval without the model. When an answer is wrong, this says whether the
/// rule ever reached the model at all — a retrieval miss and a reasoning miss
/// look identical from the outside and need opposite fixes.
struct Retrieve: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Show which rulebook passages a question retrieves, without asking the model."
    )

    @Argument(parsing: .remaining, help: "The rules question.")
    var question: [String]

    @Option(name: .long, help: "Session id (defaults to the current session).")
    var session: String?

    @Option(name: .long, help: "How many passages to show.")
    var topK: Int = 8

    @Flag(name: .long, help: "Print the full text of each passage.")
    var full = false

    @Flag(name: .long, help: "Show the closest sentences (what a dead end would offer).")
    var closest = false

    func run() async throws {
        let text = question.joined(separator: " ")
        let store = SessionStore()
        guard let gameSession = session.flatMap(store.findSession) ?? store.currentSession() else {
            throw ValidationError("No active session. Start one with 'arbiter new <game>'.")
        }
        let rulebooks = RulebookStore()
        var pages: [RulebookPage] = []
        for pdfPath in gameSession.pdfPaths {
            pages += try rulebooks.extractPages(from: URL(fileURLWithPath: pdfPath))
        }
        let hits = Oracle.retrieve(question: text, pages: pages, topK: topK)
        if closest {
            print("Question: \(text)\n")
            for source in Oracle.closestPassages(question: text, hits: hits, limit: 5) {
                print("page \(source.page ?? 0): \(source.quote)")
            }
            return
        }
        print("Question: \(text)")
        print("Pages indexed: \(pages.count) — \(hits.count) passage(s) retrieved\n")
        for (offset, hit) in hits.enumerated() {
            let body = full ? hit.text : String(hit.text.prefix(260)).replacingOccurrences(of: "\n", with: " ")
            print("\(offset + 1). page \(hit.pageNumber) | \(hit.documentName)")
            print("   \(body)\(full ? "" : "…")\n")
        }
    }
}

// MARK: - arbiter fetch

struct Fetch: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Search the web for the current session's rulebook PDF, download, verify, and index it."
    )

    @Option(name: .long, help: "Session id (defaults to the current session).")
    var session: String?

    func run() async throws {
        let store = SessionStore()
        let target: GameSession
        if let sessionQuery = session {
            guard let found = store.findSession(sessionQuery) else {
                throw ValidationError("No session matching '\(sessionQuery)'. See 'arbiter sessions'.")
            }
            target = found
        } else if let current = store.currentSession() {
            target = current
        } else {
            throw ValidationError("No active session. Start one with 'arbiter new <game>'.")
        }
        try await Fetcher.fetch(sessionID: target.id)
    }
}

// MARK: - arbiter add-pdf

struct AddPDF: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add-pdf",
        abstract: "Attach and index a rulebook PDF for the current session."
    )

    @Argument(help: "Path to the rulebook PDF.")
    var path: String

    func run() async throws {
        let store = SessionStore()
        guard var session = store.currentSession() else {
            throw ValidationError("No active session. Start one with 'arbiter new <game>'.")
        }

        let sourceURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw ValidationError("File not found: \(sourceURL.path)")
        }

        let rulebooks = RulebookStore()
        let cached = try rulebooks.importPDF(at: sourceURL, sessionID: session.id)
        Terminal.info("Indexing \(cached.lastPathComponent)…")
        let pages = try rulebooks.extractPages(from: cached)

        if !session.pdfPaths.contains(cached.path) {
            session.pdfPaths.append(cached.path)
            try store.update(session)
        }
        Terminal.success("Indexed \(pages.count) pages for session '\(session.id)' (\(session.game.displayName)).")
    }
}

// MARK: - arbiter add-photos

struct AddPhotos: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add-photos",
        abstract: "OCR photos of rulebook pages (Apple Vision) and index them for the current session."
    )

    @Argument(help: "Image files (jpg/png/heic), in page order.")
    var paths: [String]

    func run() async throws {
        let store = SessionStore()
        guard var session = store.currentSession() else {
            throw ValidationError("No active session. Start one with 'arbiter new <game>'.")
        }
        let urls = paths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        for url in urls where !FileManager.default.fileExists(atPath: url.path) {
            throw ValidationError("File not found: \(url.path)")
        }

        Terminal.info("Reading \(urls.count) photo(s) with Vision OCR…")
        let directory = RulebookStore().cacheDirectory(forSession: session.id)
        let result = try await PhotoImporter().importPhotos(urls, into: directory)

        if !session.pdfPaths.contains(result.pdfURL.path) {
            session.pdfPaths.append(result.pdfURL.path)
            try store.update(session)
        }
        Terminal.success("Indexed \(result.pages.count) photo page(s) into \(result.pdfURL.lastPathComponent).")
        if !result.emptyPageNumbers.isEmpty {
            Terminal.warn("Little or no text found on photo(s) \(result.emptyPageNumbers.map(String.init).joined(separator: ", ")) — consider re-shooting them.")
        }
    }
}

// MARK: - arbiter ask

struct Ask: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Ask a rules question against the current session's rulebook."
    )

    @Argument(parsing: .remaining, help: "The rules question.")
    var question: [String]

    @Option(name: .long, help: "Session id to ask in (defaults to the current session).")
    var session: String?

    @Flag(name: .customLong("no-forums"), help: "Don't fall back to community forums when the rulebook doesn't settle it.")
    var noForums = false

    @Flag(name: .long, help: "Print the complete text of cited forum posts, not just the key quotes.")
    var full = false

    @Flag(name: .long, help: "Force the vision pass (send page images to the vision model).")
    var vision = false

    @Flag(name: .customLong("no-vision"), help: "Never send page images, even for visual questions.")
    var noVision = false

    @Flag(name: .long, help: "Force teaching mode: the whole rulebook, a full structured explanation.")
    var teach = false

    @Flag(name: .long, help: "Force ruling mode (strict quote-verified answer) even for broad questions.")
    var ruling = false

    func run() async throws {
        let text = question.joined(separator: " ")
        guard !text.isEmpty else {
            throw ValidationError("Ask me something: arbiter ask \"can I play two action cards in one turn?\"")
        }

        let store = SessionStore()
        let gameSession: GameSession
        if let sessionQuery = session {
            guard let found = store.findSession(sessionQuery) else {
                throw ValidationError("No session matching '\(sessionQuery)'. See 'arbiter sessions'.")
            }
            gameSession = found
        } else if let current = store.currentSession() {
            gameSession = current
        } else {
            throw ValidationError("No active session. Start one with 'arbiter new <game>'.")
        }

        guard !gameSession.pdfPaths.isEmpty else {
            throw ValidationError("Session '\(gameSession.id)' has no rulebook yet. Attach one with 'arbiter add-pdf <file.pdf>'. (Automatic rulebook discovery is coming.)")
        }

        let rulebooks = RulebookStore()
        var pages: [RulebookPage] = []
        for pdfPath in gameSession.pdfPaths {
            pages += try rulebooks.extractPages(from: URL(fileURLWithPath: pdfPath))
        }

        let config = ArbiterConfig.load()
        let provider = try config.makeProvider()
        Terminal.info("Consulting the rulebook (\(pages.count) pages, provider: \(provider.name))…")

        let oracle = Oracle(provider: provider)
        let startedAt = Date()
        let documentURLs = gameSession.pdfPaths.map { URL(fileURLWithPath: $0) }
        let visionAvailable = provider.supportsVision && !noVision

        // Broad asks ("teach me the game") get the whole rulebook and a prose
        // explanation instead of the strict retrieval + quote contract.
        let kind: Oracle.AskKind = teach ? .teaching : (ruling ? .ruling : Oracle.classify(text))
        if kind == .teaching {
            Terminal.info("Broad question — reading the whole rulebook (\(pages.count) pages)…")
            let outcome = try await oracle.teach(question: text, game: gameSession.game, pages: pages)
            Terminal.printTeaching(outcome)
            AskLogger.append(AskLogRecord(
                sessionID: gameSession.id,
                game: gameSession.game,
                question: text,
                provider: provider.name,
                retrieved: [],
                rulebook: AskLogRecord.RulingLog(
                    ruling: Ruling(verdict: .foundInRulebook, answer: outcome.text, sources: [],
                                   notes: "teaching mode; cited pages: \(outcome.citedPages.map(String.init).joined(separator: ", "))"),
                    rawModelOutput: outcome.rawModelOutput),
                forum: nil,
                durationSeconds: Date().timeIntervalSince(startedAt)
            ))
            return
        }

        var outcome: Oracle.AskOutcome
        if visionAvailable && (vision || Oracle.looksVisualQuestion(text)) {
            Terminal.info("Visual question — sending page images to the vision model…")
            outcome = try await oracle.askVision(question: text, game: gameSession.game,
                                                 pages: pages, documentURLs: documentURLs)
        } else {
            outcome = try await oracle.ask(question: text, game: gameSession.game, pages: pages)
            if outcome.ruling.verdict == .notFound && visionAvailable {
                Terminal.info("Not found in the extracted text — looking at the pages with the vision model…")
                if let visionOutcome = try? await oracle.askVision(question: text, game: gameSession.game,
                                                                   pages: pages, documentURLs: documentURLs),
                   visionOutcome.ruling.verdict != .notFound {
                    outcome = visionOutcome
                }
            }
        }
        let ruling = outcome.ruling
        Terminal.printRuling(ruling, showFullPosts: full)

        var forumLog: AskLogRecord.RulingLog?
        defer {
            AskLogger.append(AskLogRecord(
                sessionID: gameSession.id,
                game: gameSession.game,
                question: text,
                provider: provider.name,
                retrieved: outcome.retrieved,
                rulebook: AskLogRecord.RulingLog(ruling: ruling, rawModelOutput: outcome.rawModelOutput),
                forum: forumLog,
                durationSeconds: Date().timeIntervalSince(startedAt)
            ))
        }

        // The rulebook didn't settle it — go ask the community.
        guard !noForums, ruling.verdict == .notFound || ruling.verdict == .conflicting else { return }

        Terminal.info("Checking BGG community forums…")
        let threads = try await ForumSearch().findThreads(
            question: text,
            game: gameSession.game,
            onProgress: { message in Terminal.info("  \(message)") }
        )
        guard !threads.isEmpty else {
            Terminal.warn("No relevant forum discussions found either. This one's genuinely unresolved — house-rule it.")
            return
        }

        let forumOutcome = try await oracle.askForums(question: text, game: gameSession.game, threads: threads)
        let forumRuling = forumOutcome.ruling
        forumLog = AskLogRecord.RulingLog(ruling: forumRuling, rawModelOutput: forumOutcome.rawModelOutput)
        if forumRuling.verdict == .notFound {
            Terminal.warn("Found \(threads.count) related discussion(s), but none verifiably answered this question:")
            for thread in threads {
                print("  • \(thread.title)\n    \(thread.url)")
            }
            Terminal.warn("Genuinely unresolved as far as I can tell — house-rule it.")
        } else {
            Terminal.printRuling(forumRuling, showFullPosts: full)
        }
    }
}

// MARK: - arbiter sessions / use

struct Sessions: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List game sessions.")

    func run() throws {
        let store = SessionStore()
        let sessions = store.allSessions()
        guard !sessions.isEmpty else {
            print("No sessions yet. Start one with 'arbiter new <game>'.")
            return
        }
        let currentID = store.currentSession()?.id
        for session in sessions {
            let marker = session.id == currentID ? "*" : " "
            let books = session.pdfPaths.isEmpty ? "no rulebook" : "\(session.pdfPaths.count) rulebook(s)"
            print("\(marker) \(session.id)  —  \(session.game.displayName)  [\(books)]")
        }
    }
}

struct Use: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Switch the current session.")

    @Argument(help: "Session id or game name prefix.")
    var session: String

    func run() throws {
        let store = SessionStore()
        guard let found = store.findSession(session) else {
            throw ValidationError("No session matching '\(session)'. See 'arbiter sessions'.")
        }
        try store.setCurrent(found.id)
        Terminal.success("Current session: '\(found.id)' (\(found.game.displayName)).")
    }
}

// MARK: - arbiter config

struct Config: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Show configuration, switch providers, or pin a model.",
        discussion: "Config lives at ~/.arbiter/config.json. Providers: lmstudio (default, local), anthropic (needs ANTHROPIC_API_KEY)."
    )

    @Option(name: .long, help: "Set the provider: lmstudio | anthropic.")
    var provider: String?

    @Option(name: .long, help: "Pin the local model, e.g. qwen/qwen3.5-2b. Use 'auto' to follow whatever LM Studio has loaded.")
    var model: String?

    @Option(name: .long, help: "Pin the local vision model for image questions.")
    var visionModel: String?

    @Option(name: .long, help: "BGG API token (from boardgamegeek.com/applications). Use \"none\" to clear it.")
    var bggToken: String?

    func run() throws {
        var config = ArbiterConfig.load()
        if let providerName = provider {
            guard let choice = ArbiterConfig.ProviderChoice(rawValue: providerName) else {
                throw ValidationError("Unknown provider '\(providerName)'. Use 'lmstudio' or 'anthropic'.")
            }
            config.provider = choice
            try config.save()
            Terminal.success("Provider set to \(choice.rawValue).")
        }
        if let model {
            // "auto" means an empty string: follow whatever LM Studio loaded.
            config.lmstudio.model = model == "auto" ? "" : model
            try config.save()
            Terminal.success("Local model set to \(model).")
        }
        if let visionModel {
            config.lmstudio.visionModel = visionModel == "auto" ? "" : visionModel
            try config.save()
            Terminal.success("Vision model set to \(visionModel).")
        }
        if let bggToken {
            config.bggToken = bggToken == "none" ? nil : bggToken
            try config.save()
            Terminal.success(bggToken == "none" ? "BGG token cleared." : "BGG token saved.")
        }
        print("Config file: \(ArbiterConfig.configPath.path)")
        print("Provider:    \(config.provider.rawValue)")
        print("LM Studio:   \(config.lmstudio.baseURL) (model: \(config.lmstudio.model.isEmpty ? "auto" : config.lmstudio.model))")
        print("Vision:      \(config.lmstudio.visionModel.isEmpty ? "auto" : config.lmstudio.visionModel)")
        print("BGG token:   \(config.resolvedBGGToken == nil ? "not set (catalog only)" : "set")")
        print("Anthropic:   \(config.anthropic.model) (key from ANTHROPIC_API_KEY)")
    }
}
