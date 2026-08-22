import Foundation

/// The pipeline orchestrator: retrieve relevant rulebook chunks, ask the model
/// for a ruling in the strict JSON contract, then mechanically verify every
/// quote before showing an answer. No verified quote → no answer.
public struct Oracle: Sendable {
    let provider: LLMProvider

    public init(provider: LLMProvider) {
        self.provider = provider
    }

    public static let rulingSystemPrompt = systemPrompt

    static let systemPrompt = """
    You are Arbiter, a board game rules judge. You answer rules questions using ONLY the rulebook excerpts provided in the user message. You have no other knowledge of the game.

    Respond with a single JSON object and nothing else (no markdown fences, no prose), with this exact shape:
    {"verdict": "FOUND_IN_RULEBOOK" | "CONFLICTING" | "NOT_FOUND", "answer": string or null, "sources": [{"page": integer, "quote": string}], "notes": string or null}

    Hard rules:
    - Every claim in "answer" must be supported by at least one source whose "quote" is copied VERBATIM from an excerpt: exact wording, no paraphrasing, no ellipses. Keep quotes between 10 and 60 words.
    - Each source's "page" must be the page number shown in the excerpt's header.
    - If the excerpts do not clearly answer the question, use verdict "NOT_FOUND" with answer null. Never guess. Never answer from general board game knowledge.
    - If the question is about a specific card, bird, tile, or component that the excerpts never mention by name, do NOT generalize from broader rules: use "NOT_FOUND". A community-answer fallback will handle it.
    - Read every excerpt before answering. Restrictions win: if an excerpt says something may not, cannot, or never happens, your answer must say so. Never answer "yes" while citing a rule that forbids it.
    - If excerpts genuinely contradict each other, use "CONFLICTING" and quote both passages.
    - "notes" is for brief caveats (edition differences, related rules worth checking). Otherwise null.
    """

    /// Everything a single rulebook ask produced — the ruling for display, plus
    /// the retrieved excerpts and raw model output (fine-tune training data).
    public struct AskOutcome: Sendable {
        public var ruling: Ruling
        public var retrieved: [TextChunk]
        public var rawModelOutput: String?
    }

    /// Answers a question against the session's indexed rulebook pages.
    public func ask(question: String, game: Game, pages: [RulebookPage], audit: Bool = true) async throws -> AskOutcome {
        let hits = Self.retrieve(question: question, pages: pages)

        guard !hits.isEmpty else {
            let ruling = Ruling(
                verdict: .notFound,
                answer: nil,
                sources: [],
                notes: "No relevant passages found in the indexed rulebook for this question."
            )
            return AskOutcome(ruling: ruling, retrieved: [], rawModelOutput: nil)
        }

        let userMessage = Self.rulingUserMessage(question: question, game: game, hits: hits)

        let raw = try await provider.complete(
            system: Self.systemPrompt,
            messages: [ChatMessage(role: "user", content: userMessage)]
        )

        let parsed = try Self.parseModelRuling(raw)
        var ruling = Self.verify(parsed, against: pages)
        if audit {
            ruling = await secondLook(ruling, question: question, game: game, hits: hits, pages: pages)
            ruling = await audited(ruling, question: question,
                                   restrictions: Self.restrictions(question: question, hits: hits),
                                   pages: pages)
            ruling = Self.withClosestPassages(ruling, question: question, hits: hits)
        }
        return AskOutcome(ruling: ruling, retrieved: hits, rawModelOutput: raw)
    }

