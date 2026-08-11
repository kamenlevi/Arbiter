import ArbiterKit
import Foundation
import SwiftUI

/// One asked question and its (eventual) rulings.
struct QAItem: Identifiable {
    let id = UUID()
    var question: String
    var ruling: Ruling?
    var forumRuling: Ruling?
    var teaching: Oracle.TeachOutcome?
    var isRunning = true
    var errorMessage: String?
}

/// What the PDF pane should show.
struct PDFTarget: Equatable {
    var fileURL: URL
    var page: Int?
    var quote: String?
}

@MainActor
final class AppModel: ObservableObject {
    @Published var sessions: [GameSession] = []
    @Published var selectedSessionID: String?
    /// Q&A history per session id, for this app run.
    @Published var qaBySession: [String: [QAItem]] = [:]
    @Published var progressLog: [String] = []
    @Published var isCreatingSession = false
    @Published var isFetchingRulebook = false
    @Published var pdfTarget: PDFTarget?
    @Published var errorBanner: String?
    /// Full ranked BGG catalog for search suggestions.
    @Published var catalog: [CatalogGame] = []

    private let store = SessionStore()
    private let rulebooks = RulebookStore()
    private var photoObserver: NSObjectProtocol?

    init() {
        photoObserver = NotificationCenter.default.addObserver(
            forName: .arbiterDidReceivePhotos, object: nil, queue: .main
        ) { [weak self] notification in
            guard let urls = notification.userInfo?["urls"] as? [URL] else { return }
            Task { @MainActor in self?.attachPhotos(at: urls) }
        }
    }

    var selectedSession: GameSession? {
        sessions.first { $0.id == selectedSessionID }
    }

    var selectedQA: [QAItem] {
        selectedSessionID.flatMap { qaBySession[$0] } ?? []
    }

    func reloadSessions() {
        sessions = store.allSessions()
        if selectedSessionID == nil {
            selectedSessionID = store.currentSession()?.id ?? sessions.first?.id
        }
        showRulebookForSelection()
        if catalog.isEmpty {
            Task { catalog = await GameCatalog.loadOrFetch() }
        }
    }

    func suggestions(for query: String) -> [CatalogGame] {
        GameCatalog.suggest(query, in: catalog)
    }

    /// Create a session from an autocomplete pick — BGG id and year already known.
    func createSession(from catalogGame: CatalogGame) {
        guard !isCreatingSession else { return }
        isCreatingSession = true
        progressLog = []
        errorBanner = nil
        Task {
            defer { isCreatingSession = false }
            do {
                let session = try store.createSession(game: catalogGame.asGame)
                reloadSessions()
                selectedSessionID = session.id
                await fetchRulebook(for: session)
            } catch {
                errorBanner = error.localizedDescription
            }
        }
    }

    func select(_ sessionID: String?) {
        selectedSessionID = sessionID
        if let sessionID { try? store.setCurrent(sessionID) }
        pdfTarget = nil
        showRulebookForSelection()
    }

    /// Default PDF pane content: first rulebook, first page.
    func showRulebookForSelection() {
        guard pdfTarget == nil,
              let path = selectedSession?.pdfPaths.first else { return }
        pdfTarget = PDFTarget(fileURL: URL(fileURLWithPath: path), page: 1, quote: nil)
    }

    func show(source: RulingSource) {
        guard source.kind == .rulebook, let session = selectedSession else { return }
        guard let path = session.pdfPaths.first(where: { $0.hasSuffix(source.reference) }) ?? session.pdfPaths.first else { return }
        pdfTarget = PDFTarget(fileURL: URL(fileURLWithPath: path), page: source.page, quote: source.quote)
    }

    private func log(_ message: String) {
        progressLog.append(message)
        if progressLog.count > 200 { progressLog.removeFirst(progressLog.count - 200) }
    }

    // MARK: - New game

    func createSession(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isCreatingSession else { return }
        isCreatingSession = true
        progressLog = []
        errorBanner = nil

        Task {
            defer { isCreatingSession = false }
            do {
                log("Looking up '\(trimmed)' on BoardGameGeek…")
                var game = Game(bggID: nil, name: trimmed, yearPublished: nil)
                if let matches = try? await BGGClient(token: ArbiterConfig.load().resolvedBGGToken).search(name: trimmed),
                   let best = matches.first {
                    game = best
                    log("Identified: \(best.displayName)")
                } else {
                    log("BGG lookup unavailable — continuing with the typed name.")
                }
                let session = try store.createSession(game: game)
                reloadSessions()
                selectedSessionID = session.id
                await fetchRulebook(for: session)
            } catch {
                errorBanner = error.localizedDescription
            }
        }
    }

