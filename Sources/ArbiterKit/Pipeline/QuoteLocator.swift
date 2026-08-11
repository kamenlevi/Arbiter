import Foundation

/// Locates a quote inside a page's raw text and returns the exact NSRange
/// (UTF-16, as PDFKit expects) covering it — tolerant of the same noise
/// QuoteVerifier tolerates: case, whitespace runs, line breaks, curly quotes,
/// soft hyphens, and fi/fl ligatures. This is what makes citation highlighting
/// mechanically reliable instead of depending on PDFKit's literal text search.
public enum QuoteLocator {
    /// Builds a normalized copy of `text` alongside a map from each normalized
    /// character to the UTF-16 offset of the original character it came from.
    static func normalizedWithMap(_ text: String) -> (normalized: String, map: [Int]) {
        var normalized = ""
        var map: [Int] = []
        var pendingSpace = false
        var utf16Offset = 0

        for character in text {
            let characterLength = String(character).utf16.count
            defer { utf16Offset += characterLength }

            let replaced: String
            switch character {
            case "\u{2019}", "\u{2018}": replaced = "'"
            case "\u{201C}", "\u{201D}": replaced = "\""
            case "\u{00AD}": replaced = "" // soft hyphen
            case "\u{FB01}": replaced = "fi"
            case "\u{FB02}": replaced = "fl"
            default: replaced = String(character).lowercased()
            }

            if replaced.isEmpty { continue }
            if replaced.rangeOfCharacter(from: .whitespacesAndNewlines) != nil,
               replaced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                pendingSpace = true
                continue
            }
            if pendingSpace {
                if !normalized.isEmpty {
                    normalized.append(" ")
                    map.append(utf16Offset)
                }
                pendingSpace = false
            }
            for scalar in replaced {
                normalized.append(scalar)
                map.append(utf16Offset)
            }
        }
        return (normalized, map)
    }

    /// UTF-16 range of `quote` within `pageText`, or nil if absent.
    public static func range(ofQuote quote: String, inPageText pageText: String) -> NSRange? {
        let (normalizedQuote, _) = normalizedWithMap(quote)
        guard normalizedQuote.count >= 5 else { return nil }
        let (normalizedText, map) = normalizedWithMap(pageText)
        guard let match = normalizedText.range(of: normalizedQuote) else { return nil }

        let startIndex = normalizedText.distance(from: normalizedText.startIndex, to: match.lowerBound)
        let endIndex = normalizedText.distance(from: normalizedText.startIndex, to: match.upperBound) - 1
        guard startIndex < map.count, endIndex < map.count else { return nil }

        let startUTF16 = map[startIndex]
        // End: offset of the last matched character + its length in the original.
        let lastOriginalOffset = map[endIndex]
        let nsText = pageText as NSString
        let lastLength = lastOriginalOffset < nsText.length
            ? nsText.rangeOfComposedCharacterSequence(at: lastOriginalOffset).length
            : 1
        let length = lastOriginalOffset + lastLength - startUTF16
        guard length > 0, startUTF16 + length <= nsText.length else { return nil }
        return NSRange(location: startUTF16, length: length)
    }
}