    /// Sentences in the retrieved passages that forbid or limit something, and
    /// that talk about what was asked.
    ///
    /// The characteristic small-model failure is not missing the rule — it is
    /// reading the permissive sentence, quoting that, and never noticing the
    /// restriction three lines below it. Both fixes below feed on this: the
    /// restrictions are put in front of the model before it answers, and again
    /// in front of the auditor afterwards.
    public static func restrictions(question: String, hits: [TextChunk], limit: Int = 5) -> [String] {
        let asked = Set(TextIndex.contentTokens(question))
        var scored: [(String, Int)] = []
        var seen = Set<String>()
        for hit in hits {
            for sentence in Self.sentences(in: hit.text) {
                let words = sentence.split(separator: " ").count
                guard words >= 4, words <= 50 else { continue }
                let lowered = sentence.lowercased()
                guard Self.restrictionMarkers.contains(where: { lowered.contains($0) }) else { continue }
                let overlap = Set(TextIndex.contentTokens(sentence)).intersection(asked).count
                guard overlap >= 2, seen.insert(lowered).inserted else { continue }
                scored.append((sentence, overlap))
            }
        }
        return scored.sorted { $0.1 > $1.1 }.prefix(limit).map(\.0)
    }

    /// The sentences from the retrieved passages that best match the question.
    ///
    /// When there is no answer, the model's notes used to be shown — and they
    /// are the one thing here nobody verifies. Two NOT_FOUNDs in a row can
    /// claim opposite things about what the rulebook discusses, because prose
    /// about the book is guesswork dressed as fact. Real sentences from real
    /// pages can be checked by the reader, and often settle it themselves.
    public static func closestPassages(question: String, hits: [TextChunk], limit: Int = 2) -> [RulingSource] {
        let asked = Set(TextIndex.contentTokens(question))
        var candidates: [(source: RulingSource, overlap: Double)] = []
        var seen = Set<String>()
        // Only the passages retrieval already ranked highest, and only whole
        // sentences: chunks start mid-word, so their first fragment reads as
        // "n a tile if it is not available anymore" and helps nobody.
        for hit in hits.prefix(3) {
            for sentence in Self.sentences(in: hit.text) {
                let words = sentence.split(separator: " ").count
                guard words >= 6, words <= 45,
                      let opener = sentence.first, opener.isUppercase || opener.isNumber else { continue }
                let terms = TextIndex.contentTokens(sentence)
                let key = String(sentence.lowercased().prefix(40))
                guard seen.insert(key).inserted else { continue }
                // A sentence sharing nothing with the question is filler
                // ("See below for details on the events.") — it reads as an
                // answer while saying nothing about what was asked.
                let shared = terms.filter(asked.contains).count
                guard shared >= 1 else { continue }
                let overlap = Double(shared) / Double(terms.count).squareRoot()
                candidates.append((RulingSource(kind: .rulebook, reference: hit.documentName,
                                                page: hit.pageNumber, quote: sentence, verified: false),
                                   overlap))
            }
        }
        guard !candidates.isEmpty else { return [] }

        // Word overlap alone picks the sentence that repeats the question's
        // nouns, which is rarely the sentence that answers it. Meaning is
        // fused in for the same reason it is fused into retrieval.
        let byOverlap = candidates.enumerated()
            .filter { $0.element.overlap > 0 }
            .sorted { $0.element.overlap > $1.element.overlap }
            .map(\.offset)
        let sentenceChunks = candidates.map {
            TextChunk(documentName: $0.source.reference, pageNumber: $0.source.page ?? 0, text: $0.source.quote)
        }
        let byMeaning = SemanticIndex(chunks: sentenceChunks, cacheDirectory: nil)?.rank(question) ?? []
        let order = byMeaning.isEmpty ? Array(byOverlap.prefix(limit))
            : fuseRankings([byOverlap, byMeaning, byMeaning], limit: limit)
        return order.map { candidates[$0].source }
    }

    /// Replaces unverifiable prose with sentences the reader can check.
    static func withClosestPassages(_ ruling: Ruling, question: String, hits: [TextChunk]) -> Ruling {
        guard ruling.verdict == .notFound, ruling.sources.isEmpty else { return ruling }
        let nearby = closestPassages(question: question, hits: hits, limit: 3)
        guard !nearby.isEmpty else { return Ruling(verdict: .notFound, answer: nil, sources: [], notes: nil) }
        return Ruling(verdict: .notFound, answer: nil, sources: nearby,
                      notes: "Nothing here answers this outright — these are the closest passages in the book, so judge for yourself.")
    }