    func fetchRulebookForSelectedSession() {
        guard let session = selectedSession, !isFetchingRulebook else { return }
        Task { await fetchRulebook(for: session) }
    }

    func fetchRulebook(for session: GameSession) async {
        isFetchingRulebook = true
        defer { isFetchingRulebook = false }

        let directory = rulebooks.cacheDirectory(forSession: session.id)
        let discovery = RulebookDiscovery()
        var discovered: RulebookDiscovery.DiscoveredRulebook?

        if let index = await RulebookIndex.loadOrFetch(), let entry = index.lookup(game: session.game) {
            log("Found in the curated index — downloading…")
            discovered = try? await discovery.downloadFromIndex(
                entry: entry, game: session.game, into: directory,
                onProgress: { message in Task { @MainActor in self.log(message) } }
            )
        }
        if discovered == nil {
            log("Searching the web for the rulebook…")
            discovered = try? await discovery.findAndDownloadRulebook(
                for: session.game, into: directory,
                onProgress: { message in Task { @MainActor in self.log(message) } }
            )
        }

        guard let discovered else {
            log("No verifiable rulebook found online. Use File → Attach Rulebook PDF…")
            return
        }

        var updated = session
        if !updated.pdfPaths.contains(discovered.localFile.path) {
            updated.pdfPaths.append(discovered.localFile.path)
            try? store.update(updated)
        }
        log("Indexed \(discovered.localFile.lastPathComponent) (\(discovered.pageCount) pages).")
        reloadSessions()
        pdfTarget = PDFTarget(fileURL: discovered.localFile, page: 1, quote: nil)
    }

    func attachPhotos(at urls: [URL]) {
        guard let session = selectedSession else {
            errorBanner = "Start or select a game session before adding photos."
            return
        }
        let imageURLs = urls.filter { url in
            ["jpg", "jpeg", "png", "heic", "heif", "tiff", "webp"].contains(url.pathExtension.lowercased())
        }
        guard !imageURLs.isEmpty else { return }
        log("Reading \(imageURLs.count) photo(s) with Vision OCR…")

        Task {
            do {
                let directory = rulebooks.cacheDirectory(forSession: session.id)
                let result = try await Task.detached(priority: .userInitiated) {
                    try await PhotoImporter().importPhotos(imageURLs, into: directory)
                }.value

                var updated = session
                if !updated.pdfPaths.contains(result.pdfURL.path) {
                    updated.pdfPaths.append(result.pdfURL.path)
                    try store.update(updated)
                }
                reloadSessions()
                log("Indexed \(result.pages.count) photo page(s).")
                if !result.emptyPageNumbers.isEmpty {
                    log("Little/no text on photo(s) \(result.emptyPageNumbers.map(String.init).joined(separator: ", ")) — consider re-shooting.")
                }
                pdfTarget = PDFTarget(fileURL: result.pdfURL, page: 1, quote: nil)
            } catch {
                errorBanner = error.localizedDescription
            }
        }
    }

    func attachPDF(at url: URL) {
        guard let session = selectedSession else { return }
        Task {
            do {
                let cached = try rulebooks.importPDF(at: url, sessionID: session.id)
                let pages = try rulebooks.extractPages(from: cached)
                var updated = session
                if !updated.pdfPaths.contains(cached.path) {
                    updated.pdfPaths.append(cached.path)
                    try store.update(updated)
                }
                log("Indexed \(cached.lastPathComponent) (\(pages.count) pages).")
                reloadSessions()
                pdfTarget = PDFTarget(fileURL: cached, page: 1, quote: nil)
            } catch {
                errorBanner = error.localizedDescription
            }
        }
    }

    // MARK: - Ask

