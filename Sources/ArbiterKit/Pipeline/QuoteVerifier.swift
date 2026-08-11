import Foundation

/// Mechanical verification that a quote actually appears in a source document.
/// This is the trust core of Arbiter: the model cannot fabricate a citation
/// that survives this check.
public enum QuoteVerifier {
    /// Normalizes text so that whitespace, case, and PDF ligature/punctuation
    /// noise don't cause false negatives on genuine quotes.
    public static func normalize(_ text: String) -> String {
        let lowered = text.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{201C}", with: "\"")
            .replacingOccurrences(of: "\u{201D}", with: "\"")
            .replacingOccurrences(of: "\u{00AD}", with: "") // soft hyphen
            .replacingOccurrences(of: "\u{FB01}", with: "fi")
            .replacingOccurrences(of: "\u{FB02}", with: "fl")
        let collapsed = lowered
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return collapsed
    }

    /// True if `quote` appears verbatim (modulo normalization) in `source`.
    public static func verify(quote: String, in source: String) -> Bool {
        let normalizedQuote = normalize(quote)
        guard normalizedQuote.count >= 10 else { return false }
        return normalize(source).contains(normalizedQuote)
    }
}