    static let restrictionMarkers = ["may not", "must not", "cannot", "can not", "can't", "never",
                                     "no more than", "at most", "only", "not allowed", "is forbidden",
                                     "you do not", "does not"]

    static func sentences(in text: String) -> [String] {
        text.replacingOccurrences(of: "\n", with: " ")
            .components(separatedBy: CharacterSet(charactersIn: ".!?•"))
            .flatMap { $0.components(separatedBy: " - ") }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { $0.hasSuffix(".") ? $0 : $0 + "." }
    }

    /// The exact production user message for a ruling ask — public so the
    /// dataset builder trains the student on identical inputs.
    public static func rulingUserMessage(question: String, game: Game, hits: [TextChunk]) -> String {
        var excerpts = ""
        for (offset, chunk) in hits.enumerated() {
            excerpts += "--- Excerpt \(offset + 1) | \(chunk.documentName) | page \(chunk.pageNumber) ---\n"
            excerpts += chunk.text + "\n\n"
        }
        let limits = restrictions(question: question, hits: hits)
        let limitBlock = limits.isEmpty ? "" : """

        Restrictions in these excerpts — your answer must agree with every one of them:
        \(limits.map { "- " + $0 }.joined(separator: "\n"))
        """
        return """
        Game: \(game.displayName)
        Question: \(question)

        Rulebook excerpts:
        \(excerpts)\(limitBlock)
        """
    }

    /// Retrieval exactly as ask() performs it: word matching and meaning
    /// matching, fused. Either alone leaves a whole class of question
    /// unanswerable — exact terms need the first, a player's phrasing needs
    /// the second.
    public static func retrieve(question: String, pages: [RulebookPage], topK: Int = 8) -> [TextChunk] {
        let index = TextIndex(pages: pages)
        let lexical = index.searchIndices(question, topK: topK * 2)
        guard let semantic = SemanticIndex(chunks: index.chunks) else {
            return lexical.prefix(topK).map { index.chunks[$0] }
        }
        let meaning = Array(semantic.rank(question).prefix(topK * 2))
        return fuseRankings([lexical, meaning], limit: topK).map { index.chunks[$0] }
    }

