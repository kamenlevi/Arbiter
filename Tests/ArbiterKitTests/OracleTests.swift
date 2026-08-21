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
        let audited = Oracle.applyCheck(ruling, Oracle.ModelCheck(supported: "no", reason: "The quote forbids more than one tile per Place."))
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
