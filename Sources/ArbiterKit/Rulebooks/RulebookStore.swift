import Foundation
import PDFKit

/// One page of extracted rulebook text.
public struct RulebookPage: Codable, Sendable {
    public var documentName: String
    public var pageNumber: Int // 1-based
    public var text: String
}

/// Extracts and caches rulebook text. PDFs are copied into the session's cache
/// directory so the session stays usable if the original file moves.
public struct RulebookStore: Sendable {
    public init() {}

    public func cacheDirectory(forSession sessionID: String) -> URL {
        ArbiterConfig.dataDirectory
            .appendingPathComponent("cache", isDirectory: true)
            .appendingPathComponent(sessionID, isDirectory: true)
    }

    /// Copies the PDF into the session cache and returns the cached path.
    public func importPDF(at sourceURL: URL, sessionID: String) throws -> URL {
        let directory = cacheDirectory(forSession: sessionID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(sourceURL.lastPathComponent)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: sourceURL, to: destination)
        return destination
    }

    /// Extracts per-page text from a PDF, using a sidecar JSON cache when present.
    public func extractPages(from pdfURL: URL) throws -> [RulebookPage] {
        let sidecar = pdfURL.deletingPathExtension().appendingPathExtension("pages.json")
        if let data = try? Data(contentsOf: sidecar),
           let cached = try? JSONDecoder().decode([RulebookPage].self, from: data) {
            return cached
        }

        guard let document = PDFDocument(url: pdfURL) else {
            throw ArbiterError.pdfUnreadable("Could not open PDF: \(pdfURL.path)")
        }
        var pages: [RulebookPage] = []
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            let text = page.string ?? ""
            pages.append(RulebookPage(documentName: pdfURL.lastPathComponent, pageNumber: index + 1, text: text))
        }
        guard pages.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw ArbiterError.pdfUnreadable("PDF has no extractable text (scanned images?): \(pdfURL.lastPathComponent). OCR support is planned.")
        }

        if let data = try? JSONEncoder().encode(pages) {
            try? data.write(to: sidecar)
        }
        return pages
    }
}
