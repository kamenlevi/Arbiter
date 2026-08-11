import XCTest
@testable import ArbiterKit

final class VisionTests: XCTestCase {
    let pageText = "On your turn you take exactly one of four actions."
    var pages: [RulebookPage] {
        [RulebookPage(documentName: "rules.pdf", pageNumber: 4, text: pageText)]
    }

    func testVisualQuestionDetection() {
        XCTAssertTrue(Oracle.looksVisualQuestion("what does the beer barrel icon mean?"))
        XCTAssertTrue(Oracle.looksVisualQuestion("what is the red symbol on the map?"))
        XCTAssertTrue(Oracle.looksVisualQuestion("what does the wild space look like?"))
        XCTAssertFalse(Oracle.looksVisualQuestion("how many actions can I take per turn?"))
        XCTAssertFalse(Oracle.looksVisualQuestion("can I trade with other players?"))
    }

    func testObservationAcceptedOnlyForSentPages() {
        let model = Oracle.VisionModelRuling(
            verdict: "FOUND_IN_RULEBOOK",
            answer: "The barrel icon means consume one beer.",
            sources: [
                Oracle.VisionModelSource(page: 4, quote: nil, observation: "A brown barrel icon next to the build action."),
                Oracle.VisionModelSource(page: 9, quote: nil, observation: "Fabricated page the model never saw."),
            ],
            notes: nil
        )
        let ruling = Oracle.verifyVision(model, against: pages, sentPages: [4])
        XCTAssertEqual(ruling.verdict, .foundInRulebook)
        XCTAssertEqual(ruling.sources.count, 1)
        XCTAssertEqual(ruling.sources[0].page, 4)
        XCTAssertEqual(ruling.sources[0].isVisual, true)
        XCTAssertFalse(ruling.sources[0].verified)
        XCTAssertTrue(ruling.notes?.contains("1 unverifiable") == true)
    }

    func testTextQuoteStillMechanicallyVerified() {
        let model = Oracle.VisionModelRuling(
            verdict: "FOUND_IN_RULEBOOK",
            answer: "One action per turn.",
            sources: [Oracle.VisionModelSource(page: 4, quote: "you take exactly one of four actions", observation: nil)],
            notes: nil
        )
        let ruling = Oracle.verifyVision(model, against: pages, sentPages: [4])
        XCTAssertEqual(ruling.sources.count, 1)
        XCTAssertTrue(ruling.sources[0].verified)
        XCTAssertNil(ruling.sources[0].isVisual)
    }

    func testQuoteReadFromImageKeptAsVisualWhenTextMisses() {
        // Model reads text off the image that extraction missed (photo pages).
        let model = Oracle.VisionModelRuling(
            verdict: "FOUND_IN_RULEBOOK",
            answer: "The tie goes to the defender.",
            sources: [Oracle.VisionModelSource(page: 4, quote: "ties in combat are always won by the defender", observation: nil)],
            notes: nil
        )
        let ruling = Oracle.verifyVision(model, against: pages, sentPages: [4])
        XCTAssertEqual(ruling.sources.count, 1)
        XCTAssertEqual(ruling.sources[0].isVisual, true)
        XCTAssertFalse(ruling.sources[0].verified)
    }

    func testAllSourcesDroppedDowngrades() {
        let model = Oracle.VisionModelRuling(
            verdict: "FOUND_IN_RULEBOOK",
            answer: "Something.",
            sources: [Oracle.VisionModelSource(page: 9, quote: nil, observation: "Page the model never saw.")],
            notes: nil
        )
        let ruling = Oracle.verifyVision(model, against: pages, sentPages: [4])
        XCTAssertEqual(ruling.verdict, .notFound)
        XCTAssertNil(ruling.answer)
    }

    func testPageRendererRendersPDFPage() throws {
        // Build a tiny one-page PDF and render it.
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("arbiter-test-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: scratch) }

        let image = NSImage(size: NSSize(width: 200, height: 100))
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 200, height: 100).fill()
        image.unlockFocus()
        let document = PDFDocument()
        document.insert(PDFPage(image: image)!, at: 0)
        XCTAssertTrue(document.write(to: scratch))

        let rendered = PageRenderer.render(pages: [1, 99], of: scratch)
        XCTAssertEqual(rendered.count, 1)
        XCTAssertEqual(rendered[0].page, 1)
        XCTAssertEqual(rendered[0].image.mimeType, "image/jpeg")
        XCTAssertGreaterThan(rendered[0].image.data.count, 500)
    }
}

import AppKit
import PDFKit
