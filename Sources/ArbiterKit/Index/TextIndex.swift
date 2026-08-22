import Foundation

/// A chunk of rulebook text with its provenance.
public struct TextChunk: Sendable {
    public var documentName: String
    public var pageNumber: Int
    public var text: String
}

/// Lexical (BM25) index over rulebook chunks. Embeddings can be layered in
/// later; BM25 needs no model and works well on rules terminology.
public struct TextIndex: Sendable {
    public private(set) var chunks: [TextChunk] = []
    private var termFrequencies: [[String: Int]] = []
    private var tokenSequences: [[String]] = []
    private var documentFrequency: [String: Int] = [:]
    private var chunkLengths: [Int] = []
    private var averageLength: Double = 0

    private static let k1 = 1.4
    private static let b = 0.75

    public init(pages: [RulebookPage], chunkSize: Int = 1200, overlap: Int = 200) {
        for page in pages {
            for piece in Self.split(page.text, chunkSize: chunkSize, overlap: overlap) {
                chunks.append(TextChunk(documentName: page.documentName, pageNumber: page.pageNumber, text: piece))
            }
        }
        buildStatistics()
    }

    static func split(_ text: String, chunkSize: Int, overlap: Int) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard trimmed.count > chunkSize else { return [trimmed] }

        var pieces: [String] = []
        var start = trimmed.startIndex
        while start < trimmed.endIndex {
            let end = trimmed.index(start, offsetBy: chunkSize, limitedBy: trimmed.endIndex) ?? trimmed.endIndex
            pieces.append(String(trimmed[start..<end]))
            if end == trimmed.endIndex { break }
            start = trimmed.index(end, offsetBy: -overlap, limitedBy: trimmed.startIndex) ?? trimmed.startIndex
        }
        return pieces
    }

    /// Conservative suffix stripping so a player's wording reaches the
    /// rulebook's: "technologies"/"Technology" and "placing"/"place"/"places"
    /// collapse to one form. Lexical mismatch is the most common reason a rule
    /// is present in the book but never retrieved.
    public static func stem(_ token: String) -> String {
        var t = token
        if t.count > 4, t.hasSuffix("ies") { t = t.dropLast(3) + "y" }
        else if t.count > 4, t.hasSuffix("es") { t = String(t.dropLast()) }
        else if t.count > 3, t.hasSuffix("s"), !t.hasSuffix("ss") { t = String(t.dropLast()) }
        if t.count > 5, t.hasSuffix("ing") { t = String(t.dropLast(3)) }
        else if t.count > 4, t.hasSuffix("ed") { t = String(t.dropLast(2)) }
        if t.count > 4, t.hasSuffix("e") || t.hasSuffix("y") { t = String(t.dropLast()) }
        return t
    }

    /// Words as written, for anything that must survive round-tripping —
    /// filenames, display, matching against literal text.
    public static func words(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count > 1 }
    }

    /// Words that carry no subject matter. BM25 handles them through idf, but
    /// anything that counts raw overlap must drop them: "See below for details
    /// on the events" scored a match against "unused on place field" purely on
    /// the word "on".
    public static let stopwords: Set<String> = [
        "the", "and", "or", "of", "to", "in", "on", "at", "for", "with", "from", "by", "as",
        "is", "are", "was", "were", "be", "been", "it", "its", "this", "that", "these", "those",
        "you", "your", "we", "they", "he", "she", "if", "then", "than", "but", "not", "no",
        "do", "does", "did", "can", "may", "will", "would", "should", "could", "have", "has",
        "had", "what", "which", "who", "when", "where", "how", "all", "any", "each", "one",
        "some", "such", "only", "own", "same", "so", "up", "out", "about", "into", "over",
        "after", "before", "there", "here", "also", "them", "their", "his", "her", "our",
    ].map(stem).reduce(into: Set<String>()) { $0.insert($1) }

    /// Stemmed tokens with the empty words removed.
    public static func contentTokens(_ text: String) -> [String] {
        tokenize(text).filter { !stopwords.contains($0) }
    }

    public static func tokenize(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count > 1 }
            .map(stem)
    }

    private mutating func buildStatistics() {
        tokenSequences = chunks.map { Self.tokenize($0.text) }
        termFrequencies = tokenSequences.map { tokens in
            var frequencies: [String: Int] = [:]
            for token in tokens {
                frequencies[token, default: 0] += 1
            }
            return frequencies
        }
        chunkLengths = termFrequencies.map { $0.values.reduce(0, +) }
        averageLength = chunkLengths.isEmpty ? 0 : Double(chunkLengths.reduce(0, +)) / Double(chunkLengths.count)
        documentFrequency = [:]
        for frequencies in termFrequencies {
            for term in frequencies.keys {
                documentFrequency[term, default: 0] += 1
            }
        }
    }

    /// How often the query's adjacent word pairs appear adjacent in a chunk.
    ///
    /// Bag-of-words scoring cannot tell "what are Technology Tiles" from a list
    /// that happens to mention technology and tiles separately — a short
    /// bankruptcy list outranked the section that defines them. Rewarding the
    /// intact phrase puts the passage that actually discusses the thing first.
    private func phraseHits(_ queryTerms: [String], _ index: Int) -> Int {
        guard queryTerms.count > 1 else { return 0 }
        let tokens = tokenSequences[index]
        guard tokens.count > 1 else { return 0 }
        var hits = 0
        for pair in zip(queryTerms, queryTerms.dropFirst()) {
            for position in 0..<(tokens.count - 1) where tokens[position] == pair.0 && tokens[position + 1] == pair.1 {
                hits += 1
            }
        }
        return hits
    }

    /// BM25 over weighted terms; chunk indices, best first.
    func rank(_ weights: [String: Double], phrase: [String] = []) -> [Int] {
        let totalChunks = Double(chunks.count)
        var scores = [Double](repeating: 0, count: chunks.count)

        for (term, weight) in weights {
            guard let df = documentFrequency[term] else { continue }
            let idf = log((totalChunks - Double(df) + 0.5) / (Double(df) + 0.5) + 1)
            for index in 0..<chunks.count {
                guard let tf = termFrequencies[index][term] else { continue }
                let lengthNorm = 1 - Self.b + Self.b * Double(chunkLengths[index]) / max(averageLength, 1)
                scores[index] += weight * (idf * (Double(tf) * (Self.k1 + 1)) / (Double(tf) + Self.k1 * lengthNorm))
            }
        }

        if !phrase.isEmpty {
            for index in 0..<chunks.count where scores[index] > 0 {
                scores[index] += 1.5 * Double(phraseHits(phrase, index))
            }
        }

        return scores.enumerated()
            .filter { $0.element > 0 }
            .sorted { $0.element > $1.element }
            .map(\.offset)
    }

    /// Terms worth borrowing from the passages the question already found —
    /// the rulebook's own vocabulary for whatever is being asked about.
    func expansionTerms(seeds: [Int], excluding asked: Set<String>, limit: Int = 8) -> [String] {
        let totalChunks = Double(chunks.count)
        var candidates: [String: Double] = [:]
        for index in seeds {
            for (term, tf) in termFrequencies[index] {
                guard !asked.contains(term), term.count >= 3 else { continue }
                let df = Double(documentFrequency[term] ?? 1)
                guard df <= totalChunks * 0.5 else { continue }
                let idf = log((totalChunks - df + 0.5) / (df + 0.5) + 1)
                candidates[term, default: 0] += Double(tf) * idf
            }
        }
        return candidates.sorted { $0.value > $1.value }.prefix(limit).map(\.key)
    }

    /// Top-k chunks for the query, asked twice: once in the player's words,
    /// then again enriched with the rulebook's own terms for the same subject.
    public func search(_ query: String, topK: Int = 8) -> [TextChunk] {
        searchIndices(query, topK: topK).map { chunks[$0] }
    }

    /// The same search, as chunk indices, so rankings can be fused with others.
    public func searchIndices(_ query: String, topK: Int = 8) -> [Int] {
        let queryTerms = Self.tokenize(query)
        guard !queryTerms.isEmpty, !chunks.isEmpty else { return [] }

        let asked = Set(queryTerms)
        var weights = Dictionary(uniqueKeysWithValues: asked.map { ($0, 1.0) })
        let first = rank(weights, phrase: queryTerms)
        guard !first.isEmpty else { return [] }

        for term in expansionTerms(seeds: Array(first.prefix(3)), excluding: asked) {
            weights[term] = 0.35
        }
        let second = rank(weights, phrase: queryTerms)

        // Literal matches stay on top; expansion only adds what they missed.
        var ordered: [Int] = []
        var seen = Set<Int>()
        for index in first.prefix(3) + second where seen.insert(index).inserted {
            ordered.append(index)
        }
        return Array(ordered.prefix(topK))
    }
}
