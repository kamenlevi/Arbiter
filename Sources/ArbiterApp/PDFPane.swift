import ArbiterKit
import PDFKit
import SwiftUI

/// Right-hand pane: the actual rulebook page, with the cited quote highlighted.
struct PDFPane: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Group {
            if let target = model.pdfTarget {
                PDFKitView(target: target)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "doc.richtext")
                        .font(.system(size: 36))
                        .foregroundStyle(.secondary)
                    Text("The cited rulebook page appears here.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

struct PDFKitView: NSViewRepresentable {
    let target: PDFTarget

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        if context.coordinator.currentFile != target.fileURL {
            view.document = PDFDocument(url: target.fileURL)
            context.coordinator.currentFile = target.fileURL
        }
        guard let document = view.document else { return }

        // Clear previous highlight annotations.
        for (page, annotation) in context.coordinator.highlights {
            page.removeAnnotation(annotation)
        }
        context.coordinator.highlights = []

        var destinationPage: PDFPage?
        if let pageNumber = target.page, pageNumber >= 1, pageNumber <= document.pageCount {
            destinationPage = document.page(at: pageNumber - 1)
        }

        if let quote = target.quote,
           let selection = Self.findQuote(quote, in: document, preferring: destinationPage) {
            for line in selection.selectionsByLine() {
                for page in line.pages {
                    let annotation = PDFAnnotation(bounds: line.bounds(for: page), forType: .highlight, withProperties: nil)
                    annotation.color = NSColor.systemYellow.withAlphaComponent(0.85)
                    page.addAnnotation(annotation)
                    context.coordinator.highlights.append((page, annotation))
                }
            }
            view.go(to: selection)
            view.setCurrentSelection(selection, animate: true)
            view.scrollSelectionToVisible(nil)
        } else if let destinationPage {
            view.go(to: destinationPage)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var currentFile: URL?
        var highlights: [(PDFPage, PDFAnnotation)] = []
    }

    /// PDF text has hard line breaks and ligatures the model's quote won't have,
    /// so fall back to progressively shorter prefixes of the quote.
    static func findQuote(_ quote: String, in document: PDFDocument, preferring page: PDFPage?) -> PDFSelection? {
        var attempts = [quote]
        let words = quote.split(separator: " ").map(String.init)
        if words.count > 8 { attempts.append(words.prefix(8).joined(separator: " ")) }
        if words.count > 5 { attempts.append(words.prefix(5).joined(separator: " ")) }

        for attempt in attempts {
            let matches = document.findString(attempt, withOptions: [.caseInsensitive, .diacriticInsensitive])
            guard !matches.isEmpty else { continue }
            if let page, let onPage = matches.first(where: { $0.pages.contains(page) }) {
                return onPage
            }
            return matches.first
        }
        return nil
    }
}
