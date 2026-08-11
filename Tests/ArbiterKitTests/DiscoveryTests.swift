import XCTest
@testable import ArbiterKit

final class DiscoveryTests: XCTestCase {
    // MARK: - DDG parsing

    func testParseResultsExtractsLinksAndTitles() {
        let html = """
        <div class="result">
        <a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fstonemaiergames.com%2Fwingspan%2Drules.pdf&amp;rut=abc">Wingspan <b>Rulebook</b> PDF</a>
        </div>
        <a class="result__a" href="https://example.com/direct-page">Direct Result</a>
        """
        let results = DDGSearchClient.parseResults(html: html)
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results[0].url.absoluteString, "https://stonemaiergames.com/wingspan-rules.pdf")
        XCTAssertEqual(results[0].title, "Wingspan Rulebook PDF")
        XCTAssertEqual(results[1].url.absoluteString, "https://example.com/direct-page")
    }

    func testResolveRedirectDecodesUddg() {
        let resolved = DDGSearchClient.resolveRedirect("//duckduckgo.com/l/?uddg=https%3A%2F%2Ffoo.com%2Fbar.pdf&rut=x")
        XCTAssertEqual(resolved, "https://foo.com/bar.pdf")
    }

    // MARK: - Candidate scoring

    func makeResult(_ urlString: String, title: String) -> SearchResult {
        SearchResult(title: title, url: URL(string: urlString)!)
    }

    func testDirectPDFOnRuleURLScoresHigh() {
        let game = Game(bggID: 1, name: "Wingspan", yearPublished: 2019)
        let candidate = RulebookDiscovery.score(
            makeResult("https://stonemaiergames.com/wingspan-rulebook.pdf", title: "Wingspan Rulebook"),
            game: game
        )
        XCTAssertNotNil(candidate)
        XCTAssertGreaterThanOrEqual(candidate!.score, 6)
    }

    func testNonPDFLinkRejected() {
        let game = Game(bggID: 1, name: "Wingspan", yearPublished: 2019)
        XCTAssertNil(RulebookDiscovery.score(
            makeResult("https://stonemaiergames.com/wingspan/", title: "Wingspan Rules"),
            game: game
        ))
    }

    func testBlockedDomainRejected() {
        let game = Game(bggID: 1, name: "Wingspan", yearPublished: 2019)
        XCTAssertNil(RulebookDiscovery.score(
            makeResult("https://boardgamegeek.com/filepage/wingspan-rules.pdf", title: "Wingspan Rules"),
            game: game
        ))
    }

    // MARK: - Verification

    func testTextMentionsGame() {
        let game = Game(bggID: 1, name: "Wingspan", yearPublished: 2019)
        XCTAssertTrue(RulebookDiscovery.textMentionsGame("Welcome to WINGSPAN, a bird game.", game: game))
        XCTAssertFalse(RulebookDiscovery.textMentionsGame("Catan base rules for trading.", game: game))
    }

    func testTextMentionsGameMultiWordTolerance() {
        let game = Game(bggID: 1, name: "The Castles of Burgundy", yearPublished: 2011)
        // "castles" + "burgundy" are the significant tokens; both present.
        XCTAssertTrue(RulebookDiscovery.textMentionsGame("The Castles of Burgundy rulebook", game: game))
        // Only one of two present → fails.
        XCTAssertFalse(RulebookDiscovery.textMentionsGame("Burgundy wine appreciation guide", game: game))
    }

    func testLanguageGate() {
        let english = String(repeating: "On your turn you take one action and resolve bird powers. ", count: 10)
        XCTAssertTrue(RulebookDiscovery.looksEnglish(english))
        let bulgarian = String(repeating: "На своя ход играчът избира едно от четирите действия в играта. ", count: 10)
        XCTAssertFalse(RulebookDiscovery.looksEnglish(bulgarian))
        XCTAssertTrue(RulebookDiscovery.looksEnglish("short")) // too little to judge
    }

    func testNonEnglishSuffixDetection() {
        XCTAssertTrue(RulebookDiscovery.hasNonEnglishSuffix("Brass-Birmingham-Rulebook-DE-2018.07.11.pdf"))
        XCTAssertTrue(RulebookDiscovery.hasNonEnglishSuffix("rules_fr.pdf"))
        XCTAssertFalse(RulebookDiscovery.hasNonEnglishSuffix("Brass-Birmingham-Rulebook.pdf"))
        XCTAssertFalse(RulebookDiscovery.hasNonEnglishSuffix("spirit-island-rules.pdf"))
    }

    func testHTMLPageScoring() {
        let game = Game(bggID: 1, name: "Brass: Birmingham", yearPublished: 2018)
        XCTAssertNotNil(RulebookDiscovery.scoreHTMLPage(
            makeResult("https://roxley.com/products/brass-birmingham", title: "Brass: Birmingham — Roxley Games"),
            game: game
        ))
        XCTAssertNil(RulebookDiscovery.scoreHTMLPage(
            makeResult("https://example.com/blog/top-10-games", title: "Top 10 games"),
            game: game
        ))
    }

    func testPDFMagicBytes() {
        XCTAssertTrue(RulebookDiscovery.looksLikePDF(Data("%PDF-1.7 rest".utf8)))
        XCTAssertFalse(RulebookDiscovery.looksLikePDF(Data("<html>".utf8)))
    }

    func testSanitizedFileName() {
        let game = Game(bggID: 1, name: "The Castles of Burgundy", yearPublished: 2011)
        XCTAssertEqual(
            RulebookDiscovery.sanitizedFileName(for: game, from: URL(string: "https://x.com/cob_rules.pdf")!),
            "cob_rules.pdf"
        )
        XCTAssertEqual(
            RulebookDiscovery.sanitizedFileName(for: game, from: URL(string: "https://x.com/download?id=9")!),
            "castles-burgundy-rulebook.pdf"
        )
    }
}
