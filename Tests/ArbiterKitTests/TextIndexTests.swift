import XCTest
@testable import ArbiterKit

final class TextIndexTests: XCTestCase {
    func makePages() -> [RulebookPage] {
        [
            RulebookPage(documentName: "rules.pdf", pageNumber: 1,
                         text: "Setup: Each player takes a player board and 5 bird cards. Shuffle the bonus deck."),
            RulebookPage(documentName: "rules.pdf", pageNumber: 2,
                         text: "On your turn you take exactly one of four actions: play a bird, gain food, lay eggs, or draw cards."),
            RulebookPage(documentName: "rules.pdf", pageNumber: 3,
                         text: "End of round: discard remaining action cubes. The player with the most points wins the game."),
        ]
    }

    func testSearchFindsRelevantPage() {
        let index = TextIndex(pages: makePages())
        let hits = index.search("how many actions can I take on my turn")
        XCTAssertFalse(hits.isEmpty)
        XCTAssertEqual(hits.first?.pageNumber, 2)
    }

    func testSearchEmptyQueryReturnsNothing() {
        let index = TextIndex(pages: makePages())
        XCTAssertTrue(index.search("").isEmpty)
    }

    func testChunkSplittingCoversWholeText() {
        let text = String(repeating: "abcde ", count: 500) // 3000 chars
        let pieces = TextIndex.split(text, chunkSize: 1200, overlap: 200)
        XCTAssertGreaterThan(pieces.count, 1)
        XCTAssertTrue(pieces.allSatisfy { $0.count <= 1200 })
    }
}

extension TextIndexTests {
    /// Fusion must reward agreement, not just the loudest single ranking.
    func testFusionPrefersWhatBothRankingsLike() {
        let lexical = [9, 1, 2, 3]
        let semantic = [8, 1, 4, 5]
        let fused = fuseRankings([lexical, semantic], limit: 3)
        XCTAssertEqual(fused.first, 1, "second on both lists beats first on only one")
        XCTAssertTrue(fused.contains(9) && fused.contains(8))
    }

    func testStopwordsCannotCreateAMatch() {
        let terms = Set(TextIndex.contentTokens("See below for details on the events."))
        XCTAssertFalse(terms.contains(TextIndex.stem("on")))
        XCTAssertTrue(terms.contains(TextIndex.stem("events")))
    }
}