    /// Canonical assistant target for training: the verified ruling re-serialized
    /// in the model-output contract shape (fabrications already dropped, page
    /// numbers already corrected).
    public static func canonicalModelJSON(for ruling: Ruling) throws -> String {
        let model = ModelRuling(
            verdict: ruling.verdict == .foundInForums ? Verdict.notFound.rawValue : ruling.verdict.rawValue,
            answer: ruling.answer,
            sources: ruling.sources.compactMap { source in
                guard let page = source.page else { return nil }
                return ModelSource(page: page, quote: source.quote)
            },
            notes: ruling.notes
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(data: try encoder.encode(model), encoding: .utf8) ?? "{}"
    }

    // MARK: - Vision pass

    static let visionSystemPrompt = """
    You are Arbiter, a board game rules judge. You are given rulebook excerpts (text) AND images of the relevant rulebook pages. Use the images to read icons, symbols, maps, cards, diagrams, and anything the text extraction missed. Answer ONLY from this material.

    Respond with a single JSON object and nothing else (no markdown fences, no prose), with this exact shape:
    {"verdict": "FOUND_IN_RULEBOOK" | "CONFLICTING" | "NOT_FOUND", "answer": string or null, "sources": [{"page": integer, "quote": string or null, "observation": string or null}], "notes": string or null}

    Hard rules:
    - Each source must have exactly one of "quote" or "observation".
    - "quote" is text copied VERBATIM from an excerpt or read verbatim from a page image (10-60 words, no paraphrasing).
    - "observation" describes something visual on a page image (an icon, a diagram, a map region, card art) in 1-2 sentences. Only reference pages whose image you were actually given.
    - "page" is the page number from the excerpt header or image label. Rulebook pages often have DIFFERENT page numbers printed on the artwork — ignore those, always use the header/label number.
    - Quotes must be continuous text: no ellipses, no stitching separate sentences together.
    - If neither text nor images clearly answer the question, use "NOT_FOUND" with answer null. Never guess. Never answer from general board game knowledge.
    - "notes" is for brief caveats. Otherwise null.
    """

    /// Cheap check: does the question ask about something visual?
    public static func looksVisualQuestion(_ question: String) -> Bool {
        let keywords = ["icon", "symbol", "picture", "image", "illustration", "diagram",
                        "depicted", "drawn", "looks like", "look like", "shown on", "art ",
                        "artwork", "color of", "colour of", "what does the map", "on the map",
                        "on the board", "on the card", "on the tile"]
        let lowered = " " + question.lowercased() + " "
        return keywords.contains { lowered.contains($0) }
    }

    /// The vision pass: same retrieval, but the top pages are also rendered to
    /// images so the model can read icons, maps, and diagrams. Text quotes are
    /// still mechanically verified; visual observations are accepted only for
    /// pages whose image was actually sent, and are marked as visual (the page
    /// itself, one click away, is the evidence).
    public func askVision(question: String, game: Game, pages: [RulebookPage],
                          documentURLs: [URL], maxImages: Int = 4) async throws -> AskOutcome {
        let hits = Self.retrieve(question: question, pages: pages)

        // Pages to show: top hits first; for photo/short documents fall back to
        // the first pages of the last-attached document.
        var pagePlan: [(document: String, page: Int)] = []
        var seenPlanned = Set<String>()
        for hit in hits {
            let key = "\(hit.documentName)#\(hit.pageNumber)"
            if seenPlanned.insert(key).inserted {
                pagePlan.append((hit.documentName, hit.pageNumber))
            }
        }
        if pagePlan.isEmpty {
            for page in pages.prefix(maxImages) {
                pagePlan.append((page.documentName, page.pageNumber))
            }
        }
        pagePlan = Array(pagePlan.prefix(maxImages))

        let urlsByName = Dictionary(uniqueKeysWithValues: documentURLs.map { ($0.lastPathComponent, $0) })
        var images: [ImageAttachment] = []
        var imageLabels: [String] = []
        var sentPages = Set<Int>()
        for plan in pagePlan {
            guard let url = urlsByName[plan.document] else { continue }
            for rendered in PageRenderer.render(pages: [plan.page], of: url) {
                images.append(rendered.image)
                imageLabels.append("Image \(images.count): \(plan.document), page \(plan.page)")
                sentPages.insert(plan.page)
            }
        }

        guard !images.isEmpty else {
            // Nothing renderable; behave like the text pass.
            return try await ask(question: question, game: game, pages: pages)
        }

        var excerpts = ""
        for (offset, chunk) in hits.enumerated() {
            excerpts += "--- Excerpt \(offset + 1) | \(chunk.documentName) | page \(chunk.pageNumber) ---\n"
            excerpts += chunk.text + "\n\n"
        }

        let userMessage = """
        Game: \(game.displayName)
        Question: \(question)

        Attached page images:
        \(imageLabels.joined(separator: "\n"))

        Rulebook excerpts (text extraction of relevant pages):
        \(excerpts.isEmpty ? "(none)" : excerpts)
        """

        let raw = try await provider.complete(
            system: Self.visionSystemPrompt,
            messages: [ChatMessage(role: "user", content: userMessage)],
            images: images
        )
        let parsed = try Self.parseVisionRuling(raw)
        var ruling = Self.verifyVision(parsed, against: pages, sentPages: sentPages)
        ruling = await audited(ruling, question: question,
                               restrictions: Self.restrictions(question: question, hits: hits), pages: pages)
        ruling = Self.withClosestPassages(ruling, question: question, hits: hits)
        return AskOutcome(ruling: ruling, retrieved: hits, rawModelOutput: raw)
    }

    struct VisionModelSource: Codable {
        var page: Int
        var quote: String?
        var observation: String?
    }

    struct VisionModelRuling: Codable {
        var verdict: String
        var answer: String?
        var sources: [VisionModelSource]?
        var notes: String?
    }

    static func parseVisionRuling(_ raw: String) throws -> VisionModelRuling {
        guard let start = raw.firstIndex(of: "{"), let end = raw.lastIndex(of: "}"), start < end,
              let data = String(raw[start...end]).data(using: .utf8) else {
            throw ArbiterError.llmResponseUnparseable("Model did not return JSON: \(raw.prefix(200))")
        }
        do {
            return try JSONDecoder().decode(VisionModelRuling.self, from: data)
        } catch {
            throw ArbiterError.llmResponseUnparseable("Model JSON did not match the vision ruling contract: \(error.localizedDescription)")
        }
    }

    static func verifyVision(_ model: VisionModelRuling, against pages: [RulebookPage], sentPages: Set<Int>) -> Ruling {
        let pagesByNumber = Dictionary(grouping: pages, by: { $0.pageNumber })
        var verifiedSources: [RulingSource] = []
        var droppedCount = 0
        var seenQuotes = Set<String>()

        for source in model.sources ?? [] {
            if let quote = source.quote, !quote.isEmpty {
                let quoteKey = QuoteVerifier.normalize(quote)
                guard !seenQuotes.contains(quoteKey) else { continue }
                seenQuotes.insert(quoteKey)

                let candidatePages = [source.page, source.page - 1, source.page + 1]
                    .flatMap { pagesByNumber[$0] ?? [] }
                let anywhere = candidatePages.first(where: { QuoteVerifier.verify(quote: quote, in: $0.text) })
                    ?? pages.first(where: { QuoteVerifier.verify(quote: quote, in: $0.text) })
                if let match = anywhere {
                    verifiedSources.append(RulingSource(
                        kind: .rulebook, reference: match.documentName, page: match.pageNumber,
                        quote: quote, verified: true))
                } else if sentPages.contains(source.page) {
                    // The model read this off the page image (text extraction may
                    // have missed it, e.g. photos or stylized text). Keep it as a
                    // visual source — the page is the evidence.
                    let documentName = pagesByNumber[source.page]?.first?.documentName ?? ""
                    verifiedSources.append(RulingSource(
                        kind: .rulebook, reference: documentName, page: source.page,
                        quote: quote, verified: false, isVisual: true))
                } else {
                    droppedCount += 1
                }
            } else if let observation = source.observation, !observation.isEmpty {
                // Observations are only trusted for pages the model actually saw.
                guard sentPages.contains(source.page) else {
                    droppedCount += 1
                    continue
                }
                let documentName = pagesByNumber[source.page]?.first?.documentName ?? ""
                verifiedSources.append(RulingSource(
                    kind: .rulebook, reference: documentName, page: source.page,
                    quote: observation, verified: false, isVisual: true))
            } else {
                droppedCount += 1
            }
        }

        let verdict = Verdict(rawValue: model.verdict) ?? .notFound
        var notes = model.notes

        switch verdict {
        case .foundInRulebook, .conflicting:
            if verifiedSources.isEmpty {
                return Ruling(verdict: .notFound, answer: nil, sources: [],
                              notes: "The model's citations could not be verified, so the answer was withheld.")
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

    // MARK: - Second look

    /// A NOT_FOUND whose notes state the rule means the model knew the answer
    /// and could not cite it — the contract wants a verbatim quote, and copying
    /// exactly is what small models are worst at. Hand the note back and ask
    /// for the sentence. Verification still runs on whatever returns, so an
    /// invented quote is dropped exactly as before; the only thing that changes
    /// is that a real rule stops being thrown away.
    func secondLook(_ ruling: Ruling, question: String, game: Game,
                    hits: [TextChunk], pages: [RulebookPage]) async -> Ruling {
        guard ruling.verdict == .notFound, ruling.sources.isEmpty,
              let notes = ruling.notes, notes.count > 30 else { return ruling }
        // Search again with the note's own words: it carries the rulebook's
        // vocabulary for whatever the question's phrasing missed.
        let focused = Self.retrieve(question: "\(question) \(notes)", pages: pages)
        let message = """
        \(Self.rulingUserMessage(question: question, game: game, hits: focused.isEmpty ? hits : focused))
        You already read these excerpts and answered NOT_FOUND, but wrote this note:
        "\(notes)"

        If an excerpt above states that, answer FOUND_IN_RULEBOOK and copy the exact sentence that states it as your quote. If no excerpt states it, answer NOT_FOUND again — do not invent a quote.
        """
        guard let raw = try? await provider.complete(
            system: Self.systemPrompt,
            messages: [ChatMessage(role: "user", content: message)]),
            let parsed = try? Self.parseModelRuling(raw) else { return ruling }
        let retried = Self.verify(parsed, against: pages)
        guard retried.answer?.isEmpty == false, !retried.sources.isEmpty else { return ruling }
        return retried
    }

    // MARK: - Answer audit

    /// Verification proves a quote is really in the book. It cannot prove the
    /// answer follows from it — a small model will happily quote "you may not
    /// place more than 1 tile" and then answer "yes, you can place two".
    /// Judging support is a far easier task than producing the answer, so a
    /// second short pass catches the contradiction the first one made.
    static let checkSystemPrompt = """
    You are checking whether a board game rules answer is actually supported by the rulebook quotes it cites. You are strict and literal.

    Respond with a single JSON object and nothing else:
    {"supported": "yes" | "no", "reason": string}

    Answer "no" when:
    - The answer permits something a quote or listed rule forbids ("may not", "cannot", "never", "only", "no more than"), or forbids something they permit.
    - The answer states a number, cost, or limit that no quote states.
    - The quotes are about a different subject than the question.
    Answer "yes" only when the quotes plainly state what the answer claims. Keep "reason" to one short sentence.
    """

    struct ModelCheck: Codable {
        var supported: String
        var reason: String?
    }

    public static func checkUserMessage(question: String, ruling: Ruling, restrictions limits: [String] = []) -> String {
        var quotes = ""
        for (offset, source) in ruling.sources.enumerated() {
            quotes += "Quote \(offset + 1)\(source.page.map { " (page \($0))" } ?? ""): \(source.quote)\n"
        }
        let limitBlock = limits.isEmpty ? "" : """

        Other rules from the same pages — the answer must not contradict any of these:
        \(limits.map { "- " + $0 }.joined(separator: "\n"))
        """
        return """
        Question: \(question)

        Answer given: \(ruling.answer ?? "")

        Quotes cited:
        \(quotes)\(limitBlock)
        """
    }

    /// A failed audit withholds the claim but keeps the verified quotes on
    /// screen: showing the rule is more useful than a confident contradiction.
    static func applyCheck(_ ruling: Ruling, _ check: ModelCheck,
                           restrictions limits: [String] = [], pages: [RulebookPage] = []) -> Ruling {
        guard check.supported.lowercased().hasPrefix("n") else { return ruling }
        let reason = check.reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = (reason?.isEmpty == false) ? " (\(reason!))" : ""

        // The restriction that sank the answer is itself a real sentence from a
        // real page. Showing it beats showing nothing: the reader gets the rule
        // even though the model could not phrase the answer.
        var sources: [RulingSource] = []
        var seen = Set<String>()
        for limit in limits.prefix(2) {
            guard let page = pages.first(where: { QuoteVerifier.verify(quote: limit, in: $0.text) }),
                  seen.insert(QuoteVerifier.normalize(limit)).inserted else { continue }
            sources.append(RulingSource(kind: .rulebook, reference: page.documentName,
                                        page: page.pageNumber, quote: limit, verified: true))
        }
        for source in ruling.sources where seen.insert(QuoteVerifier.normalize(source.quote)).inserted {
            sources.append(source)
        }

        return Ruling(
            verdict: .conflicting,
            answer: nil,
            sources: sources,
            notes: "The answer didn't hold up against the rulebook, so it was withheld — read the rules below.\(suffix)"
        )
    }

    /// Never throws: an audit that fails to run leaves the ruling untouched
    /// rather than costing the user their answer.
    func audited(_ ruling: Ruling, question: String, restrictions limits: [String] = [],
                 pages: [RulebookPage] = []) async -> Ruling {
        guard let answer = ruling.answer, !answer.isEmpty, !ruling.sources.isEmpty,
              ruling.sources.contains(where: { $0.kind == .rulebook }) else { return ruling }
        do {
            let raw = try await provider.complete(
                system: Self.checkSystemPrompt,
                messages: [ChatMessage(role: "user", content: Self.checkUserMessage(question: question, ruling: ruling, restrictions: limits))]
            )
            guard let start = raw.firstIndex(of: "{"), let end = raw.lastIndex(of: "}"), start < end,
                  let data = String(raw[start...end]).data(using: .utf8),
                  let check = try? JSONDecoder().decode(ModelCheck.self, from: data) else { return ruling }
            return Self.applyCheck(ruling, check, restrictions: limits, pages: pages)
        } catch {
            return ruling
        }
    }

    // MARK: - Forum fallback

    static let forumSystemPrompt = """
    You are Arbiter, a board game rules judge. The official rulebook did not settle this question, so you are now reading community forum posts. Answer using ONLY the forum posts provided in the user message.

    Respond with a single JSON object and nothing else (no markdown fences, no prose), with this exact shape:
    {"verdict": "FOUND_IN_FORUMS" | "CONFLICTING" | "NOT_FOUND", "answer": string or null, "sources": [{"post": integer, "quote": string}], "notes": string or null}

    Hard rules:
    - Every claim in "answer" must be supported by at least one source whose "quote" is copied VERBATIM from a post: exact wording, no paraphrasing, no ellipses. Keep quotes between 10 and 60 words.
    - Each source's "post" is the post number shown in that post's header.
    - Community posts are opinions. Prefer posts that cite the rulebook, a designer, or a publisher. If posts genuinely disagree, use "CONFLICTING" and quote both sides.
    - If the posts don't answer the question, use "NOT_FOUND" with answer null. Never guess, never answer from general knowledge.
    - "notes" is for brief caveats (e.g. the answer comes from user consensus, not an official source). Otherwise null.
    """

    public struct ForumAskOutcome: Sendable {
        public var ruling: Ruling
        public var rawModelOutput: String?
    }

    /// Answers a question from BGG forum posts. Same mechanical honesty as the
    /// rulebook path: quotes are verified against the fetched post text.
    public func askForums(question: String, game: Game, threads: [ForumThread]) async throws -> ForumAskOutcome {
        let posts = threads.flatMap { thread in thread.posts.map { (thread: thread, post: $0) } }
        guard !posts.isEmpty else {
            let ruling = Ruling(verdict: .notFound, answer: nil, sources: [], notes: "No forum posts found to consult.")
            return ForumAskOutcome(ruling: ruling, rawModelOutput: nil)
        }

        var excerpts = ""
        for (offset, entry) in posts.enumerated() {
            excerpts += "--- Post \(offset + 1) | thread: \(entry.thread.title) | by \(entry.post.author) ---\n"
            excerpts += entry.post.text + "\n\n"
        }

        let userMessage = """
        Game: \(game.displayName)
        Question: \(question)

        Forum posts:
        \(excerpts)
        """

        let raw = try await provider.complete(
            system: Self.forumSystemPrompt,
            messages: [ChatMessage(role: "user", content: userMessage)]
        )
        let parsed = try Self.parseForumRuling(raw)
        let ruling = Self.verifyForums(parsed, posts: posts.map(\.post))
        return ForumAskOutcome(ruling: ruling, rawModelOutput: raw)
    }

    struct ForumModelSource: Codable {
        var post: Int
        var quote: String
    }

    struct ForumModelRuling: Codable {
        var verdict: String
        var answer: String?
        var sources: [ForumModelSource]?
        var notes: String?
    }

    static func parseForumRuling(_ raw: String) throws -> ForumModelRuling {
        guard let start = raw.firstIndex(of: "{"), let end = raw.lastIndex(of: "}"), start < end,
              let data = String(raw[start...end]).data(using: .utf8) else {
            throw ArbiterError.llmResponseUnparseable("Model did not return JSON: \(raw.prefix(200))")
        }
        do {
            return try JSONDecoder().decode(ForumModelRuling.self, from: data)
        } catch {
            throw ArbiterError.llmResponseUnparseable("Model JSON did not match the forum ruling contract: \(error.localizedDescription)")
        }
    }

    /// Quote verification for forum posts: check the claimed post first, then
    /// fall back to scanning all posts (the model sometimes mixes up numbers).
    static func verifyForums(_ model: ForumModelRuling, posts: [ForumPost]) -> Ruling {
        var verifiedSources: [RulingSource] = []
        var droppedCount = 0

        for source in model.sources ?? [] {
            var matched: ForumPost?
            let claimedIndex = source.post - 1
            if posts.indices.contains(claimedIndex),
               QuoteVerifier.verify(quote: source.quote, in: posts[claimedIndex].text) {
                matched = posts[claimedIndex]
            } else {
                matched = posts.first { QuoteVerifier.verify(quote: source.quote, in: $0.text) }
            }

            if let matched {
                verifiedSources.append(RulingSource(
                    kind: .forum,
                    reference: matched.url,
                    page: nil,
                    quote: source.quote,
                    verified: true,
                    author: matched.author,
                    fullText: matched.text
                ))
            } else {
                droppedCount += 1
            }
        }

        let verdict = Verdict(rawValue: model.verdict) ?? .notFound
        var notes = model.notes

        switch verdict {
        case .foundInForums, .conflicting:
            if verifiedSources.isEmpty {
                return Ruling(verdict: .notFound, answer: nil, sources: [],
                              notes: "The model's forum citations could not be verified against the fetched posts, so the answer was withheld.")
            }
            if droppedCount > 0 {
                let dropNote = "\(droppedCount) unverifiable citation(s) were dropped."
                notes = [notes, dropNote].compactMap { $0 }.joined(separator: " ")
            }
            return Ruling(verdict: verdict == .conflicting ? .conflicting : .foundInForums,
                          answer: model.answer, sources: verifiedSources, notes: notes)
        case .notFound, .foundInRulebook:
            return Ruling(verdict: .notFound, answer: nil, sources: [], notes: notes)
        }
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
        var seenQuotes = Set<String>()

        for source in model.sources ?? [] {
            // Models sometimes cite the same passage twice; keep one.
            let quoteKey = QuoteVerifier.normalize(source.quote)
            guard !seenQuotes.contains(quoteKey) else { continue }
            seenQuotes.insert(quoteKey)

            // Check the claimed page first, then neighbors, then everywhere:
            // models often cite the page number printed on the artwork, which
            // can differ arbitrarily from the real page (2-up spreads). A
            // verbatim quote is the trust anchor; the page just gets corrected.
            let candidatePages = [source.page, source.page - 1, source.page + 1]
                .flatMap { pagesByNumber[$0] ?? [] }
            let match = candidatePages.first { QuoteVerifier.verify(quote: source.quote, in: $0.text) }
                ?? pages.first { QuoteVerifier.verify(quote: source.quote, in: $0.text) }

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
