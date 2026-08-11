import XCTest
@testable import ArbiterKit

final class TeachingTests: XCTestCase {
    func testBroadQuestionsClassifyAsTeaching() {
        for question in [
            "explain the rules of the whole game",
            "how do you play this?",
            "teach me the game",
            "can you give me an overview of the rules",
            "what are the rules?",
            "how does scoring work?",
            "walk me through a turn and everything I can do",
            "Explain the canal era and everything about it",
        ] {
            XCTAssertEqual(Oracle.classify(question), .teaching, question)
        }
    }

    func testPointQuestionsClassifyAsRuling() {
        for question in [
            "can I build two canals in one turn?",
            "does the defender win ties?",
            "what does the beer barrel icon mean?",
            "is coal consumed from the nearest mine first?",
        ] {
            XCTAssertEqual(Oracle.classify(question), .ruling, question)
        }
    }

    func testCitedPageExtraction() {
        let text = """
        ## Setup
        Each player takes a board [p. 4]. Shuffle the deck [p 5].
        Scoring happens twice [page 12], see also [pp. 6-7]. Bogus [p. 99].
        """
        XCTAssertEqual(Oracle.extractCitedPages(from: text).sorted(), [4, 5, 6, 7, 12, 99])
    }

    func testNoCitationsReturnsEmpty() {
        XCTAssertTrue(Oracle.extractCitedPages(from: "No citations here at all.").isEmpty)
    }
}
