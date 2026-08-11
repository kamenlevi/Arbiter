import XCTest
@testable import ArbiterKit

final class RulebookIndexTests: XCTestCase {
    func makeIndex() -> RulebookIndex {
        RulebookIndex(entries: [
            RulebookIndexEntry(bggID: 266192, name: "Wingspan", yearPublished: 2019, rank: 20,
                               url: "https://example.com/wingspan.pdf", sha256: "aa", pageCount: 12, fetchedAt: Date()),
            RulebookIndexEntry(bggID: 224517, name: "Brass: Birmingham", yearPublished: 2018, rank: 1,
                               url: "https://example.com/brass.pdf", sha256: "bb", pageCount: 24, fetchedAt: Date()),
        ])
    }

    func testLookupByBGGID() {
        let index = makeIndex()
        let hit = index.lookup(game: Game(bggID: 266192, name: "whatever", yearPublished: nil))
        XCTAssertEqual(hit?.name, "Wingspan")
    }

    func testLookupByNormalizedName() {
        let index = makeIndex()
        // Offline sessions have no BGG id and user-typed names.
        let hit = index.lookup(game: Game(bggID: nil, name: "brass birmingham", yearPublished: nil))
        XCTAssertEqual(hit?.bggID, 224517)
    }

    func testLookupMissReturnsNil() {
        let index = makeIndex()
        XCTAssertNil(index.lookup(game: Game(bggID: nil, name: "catan", yearPublished: nil)))
    }

    func testCodableRoundTrip() throws {
        let index = makeIndex()
        let data = try index.encoded()
        let decoded = try RulebookIndex.decode(data)
        XCTAssertEqual(decoded.entries.count, 2)
        XCTAssertEqual(decoded.entries[0].bggID, index.entries[0].bggID)
    }

    func testSHA256Hex() {
        XCTAssertEqual(
            RulebookIndex.sha256Hex(of: Data("abc".utf8)),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }
}
