import ArbiterKit
import Foundation

/// Minimal ANSI output helpers.
enum Terminal {
    static var useColor: Bool { isatty(fileno(stdout)) != 0 }

    static func paint(_ text: String, _ code: String) -> String {
        useColor ? "\u{1B}[\(code)m\(text)\u{1B}[0m" : text
    }

    static func info(_ message: String) { print(paint(message, "2")) }
    static func warn(_ message: String) { print(paint(message, "33")) }
    static func success(_ message: String) { print(paint(message, "32")) }

    static func printTeaching(_ outcome: Oracle.TeachOutcome) {
        print("")
        print(paint("📖 EXPLANATION (from the \(outcome.usedFullRulebook ? "full rulebook" : "most relevant sections"))", "1;34"))
        print("")
        print(outcome.text)
        print("")
        if !outcome.citedPages.isEmpty {
            print(paint("Cited pages: \(outcome.citedPages.map(String.init).joined(separator: ", "))", "2"))
        }
        if !outcome.invalidCitations.isEmpty {
            print(paint("Warning: cited non-existent page(s) \(outcome.invalidCitations.map(String.init).joined(separator: ", ")) — treat those claims with care.", "33"))
        }
        print("")
    }

    static func printRuling(_ ruling: Ruling, showFullPosts: Bool = false) {
        print("")
        switch ruling.verdict {
        case .foundInRulebook:
            print(paint("✔ ANSWER (from the rulebook)", "1;32"))
        case .foundInForums:
            print(paint("~ COMMUNITY ANSWER (not official)", "1;33"))
        case .conflicting:
            print(paint("⚠ CONFLICTING RULES FOUND", "1;33"))
        case .notFound:
            print(paint("✘ NOT FOUND", "1;31"))
            print("I couldn't find a verified answer to this in the rulebook. I'm not sure — don't take my word for it.")
        }

        if let answer = ruling.answer, !answer.isEmpty {
            print("")
            print(answer)
        }

        if !ruling.sources.isEmpty {
            print("")
            print(paint("Sources:", "1"))
            for source in ruling.sources {
                var location = source.page.map { "\(source.reference), page \($0)" } ?? source.reference
                if let author = source.author { location = "\(author) — \(location)" }
                let badge: String
                if source.isVisual == true {
                    badge = paint("[visual — check the page yourself]", "33")
                } else {
                    badge = source.verified ? paint("[verified]", "32") : paint("[unverified]", "33")
                }
                print("  • \(location) \(badge)")
                print("    \(paint("“\(source.quote)”", "36"))")
                if showFullPosts, let fullText = source.fullText {
                    print(paint("    ┌ full post ────", "2"))
                    for line in fullText.split(separator: "\n", omittingEmptySubsequences: false) {
                        print(paint("    │ ", "2") + String(line))
                    }
                    print(paint("    └───────────────", "2"))
                }
            }
        }

        if let notes = ruling.notes, !notes.isEmpty {
            print("")
            print(paint("Note: \(notes)", "2"))
        }
        print("")
    }
}
