import XCTest
@testable import ArbiterKit

final class ForumTests: XCTestCase {
    func testThreadIDParsing() {
        XCTAssertEqual(
            ForumSearch.threadID(from: URL(string: "https://boardgamegeek.com/thread/2427431/wingspan-egg-limit")!),
            2427431
        )
        XCTAssertEqual(
            ForumSearch.threadID(from: URL(string: "https://boardgamegeek.com/thread/99/x")!),
            99
        )
        XCTAssertNil(ForumSearch.threadID(from: URL(string: "https://boardgamegeek.com/boardgame/266192/wingspan")!))
        XCTAssertNil(ForumSearch.threadID(from: URL(string: "https://example.com/thread/123")!))
    }

    func testPlainTextFromHTML() {
        let html = "<p>You can&#39;t do that.</p><br/>See page 4 &amp; 5.<b>Bold</b>"
        let text = ForumSearch.plainText(fromHTML: html)
        XCTAssertTrue(text.contains("You can't do that."))
        XCTAssertTrue(text.contains("See page 4 & 5."))
        XCTAssertFalse(text.contains("<"))
    }

    func makePosts() -> [ForumPost] {
        [
            ForumPost(author: "alice", text: "The designer confirmed you can only lay eggs up to the printed egg limit on each bird card.", url: "https://boardgamegeek.com/thread/1/article/11"),
            ForumPost(author: "bob", text: "I think you can exceed it, but I'm not sure at all.", url: "https://boardgamegeek.com/thread/1/article/12"),
        ]
    }

    func testForumVerifyKeepsVerifiedQuote() {
        let model = Oracle.ForumModelRuling(
            verdict: "FOUND_IN_FORUMS",
            answer: "Egg limits are hard caps.",
            sources: [Oracle.ForumModelSource(post: 1, quote: "only lay eggs up to the printed egg limit")],
            notes: nil
        )
        let ruling = Oracle.verifyForums(model, posts: makePosts())
        XCTAssertEqual(ruling.verdict, .foundInForums)
        XCTAssertEqual(ruling.sources.count, 1)
        XCTAssertEqual(ruling.sources[0].author, "alice")
        XCTAssertEqual(ruling.sources[0].kind, .forum)
        XCTAssertNotNil(ruling.sources[0].fullText)
    }

    func testForumVerifyRecoversWrongPostNumber() {
        let model = Oracle.ForumModelRuling(
            verdict: "FOUND_IN_FORUMS",
            answer: "Egg limits are hard caps.",
            sources: [Oracle.ForumModelSource(post: 2, quote: "up to the printed egg limit on each bird")],
            notes: nil
        )
        let ruling = Oracle.verifyForums(model, posts: makePosts())
        XCTAssertEqual(ruling.verdict, .foundInForums)
        XCTAssertEqual(ruling.sources[0].author, "alice") // reassigned to the real source
    }

    func testForumVerifyDowngradesFabrication() {
        let model = Oracle.ForumModelRuling(
            verdict: "FOUND_IN_FORUMS",
            answer: "Anything goes.",
            sources: [Oracle.ForumModelSource(post: 1, quote: "the egg limit is only a suggestion for beginners")],
            notes: nil
        )
        let ruling = Oracle.verifyForums(model, posts: makePosts())
        XCTAssertEqual(ruling.verdict, .notFound)
        XCTAssertNil(ruling.answer)
    }
}
