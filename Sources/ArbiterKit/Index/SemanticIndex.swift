import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

/// Meaning-based retrieval, to sit alongside the word-based kind.
///
/// BM25 counts words, so a question phrased in the player's language misses a
/// rule phrased in the publisher's: "left unused on place field" shares almost
/// nothing with "Do not remove Character Tiles from actions you have not used
/// yet", and the stemmer makes it worse — unused, used and use are three
/// different tokens. Sentence embeddings put those near each other because
/// they mean the same thing.
///
/// macOS ships the model (NLEmbedding), so this costs no download and no
/// server. Where it is unavailable, `init` returns nil and search stays purely
/// lexical rather than failing.
public struct SemanticIndex: Sendable {
    private let vectors: [[Double]]

    public init?(chunks: [TextChunk], cacheDirectory: URL? = SemanticIndex.defaultCacheDirectory) {
        #if canImport(NaturalLanguage)
        guard !chunks.isEmpty, let model = NLEmbedding.sentenceEmbedding(for: .english) else { return nil }

        // Embedding every chunk takes a couple of seconds, and a rulebook does
        // not change between questions. Do it once per book, not once per ask.
        let cacheFile = cacheDirectory.map { $0.appendingPathComponent(Self.key(for: chunks) + ".vectors") }
        if let cacheFile, let cached = Self.load(cacheFile, expecting: chunks.count) {
            vectors = cached
            return
        }

        var built: [[Double]] = []
        built.reserveCapacity(chunks.count)
        for chunk in chunks {
            built.append(Self.embed(chunk.text, with: model))
        }
        guard built.contains(where: { !$0.isEmpty }) else { return nil }
        vectors = built
        if let cacheFile { Self.save(built, to: cacheFile) }
        #else
        return nil
        #endif
    }

    public static var defaultCacheDirectory: URL? {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".arbiter/cache/embeddings")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Identity of a rulebook, for cache purposes: its text, not its filename.
    static func key(for chunks: [TextChunk]) -> String {
        let joined = chunks.map(\.text).joined(separator: "\u{1}")
        #if canImport(CryptoKit)
        return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
        #else
        return String(joined.hashValue)
        #endif
    }

    /// Float32 on disk: half the size, and the extra precision buys nothing
    /// when the result is a ranking.
    static func save(_ vectors: [[Double]], to file: URL) {
        var data = Data()
        var count = UInt32(vectors.count)
        var width = UInt32(vectors.first?.count ?? 0)
        withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &width) { data.append(contentsOf: $0) }
        for vector in vectors {
            var padded = vector.map { Float($0) }
            padded += Array(repeating: 0, count: max(0, Int(width) - padded.count))
            padded.withUnsafeBufferPointer { data.append(Data(buffer: $0)) }
        }
        try? data.write(to: file)
    }

    static func load(_ file: URL, expecting count: Int) -> [[Double]]? {
        guard let data = try? Data(contentsOf: file), data.count > 8 else { return nil }
        let header = data.withUnsafeBytes { pointer -> (UInt32, UInt32) in
            (pointer.loadUnaligned(fromByteOffset: 0, as: UInt32.self),
             pointer.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
        }
        guard Int(header.0) == count, header.1 > 0 else { return nil }
        let width = Int(header.1)
        guard data.count == 8 + count * width * 4 else { return nil }
        var vectors: [[Double]] = []
        vectors.reserveCapacity(count)
        data.withUnsafeBytes { pointer in
            for index in 0..<count {
                var vector = [Double]()
                vector.reserveCapacity(width)
                for position in 0..<width {
                    let offset = 8 + (index * width + position) * 4
                    vector.append(Double(pointer.loadUnaligned(fromByteOffset: offset, as: Float.self)))
                }
                vectors.append(vector)
            }
        }
        return vectors
    }

    #if canImport(NaturalLanguage)
    /// A chunk is longer than one sentence, and the model is a sentence model,
    /// so a chunk is the average of the sentences it contains.
    static func embed(_ text: String, with model: NLEmbedding) -> [Double] {
        var total: [Double] = []
        var count = 0
        for sentence in Oracle.sentences(in: text) where sentence.count > 12 {
            guard let vector = model.vector(for: sentence) else { continue }
            if total.isEmpty { total = vector } else {
                for index in 0..<min(total.count, vector.count) { total[index] += vector[index] }
            }
            count += 1
        }
        guard count > 0 else { return model.vector(for: text) ?? [] }
        return total.map { $0 / Double(count) }
    }
    #endif

    /// Chunk indices, most similar first.
    public func rank(_ query: String) -> [Int] {
        #if canImport(NaturalLanguage)
        guard let model = NLEmbedding.sentenceEmbedding(for: .english) else { return [] }
        let q = Self.embed(query, with: model)
        guard !q.isEmpty else { return [] }
        return vectors.enumerated()
            .compactMap { index, vector -> (Int, Double)? in
                guard !vector.isEmpty else { return nil }
                return (index, Self.cosine(q, vector))
            }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
        #else
        return []
        #endif
    }

    static func cosine(_ a: [Double], _ b: [Double]) -> Double {
        let count = min(a.count, b.count)
        guard count > 0 else { return 0 }
        var dot = 0.0, na = 0.0, nb = 0.0
        for index in 0..<count {
            dot += a[index] * b[index]
            na += a[index] * a[index]
            nb += b[index] * b[index]
        }
        return dot / max((na * nb).squareRoot(), 1e-9)
    }
}

/// Merges two rankings without needing their scores to be comparable.
///
/// Reciprocal rank fusion: each list contributes 1/(k + rank), so a passage
/// both methods like beats one that only a single method loves. Lexical search
/// is better at exact terms like "Technology Tile"; semantic search is better
/// at paraphrase and typos. Neither wins outright, which is the point.
public func fuseRankings(_ rankings: [[Int]], k: Double = 60, limit: Int) -> [Int] {
    var scores: [Int: Double] = [:]
    for ranking in rankings {
        for (position, index) in ranking.enumerated() {
            scores[index, default: 0] += 1 / (k + Double(position + 1))
        }
    }
    return scores.sorted { $0.value > $1.value || ($0.value == $1.value && $0.key < $1.key) }
        .prefix(limit)
        .map(\.key)
}
