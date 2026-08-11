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

    public static func tokenize(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count > 1 }
    }

    private mutating func buildStatistics() {
        termFrequencies = chunks.map { chunk in
            var frequencies: [String: Int] = [:]
            for token in Self.tokenize(chunk.text) {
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

    /// Top-k chunks by BM25 score for the query.
    public func search(_ query: String, topK: Int = 8) -> [TextChunk] {
        let queryTerms = Self.tokenize(query)
        guard !queryTerms.isEmpty, !chunks.isEmpty else { return [] }

        let totalChunks = Double(chunks.count)
        var scores = [Double](repeating: 0, count: chunks.count)

        for term in Set(queryTerms) {
            guard let df = documentFrequency[term] else { continue }
            let idf = log((totalChunks - Double(df) + 0.5) / (Double(df) + 0.5) + 1)
            for index in 0..<chunks.count {
                guard let tf = termFrequencies[index][term] else { continue }
                let lengthNorm = 1 - Self.b + Self.b * Double(chunkLengths[index]) / max(averageLength, 1)
                scores[index] += idf * (Double(tf) * (Self.k1 + 1)) / (Double(tf) + Self.k1 * lengthNorm)
            }
        }

        return scores.enumerated()
            .filter { $0.element > 0 }
            .sorted { $0.element > $1.element }
            .prefix(topK)
            .map { chunks[$0.offset] }
    }
}