    func ask(_ question: String) {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let session = selectedSession else { return }
        guard !session.pdfPaths.isEmpty else {
            errorBanner = "No rulebook attached yet — fetch one first."
            return
        }
        errorBanner = nil

        let item = QAItem(question: trimmed)
        let itemID = item.id
        qaBySession[session.id, default: []].append(item)

        Task {
            do {
                let pdfPaths = session.pdfPaths
                let pages = try await Task.detached(priority: .userInitiated) {
                    var all: [RulebookPage] = []
                    let store = RulebookStore()
                    for path in pdfPaths {
                        all += try store.extractPages(from: URL(fileURLWithPath: path))
                    }
                    return all
                }.value

                let provider = try ArbiterConfig.load().makeProvider()
                let oracle = Oracle(provider: provider)
                let startedAt = Date()
                let documentURLs = session.pdfPaths.map { URL(fileURLWithPath: $0) }

                if Oracle.classify(trimmed) == .teaching {
                    log("Broad question — reading the whole rulebook…")
                    let teachOutcome = try await oracle.teach(question: trimmed, game: session.game, pages: pages)
                    update(itemID, in: session.id) {
                        $0.teaching = teachOutcome
                        $0.isRunning = false
                    }
                    AskLogger.append(AskLogRecord(
                        sessionID: session.id,
                        game: session.game,
                        question: trimmed,
                        provider: provider.name,
                        retrieved: [],
                        rulebook: AskLogRecord.RulingLog(
                            ruling: Ruling(verdict: .foundInRulebook, answer: teachOutcome.text, sources: [],
                                           notes: "teaching mode; cited pages: \(teachOutcome.citedPages.map(String.init).joined(separator: ", "))"),
                            rawModelOutput: teachOutcome.rawModelOutput),
                        forum: nil,
                        durationSeconds: Date().timeIntervalSince(startedAt)
                    ))
                    return
                }

                var outcome: Oracle.AskOutcome
                if provider.supportsVision && Oracle.looksVisualQuestion(trimmed) {
                    log("Visual question — sending page images to the vision model…")
                    outcome = try await oracle.askVision(question: trimmed, game: session.game,
                                                         pages: pages, documentURLs: documentURLs)
                } else {
                    outcome = try await oracle.ask(question: trimmed, game: session.game, pages: pages)
                    if outcome.ruling.verdict == .notFound && provider.supportsVision {
                        log("Not found in the extracted text — looking at the pages with the vision model…")
                        if let visionOutcome = try? await oracle.askVision(question: trimmed, game: session.game,
                                                                           pages: pages, documentURLs: documentURLs),
                           visionOutcome.ruling.verdict != .notFound {
                            outcome = visionOutcome
                        }
                    }
                }
                let ruling = outcome.ruling
                update(itemID, in: session.id) { $0.ruling = ruling }

                // Highlight the first citation immediately.
                if let first = ruling.sources.first, first.kind == .rulebook {
                    show(source: first)
                }

                var forumLog: AskLogRecord.RulingLog?
                if ruling.verdict == .notFound || ruling.verdict == .conflicting {
                    let threads = try await ForumSearch().findThreads(
                        question: trimmed, game: session.game,
                        onProgress: { message in Task { @MainActor in self.log(message) } }
                    )
                    if !threads.isEmpty {
                        let forumOutcome = try await oracle.askForums(question: trimmed, game: session.game, threads: threads)
                        forumLog = AskLogRecord.RulingLog(ruling: forumOutcome.ruling, rawModelOutput: forumOutcome.rawModelOutput)
                        update(itemID, in: session.id) { $0.forumRuling = forumOutcome.ruling }
                    }
                }
                update(itemID, in: session.id) { $0.isRunning = false }

                AskLogger.append(AskLogRecord(
                    sessionID: session.id,
                    game: session.game,
                    question: trimmed,
                    provider: provider.name,
                    retrieved: outcome.retrieved,
                    rulebook: AskLogRecord.RulingLog(ruling: ruling, rawModelOutput: outcome.rawModelOutput),
                    forum: forumLog,
                    durationSeconds: Date().timeIntervalSince(startedAt)
                ))
            } catch {
                update(itemID, in: session.id) {
                    $0.isRunning = false
                    $0.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func update(_ id: UUID, in sessionID: String, _ mutate: (inout QAItem) -> Void) {
        guard var items = qaBySession[sessionID],
              let index = items.firstIndex(where: { $0.id == id }) else { return }
        mutate(&items[index])
        qaBySession[sessionID] = items
    }
}
