import XCTest
@testable import ArbiterKit

final class OracleTests: XCTestCase {
    /// The Orléans failure: the model quoted "you may not place more than 1
    /// Technology Tile at one Place" and answered "yes, two can be placed".
    func testFailedAuditWithholdsTheAnswerButKeepsTheQuote() {
        let ruling = Ruling(
            verdict: .foundInRulebook,
            answer: "Yes, two technologies can be placed in one place.",
            sources: [RulingSource(kind: .rulebook, reference: "orleans.pdf", page: 9,
                                   quote: "You may not place more than 1 Technology Tile at one Place.", verified: true)],
            notes: nil)
        let audited = Oracle.applyCheck(ruling, Oracle.ModelCheck(supported: "no", reason: "The quote forbids more than one tile per Place."),
                                        restrictions: [], pages: [])
        XCTAssertEqual(audited.verdict, .conflicting)
        XCTAssertNil(audited.answer)
        XCTAssertEqual(audited.sources.count, 1, "the verified quote must survive so the player can read the rule")
        XCTAssertTrue(audited.notes?.contains("didn't hold up") == true)
    }

    func testPassingAuditLeavesTheRulingAlone() {
        let ruling = Ruling(verdict: .foundInRulebook, answer: "Yes.",
                            sources: [RulingSource(kind: .rulebook, reference: "a.pdf", page: 1, quote: "You may.", verified: true)],
                            notes: nil)
        XCTAssertEqual(Oracle.applyCheck(ruling, Oracle.ModelCheck(supported: "yes", reason: "")).answer, "Yes.")
    }
}


extension OracleTests {
    /// The rule the model skipped is the one worth showing.
    func testRestrictionsSurfaceTheSentenceThatForbidsIt() {
        let hits = [TextChunk(documentName: "orleans.pdf", pageNumber: 6, text:
            "Technology: You can place the Technology Tile on an Action Space of your choice to replace the required Character Tile. " +
            "- The first Technology Tile you place in a game must replace a Farmer. " +
            "- You may not place more than 1 Technology Tile at one Place.")]
        let found = Oracle.restrictions(question: "can you place two technologies in one place", hits: hits)
        XCTAssertTrue(found.contains { $0.contains("may not place more than 1 Technology Tile") },
                      "the governing restriction must reach the model and the auditor")
    }

    func testRejectedAnswerShowsTheRestrictionItContradicted() {
        let page = RulebookPage(documentName: "orleans.pdf", pageNumber: 6,
                                text: "You may not place more than 1 Technology Tile at one Place.")
        let ruling = Ruling(verdict: .foundInRulebook, answer: "Yes, two can be placed.",
                            sources: [], notes: nil)
        let audited = Oracle.applyCheck(ruling, Oracle.ModelCheck(supported: "no", reason: nil),
                                        restrictions: ["You may not place more than 1 Technology Tile at one Place."],
                                        pages: [page])
        XCTAssertEqual(audited.sources.first?.quote, "You may not place more than 1 Technology Tile at one Place.")
        XCTAssertTrue(audited.sources.first?.verified == true)
    }
}


extension OracleTests {
    /// A NOT_FOUND must not editorialise about what the book contains; two of
    /// them in a row once claimed opposite things. Real sentences instead.
    func testNotFoundShowsRealSentencesNotModelProse() {
        let hits = [TextChunk(documentName: "orleans.pdf", pageNumber: 2, text:
            "Remove the Followers of the unused player color from the game. Remove 2 each of the neutral Farmer and Boatman Character Tiles from the game.")]
        let ruling = Oracle.withClosestPassages(
            Ruling(verdict: .notFound, answer: nil, sources: [],
                   notes: "The rulebook excerpts do not mention unused players."),
            question: "unused players - explain that to me", hits: hits)
        XCTAssertTrue(ruling.sources.first?.quote.contains("unused player color") == true)
        XCTAssertFalse(ruling.notes?.contains("do not mention") == true,
                       "unverified prose about the book must not survive")
    }

    func testAnAnsweredRulingKeepsItsOwnSources() {
        let ruling = Ruling(verdict: .foundInRulebook, answer: "No.",
                            sources: [RulingSource(kind: .rulebook, reference: "a.pdf", page: 1,
                                                   quote: "You may not.", verified: true)], notes: nil)
        XCTAssertEqual(Oracle.withClosestPassages(ruling, question: "q", hits: []).sources.count, 1)
    }
}
