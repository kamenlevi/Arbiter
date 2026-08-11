import Foundation

extension Oracle {
    /// What kind of ask this is — a point ruling (strict quote-verified
    /// contract, retrieval) or a broad explanation (full rulebook, structured
    /// prose). Getting this wrong is why broad questions used to come back as
    /// five generic bullets: the model only ever saw 8 retrieved fragments.
    public enum AskKind: Sendable {
        case ruling
        case teaching
    }

    public static func classify(_ question: String) -> AskKind {
        let lowered = question.lowercased()
        let teachingSignals = [
            "explain the rules", "explain all the rules", "explain the whole",
            "how do you play", "how to play", "how do i play", "how is it played",
            "teach me", "teach us", "walk me through", "walkthrough",
            "overview of", "give me an overview", "rules overview",
            "summarize the rules", "summary of the rules", "rules summary",
            "all the rules", "learn this game", "learn the game",
            "explain the setup", "how do i set up", "how to set up", "setup of the game",
            "what are the rules", "how does the game work", "how does this game work",
            "explain scoring", "how does scoring work", "how do i win", "how do you win",
        ]
        if teachingSignals.contains(where: { lowered.contains($0) }) { return .teaching }
        // "explain X" with no question mark and few constraints tends to be broad.
        if lowered.hasPrefix("explain ") && lowered.count > 20 { return .teaching }
        return .ruling
    }

    /// Character budget for sending the complete rulebook. Way below the local
    /// models' context windows; above it we fall back to a very wide retrieval.
    static let fullContextCharacterBudget = 180_000

    public static var teachingSystemPromptPublic: String { teachingSystemPrompt }

    static let teachingSystemPrompt = """
    You are Arbiter, a board game rules teacher. You are given the COMPLETE text of the game's rulebook. Answer the user's request directly, concretely, and at exactly the depth they asked for.

    Rules:
    - Answer straight to the point. No filler, no "refer to the rulebook", no generic advice that could apply to any board game. Use the actual names, numbers, and terms from this rulebook.
    - Match depth to the ask. "Teach me the game" = a complete structured walkthrough: goal, setup, turn structure, every action in detail, key restrictions, scoring, game end. A narrower ask ("explain combat") = deep on that area only, nothing else.
    - Structure with markdown headings and lists where they genuinely help.
    - Cite pages inline as [p. N] after the claims they support, using the page numbers from the section headers in the provided text. Do not use page numbers printed inside the rulebook's own text or artwork.
    - If the user asks for more detail on something you already explained, go DEEPER (edge cases, exact costs, exceptions), never repeat the same summary.
    - If the rulebook genuinely doesn't cover something asked, say so explicitly in one line.
    """

    public struct TeachOutcome: Sendable {
        public var text: String
        /// Pages the explanation cites (validated against real pages).
        public var citedPages: [Int]
        /// Pages the model cited that don't exist in the document (a warning sign).
        public var invalidCitations: [Int]
        public var usedFullRulebook: Bool
        public var rawModelOutput: String?
    }

    /// The exact production user message for a teaching ask. The rulebook comes
    /// first and the request last: identical prefixes across questions about the
    /// same game make API prompt caching effective during dataset generation.
    public static func teachingUserMessage(question: String, game: Game, pages: [RulebookPage]) -> (message: String, usedFullRulebook: Bool) {
        let totalCharacters = pages.reduce(0) { $0 + $1.text.count }
        let usedFullRulebook = totalCharacters <= fullContextCharacterBudget

        var material = ""
        if usedFullRulebook {
            for page in pages {
                material += "=== \(page.documentName) — page \(page.pageNumber) ===\n\(page.text)\n\n"
            }
        } else {
            // Rulebook too large to send whole: very wide retrieval (an order of
            // magnitude more than the ruling path).
            let index = TextIndex(pages: pages)
            let hits = index.search(question, topK: 60)
            for chunk in hits {
                material += "=== \(chunk.documentName) — page \(chunk.pageNumber) ===\n\(chunk.text)\n\n"
            }
        }

        let message = """
        Game: \(game.displayName)

        Complete rulebook text\(usedFullRulebook ? "" : " (most relevant sections)"):
        \(material)

        Request: \(question)

        Reminder: answer the request directly at the depth asked, use this game's actual terms and numbers, and cite pages inline as [p. N] (the page numbers from the === headers above) after the claims they support.
        """
        return (message, usedFullRulebook)
    }

    /// Broad questions get the whole rulebook and a prose contract.
    public func teach(question: String, game: Game, pages: [RulebookPage]) async throws -> TeachOutcome {
        let (userMessage, usedFullRulebook) = Self.teachingUserMessage(question: question, game: game, pages: pages)

        let raw = try await provider.complete(
            system: Self.teachingSystemPrompt,
            messages: [ChatMessage(role: "user", content: userMessage)]
        )

        let existingPages = Set(pages.map(\.pageNumber))
        let cited = Self.extractCitedPages(from: raw)
        return TeachOutcome(
            text: raw.trimmingCharacters(in: .whitespacesAndNewlines),
            citedPages: cited.filter { existingPages.contains($0) }.sorted(),
            invalidCitations: cited.filter { !existingPages.contains($0) }.sorted(),
            usedFullRulebook: usedFullRulebook,
            rawModelOutput: raw
        )
    }

    /// Finds [p. 4], [p 4], [page 4], [pp. 4-5] style citations.
    public static func extractCitedPages(from text: String) -> [Int] {
        let pattern = #"\[p(?:p|age|g)?\.?\s*(\d{1,3})(?:\s*[-–,]\s*(\d{1,3}))?\]"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        var pages = Set<Int>()
        regex.enumerateMatches(in: text, range: NSRange(text.startIndex..., in: text)) { match, _, _ in
            guard let match else { return }
            for group in 1...2 {
                if let range = Range(match.range(at: group), in: text), let page = Int(text[range]) {
                    pages.insert(page)
                }
            }
        }
        return Array(pages)
    }
}
