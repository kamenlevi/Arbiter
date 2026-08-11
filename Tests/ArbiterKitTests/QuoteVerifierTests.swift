import XCTest
@testable import ArbiterKit

final class QuoteVerifierTests: XCTestCase {
    let pageText = """
    On your turn you take exactly one of four actions:
    play a bird, gain food, lay eggs, or draw cards.
    """

    func testExactQuoteVerifies() {
        XCTAssertTrue(QuoteVerifier.verify(quote: "you take exactly one of four actions", in: pageText))
    }

    func testWhitespaceAndCaseDifferencesStillVerify() {
        XCTAssertTrue(QuoteVerifier.verify(
            quote: "You  take exactly ONE of\nfour actions",
            in: pageText
        ))
    }

    func testFabricatedQuoteFails() {
        XCTAssertFalse(QuoteVerifier.verify(quote: "you may take two actions per turn", in: pageText))
    }

    func testTooShortQuoteFails() {
        // Tiny quotes match everywhere and prove nothing.
        XCTAssertFalse(QuoteVerifier.verify(quote: "turn", in: pageText))
    }

    func testCurlyQuotesNormalize() {
        let source = "A player\u{2019}s bird may not attack twice."
        XCTAssertTrue(QuoteVerifier.verify(quote: "a player's bird may not attack", in: source))
    }

    func testVerdictDowngradeWhenNoQuoteSurvives() {
        let model = Oracle.ModelRuling(
            verdict: "FOUND_IN_RULEBOOK",
            answer: "You can take two actions.",
            sources: [Oracle.ModelSource(page: 1, quote: "you may take two actions every single turn")],
            notes: nil
        )
        let pages = [RulebookPage(documentName: "rules.pdf", pageNumber: 1, text: pageText)]
        let ruling = Oracle.verify(model, against: pages)
        XCTAssertEqual(ruling.verdict, .notFound)
        XCTAssertNil(ruling.answer)
    }

    func testVerifiedQuoteKeepsVerdict() {
        let model = Oracle.ModelRuling(
            verdict: "FOUND_IN_RULEBOOK",
            answer: "Exactly one action per turn.",
            sources: [Oracle.ModelSource(page: 1, quote: "you take exactly one of four actions")],
            notes: nil
        )
        let pages = [RulebookPage(documentName: "rules.pdf", pageNumber: 1, text: pageText)]
        let ruling = Oracle.verify(model, against: pages)
        XCTAssertEqual(ruling.verdict, .foundInRulebook)
        XCTAssertEqual(ruling.sources.count, 1)
        XCTAssertTrue(ruling.sources[0].verified)
    }

    func testOffByOnePageStillVerifies() {
        let model = Oracle.ModelRuling(
            verdict: "FOUND_IN_RULEBOOK",
            answer: "Exactly one action per turn.",
            sources: [Oracle.ModelSource(page: 2, quote: "you take exactly one of four actions")],
            notes: nil
        )
        let pages = [RulebookPage(documentName: "rules.pdf", pageNumber: 1, text: pageText)]
        let ruling = Oracle.verify(model, against: pages)
        XCTAssertEqual(ruling.verdict, .foundInRulebook)
        XCTAssertEqual(ruling.sources[0].page, 1)
    }

    func testModelJSONParsing() throws {
        let raw = """
        Here is my ruling:
        {"verdict":"NOT_FOUND","answer":null,"sources":[],"notes":"The rulebook does not cover this."}
        """
        let parsed = try Oracle.parseModelRuling(raw)
        XCTAssertEqual(parsed.verdict, "NOT_FOUND")
        XCTAssertNil(parsed.answer)
    }
}
