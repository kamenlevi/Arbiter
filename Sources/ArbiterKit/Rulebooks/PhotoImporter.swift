import AppKit
import Foundation
import PDFKit
import Vision

/// Turns photos of rulebook pages into a first-class rulebook: OCRs each shot
/// with Apple Vision, builds a PDF (one photo per page) for display, and writes
/// the recognized text to the sidecar cache RulebookStore already reads — so
/// photo rulebooks flow through the exact same ask/verify/citation pipeline
/// as downloaded PDFs.
public struct PhotoImporter: Sendable {
    public init() {}

    public struct ImportResult: Sendable {
        public var pdfURL: URL
        public var pages: [RulebookPage]
        /// Pages whose OCR produced (almost) no text — worth re-shooting.
        public var emptyPageNumbers: [Int]
    }

    public func importPhotos(_ imageURLs: [URL], into directory: URL) async throws -> ImportResult {
        guard !imageURLs.isEmpty else {
            throw ArbiterError.pdfUnreadable("No photos given.")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let pdfName = Self.availableName(in: directory)
        let document = PDFDocument()
        var pages: [RulebookPage] = []
        var emptyPages: [Int] = []

        for (offset, imageURL) in imageURLs.enumerated() {
            let pageNumber = offset + 1
            guard let image = NSImage(contentsOf: imageURL) else {
                throw ArbiterError.pdfUnreadable("Could not read image: \(imageURL.lastPathComponent)")
            }
            guard let pdfPage = PDFPage(image: image) else {
                throw ArbiterError.pdfUnreadable("Could not convert \(imageURL.lastPathComponent) into a PDF page.")
            }
            document.insert(pdfPage, at: document.pageCount)

            let text = try Self.recognizeText(at: imageURL)
            if text.count < 40 { emptyPages.append(pageNumber) }
            pages.append(RulebookPage(documentName: pdfName, pageNumber: pageNumber, text: text))
        }

        guard pages.contains(where: { $0.text.count >= 40 }) else {
            throw ArbiterError.pdfUnreadable("Vision couldn't read any text in these photos. Try sharper, straighter, better-lit shots.")
        }

        let pdfURL = directory.appendingPathComponent(pdfName)
        guard document.write(to: pdfURL) else {
            throw ArbiterError.pdfUnreadable("Couldn't write \(pdfName).")
        }

        // Sidecar text cache: RulebookStore.extractPages() reads this instead of
        // the (text-free) image PDF.
        let sidecar = pdfURL.deletingPathExtension().appendingPathExtension("pages.json")
        try JSONEncoder().encode(pages).write(to: sidecar)

        return ImportResult(pdfURL: pdfURL, pages: pages, emptyPageNumbers: emptyPages)
    }

    /// photos.pdf, photos-2.pdf, … so repeated imports don't clobber each other.
    static func availableName(in directory: URL) -> String {
        var name = "photos.pdf"
        var counter = 2
        while FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) {
            name = "photos-\(counter).pdf"
            counter += 1
        }
        return name
    }

    // MARK: - OCR

    static func recognizeText(at imageURL: URL) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["en-US"]

        let handler = VNImageRequestHandler(url: imageURL, options: [:])
        try handler.perform([request])

        let observations = request.results ?? []
        // Vision's coordinate origin is bottom-left; sort into reading order:
        // top to bottom (bucketed so same-line fragments stay together), then
        // left to right.
        let sorted = observations.sorted { a, b in
            let rowA = Int((1 - a.boundingBox.midY) * 40)
            let rowB = Int((1 - b.boundingBox.midY) * 40)
            if rowA != rowB { return rowA < rowB }
            return a.boundingBox.minX < b.boundingBox.minX
        }
        return sorted
            .compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: "\n")
    }
}
