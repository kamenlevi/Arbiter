import XCTest
@testable import ArbiterKit

final class QuoteLocatorTests: XCTestCase {
    func extract(_ text: String, _ range: NSRange) -> String {
        (text as NSString).substring(with: range)
    }

    func testExactMatch() throws {
        let page = "On your turn you take exactly one of four actions."
        let range = try XCTUnwrap(QuoteLocator.range(ofQuote: "take exactly one of four", inPageText: page))
        XCTAssertEqual(extract(page, range), "take exactly one of four")
    }

    func testLineBreaksAndCaseInPage() throws {
        let page = "A bird's egg limit is shown\nby the egg icons. A bird card\ncan NEVER hold more than this."
        let range = try XCTUnwrap(QuoteLocator.range(
            ofQuote: "a bird card can never hold more than this",
            inPageText: page
        ))
        XCTAssertEqual(extract(page, range), "A bird card\ncan NEVER hold more than this")
    }

    func testCurlyQuoteAndLigature() throws {
        let page = "The \u{FB01}rst player\u{2019}s turn begins."
        let range = try XCTUnwrap(QuoteLocator.range(ofQuote: "the first player's turn", inPageText: page))
        XCTAssertEqual(extract(page, range), "The \u{FB01}rst player\u{2019}s turn")
    }

    func testSoftHyphenInPage() throws {
        let page = "You may acti\u{00AD}vate the power once."
        let range = try XCTUnwrap(QuoteLocator.range(ofQuote: "you may activate the power", inPageText: page))
        XCTAssertTrue(extract(page, range).hasPrefix("You may acti"))
    }

    func testAbsentQuoteReturnsNil() {
        XCTAssertNil(QuoteLocator.range(ofQuote: "completely different words here", inPageText: "Some page text."))
    }
}

final class GameCatalogTests: XCTestCase {
    func makeCatalog() -> [CatalogGame] {
        [
            CatalogGame(bggID: 1, name: "Brass: Birmingham", yearPublished: 2018, rank: 1),
            CatalogGame(bggID: 2, name: "Ark Nova", yearPublished: 2021, rank: 2),
            CatalogGame(bggID: 3, name: "Brass: Lancashire", yearPublished: 2007, rank: 22),
            CatalogGame(bggID: 4, name: "The Bretwalda", yearPublished: 2020, rank: 500),
            CatalogGame(bggID: 5, name: "Zombicide: Black Plague", yearPublished: 2015, rank: 300),
        ]
    }

    func testPrefixBeatsWordAndSubstring() {
        let hits = GameCatalog.suggest("br", in: makeCatalog())
        XCTAssertEqual(hits.map(\.bggID), [1, 3, 4])
    }

    func testWordPrefixMatches() {
        // "black" matches inside Zombicide's subtitle.
        let hits = GameCatalog.suggest("black", in: makeCatalog())
        XCTAssertEqual(hits.first?.bggID, 5)
    }

    func testShortQueryReturnsNothing() {
        XCTAssertTrue(GameCatalog.suggest("b", in: makeCatalog()).isEmpty)
    }

    func testCSVParsing() {
        let csv = """
        ID,Name,Year,Rank,Average,Bayes average,Users rated,URL,Thumbnail
        224517,"Brass: Birmingham",2018,1,8.56,8.39,59576,/boardgame/224517,x
        342942,Ark Nova,2021,2,8.54,8.353,62351,/boardgame/342942,y
        """
        let games = GameCatalog.parse(csv: csv)
        XCTAssertEqual(games.count, 2)
        XCTAssertEqual(games[0].name, "Brass: Birmingham")
        XCTAssertEqual(games[0].rank, 1)
        XCTAssertEqual(games[1].yearPublished, 2021)
    }
}
