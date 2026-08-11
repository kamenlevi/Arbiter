import Foundation

/// The answer contract. Every response from Arbiter conforms to this shape,
/// and the pipeline enforces it mechanically: no verified quote, no answer.
public enum Verdict: String, Codable, Sendable {
    case foundInRulebook = "FOUND_IN_RULEBOOK"
    case foundInForums = "FOUND_IN_FORUMS"
    case conflicting = "CONFLICTING"
    case notFound = "NOT_FOUND"
}

public enum SourceKind: String, Codable, Sendable {
    case rulebook
    case forum
}

public struct RulingSource: Codable, Sendable {
    public var kind: SourceKind
    /// Rulebook file name or forum URL.
    public var reference: String
    /// 1-based page number for rulebook sources.
    public var page: Int?
    /// Verbatim quote supporting the answer.
    public var quote: String
    /// True once the quote has been string-matched against the source document.
    public var verified: Bool
    /// Author of a forum post, when the source is a forum answer.
    public var author: String?
    /// Complete text of a forum post, for expanded display.
    public var fullText: String?
    /// True when this source is a visual observation of a page image (cannot be
    /// mechanically verified like a text quote; the page itself is the evidence).
    public var isVisual: Bool?

    public init(kind: SourceKind, reference: String, page: Int?, quote: String, verified: Bool,
                author: String? = nil, fullText: String? = nil, isVisual: Bool? = nil) {
        self.kind = kind
        self.reference = reference
        self.page = page
        self.quote = quote
        self.verified = verified
        self.author = author
        self.fullText = fullText
        self.isVisual = isVisual
    }
}

public struct Ruling: Codable, Sendable {
    public var verdict: Verdict
    public var answer: String?
    public var sources: [RulingSource]
    public var notes: String?

    public init(verdict: Verdict, answer: String?, sources: [RulingSource], notes: String? = nil) {
        self.verdict = verdict
        self.answer = answer
        self.sources = sources
        self.notes = notes
    }
}
