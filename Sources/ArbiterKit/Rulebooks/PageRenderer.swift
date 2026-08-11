import AppKit
import Foundation
import PDFKit

/// Renders rulebook PDF pages to JPEG attachments for the vision pass.
public enum PageRenderer {
    /// Long-edge pixel size sent to the vision model — enough to read icons
    /// and small labels without blowing up the request.
    public static let longEdge: CGFloat = 1400

    /// Renders the given 1-based pages of a document. Unknown pages are skipped.
    public static func render(pages pageNumbers: [Int], of pdfURL: URL) -> [(page: Int, image: ImageAttachment)] {
        guard let document = PDFDocument(url: pdfURL) else { return [] }
        var rendered: [(Int, ImageAttachment)] = []
        for pageNumber in pageNumbers {
            guard pageNumber >= 1, pageNumber <= document.pageCount,
                  let page = document.page(at: pageNumber - 1) else { continue }
            let bounds = page.bounds(for: .mediaBox)
            guard bounds.width > 0, bounds.height > 0 else { continue }
            let scale = longEdge / max(bounds.width, bounds.height)
            let size = NSSize(width: bounds.width * scale, height: bounds.height * scale)
            let thumbnail = page.thumbnail(of: size, for: .mediaBox)
            guard let tiff = thumbnail.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: tiff),
                  let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else { continue }
            rendered.append((pageNumber, ImageAttachment(data: jpeg, mimeType: "image/jpeg")))
        }
        return rendered
    }
}
