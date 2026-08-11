import Foundation

/// The pipeline orchestrator: retrieve relevant rulebook chunks, ask the model
/// for a ruling in the strict JSON contract, then mechanically verify every
/// quote before showing an answer. No verified quote → no answer.
public struct Oracle: Sendable {
    let provider: LLMProvider

    public init(provider: LLMProvider) {
        self.provider = provider
    }

    static let systemPrompt = """
    You are Arbiter, a board game rules judge. You answer rules questions using ONLY the rulebook excerpts provided in the user message. You have no other knowledge of the game.

    Respond with a single JSON object and nothing else (no markdown fences, no prose), with this exact shape:
    {"verdict": "FOUND_IN_RULEBOOK" | "CONFLICTING" | "NOT_FOUND", "answer": string or null, "sources": [{"page": integer, "quote": string}], "notes": string or null}

    Hard rules:
    - Every claim in "answer" must be supported by at least one source whose "quote" is copied VERBATIM from an excerpt: exact wording, no paraphrasing, no ellipses. Keep quotes between 10 and 60 words.
    - Each source's "page" must be the page number shown in the excerpt's header.
    - If the excerpts do not clearly answer the question, use verdict "NOT_FOUND" with answer null. Never guess. Never answer from general board game knowledge.
    - If excerpts genuinely contradict each other, use "CONFLICTING" and quote both passages.
    - "notes" is for brief caveats (edition differences, related rules worth checking). Otherwise null.
    """

    public struct Retrieved: Sendable {
        public var chunks: [TextChunk]
        public var pages: [RulebookPage]
    }

    /// Answers a question against the session's indexed rulebook pages.
    public func ask(question: String, game: Game, pages: [RulebookPage]) async throws -> Ruling {
        let index = TextIndex(pages: pages)
        let hits = index.search(question, topK: 8)

        guard !hits.isEmpty else {
            return Ruling(
                verdict: .notFound,
                answer: nil,
                sources: [],
                notes: "No relevant passages found in the indexed rulebook for this question."
            )
        }

        var excerpts = ""
        for (offset, chunk) in hits.enumerated() {
            excerpts += "--- Excerpt \(offset + 1) | \(chunk.documentName) | page \(chunk.pageNumber) ---\n"
            excerpts += chunk.text + "\n\n"
        }

        let userMessage = """
        Game: \(game.displayName)
        Question: \(question)

        Rulebook excerpts:
        \(excerpts)
        """

        let raw = try await provider.complete(
            system: Self.systemPrompt,
            messages: [ChatMessage(role: "user", content: userMessage)]
        )

        let parsed = try Self.parseModelRuling(raw)
        return Self.verify(parsed, against: pages)
    }

    // MARK: - Model output parsing

    struct ModelSource: Codable {
        var page: Int
        var quote: String
    }

    struct ModelRuling: Codable {
        var verdict: String
        var answer: String?
        var sources: [ModelSource]?
        var notes: String?
    }

    /// Extracts the first JSON object from the model's output and decodes it.
    static func parseModelRuling(_ raw: String) throws -> ModelRuling {
        guard let start = raw.firstIndex(of: "{"), let end = raw.lastIndex(of: "}"), start < end else {
            throw ArbiterError.llmResponseUnparseable("Model did not return JSON: \(raw.prefix(200))")
        }
        let jsonString = String(raw[start...end])
        guard let data = jsonString.data(using: .utf8) else {
            throw ArbiterError.llmResponseUnparseable("Model JSON was not valid UTF-8.")
        }
        do {
            return try JSONDecoder().decode(ModelRuling.self, from: data)
        } catch {
            throw ArbiterError.llmResponseUnparseable("Model JSON did not match the ruling contract: \(error.localizedDescription)")
        }
    }

    // MARK: - Verification

    /// Checks every quote against the actual page text. Unverifiable quotes are
    /// dropped; a "found" verdict with zero surviving quotes is downgraded.
    static func verify(_ model: ModelRuling, against pages: [RulebookPage]) -> Ruling {
        let pagesByNumber = Dictionary(grouping: pages, by: { $0.pageNumber })

        var verifiedSources: [RulingSource] = []
        var droppedCount = 0

        for source in model.sources ?? [] {
            // Check the claimed page first, then neighbors (PDF page labels are
            // often off by one from printed page numbers).
            let candidatePages = [source.page, source.page - 1, source.page + 1]
                .flatMap { pagesByNumber[$0] ?? [] }
            let match = candidatePages.first { QuoteVerifier.verify(quote: source.quote, in: $0.text) }

            if let match {
                verifiedSources.append(RulingSource(
                    kind: .rulebook,
                    reference: match.documentName,
                    page: match.pageNumber,
                    quote: source.quote,
                    verified: true
                ))
            } else {
                droppedCount += 1
            }
        }

        let verdict = Verdict(rawValue: model.verdict) ?? .notFound
        var notes = model.notes

        switch verdict {
        case .foundInRulebook, .conflicting:
            if verifiedSources.isEmpty {
                let warning = "The model's citations could not be verified against the rulebook text, so the answer was withheld."
                return Ruling(verdict: .notFound, answer: nil, sources: [], notes: warning)
            }
            if droppedCount > 0 {
                let dropNote = "\(droppedCount) unverifiable citation(s) were dropped."
                notes = [notes, dropNote].compactMap { $0 }.joined(separator: " ")
            }
            return Ruling(verdict: verdict, answer: model.answer, sources: verifiedSources, notes: notes)
        case .notFound, .foundInForums:
            return Ruling(verdict: .notFound, answer: nil, sources: [], notes: notes)
        }
    }
}
