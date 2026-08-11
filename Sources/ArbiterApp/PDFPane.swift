import ArbiterKit
import PDFKit
import SwiftUI

enum ZoomAction: Equatable {
    case zoomIn, zoomOut, fit
}

/// Right-hand pane: the actual rulebook page with the cited quote highlighted
/// and zoomed to a readable size.
struct PDFPane: View {
    @EnvironmentObject var model: AppModel
    @State private var zoomAction: ZoomAction?

    var body: some View {
        Group {
            if let target = model.pdfTarget {
                VStack(spacing: 0) {
                    toolbar(for: target)
                    Divider()
                    PDFKitView(target: target, zoomAction: $zoomAction)
                }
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

    func toolbar(for target: PDFTarget) -> some View {
        HStack(spacing: 10) {
            Text(target.fileURL.lastPathComponent)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            Button { zoomAction = .zoomOut } label: { Image(systemName: "minus.magnifyingglass") }
                .help("Zoom out")
            Button { zoomAction = .fit } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                .help("Fit page")
            Button { zoomAction = .zoomIn } label: { Image(systemName: "plus.magnifyingglass") }
                .help("Zoom in")
            Button {
                NSWorkspace.shared.open(target.fileURL)
            } label: {
                Image(systemName: "arrow.up.forward.app")
            }
            .help("Open in Preview")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}

struct PDFKitView: NSViewRepresentable {
    let target: PDFTarget
    @Binding var zoomAction: ZoomAction?

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.minScaleFactor = 0.25
        view.maxScaleFactor = 6.0
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        // Manual zoom controls take priority and don't re-navigate.
        if let action = zoomAction {
            switch action {
            case .zoomIn: view.scaleFactor = min(view.scaleFactor * 1.3, view.maxScaleFactor)
            case .zoomOut: view.scaleFactor = max(view.scaleFactor / 1.3, view.minScaleFactor)
            case .fit: view.scaleFactor = view.scaleFactorForSizeToFit
            }
            DispatchQueue.main.async { zoomAction = nil }
            return
        }

        if context.coordinator.currentFile != target.fileURL {
            view.document = PDFDocument(url: target.fileURL)
            view.scaleFactor = view.scaleFactorForSizeToFit
            context.coordinator.currentFile = target.fileURL
        }
        guard let document = view.document else { return }
        guard context.coordinator.lastShownTarget != target else { return }
        context.coordinator.lastShownTarget = target

        // Clear previous highlights.
        for (page, annotation) in context.coordinator.highlights {
            page.removeAnnotation(annotation)
        }
        context.coordinator.highlights = []

        var destinationPage: PDFPage?
        if let pageNumber = target.page, pageNumber >= 1, pageNumber <= document.pageCount {
            destinationPage = document.page(at: pageNumber - 1)
        }

        if let quote = target.quote,
           let (page, selection) = Self.findQuote(quote, in: document, preferring: destinationPage) {
            for line in selection.selectionsByLine() {
                for linePage in line.pages {
                    let annotation = PDFAnnotation(bounds: line.bounds(for: linePage).insetBy(dx: -1, dy: -1),
                                                   forType: .highlight, withProperties: nil)
                    annotation.color = NSColor.systemYellow.withAlphaComponent(0.9)
                    linePage.addAnnotation(annotation)
                    context.coordinator.highlights.append((linePage, annotation))
                }
            }
            zoom(view, to: selection, on: page)
        } else if let destinationPage {
            view.go(to: destinationPage)
        }
    }

    /// Zoom so the quoted passage is comfortably readable, then center it.
    private func zoom(_ view: PDFView, to selection: PDFSelection, on page: PDFPage) {
        let bounds = selection.bounds(for: page)
        guard bounds.width > 0 else { view.go(to: page); return }

        let fitScale = view.scaleFactorForSizeToFit
        // Target: the quote's line block plus generous margin spans the pane.
        let desired = view.bounds.width / max(bounds.width + 140, 240)
        view.scaleFactor = min(max(desired, fitScale * 1.15, 1.0), 3.5)

        let destinationPoint = CGPoint(x: max(bounds.minX - 60, 0), y: bounds.maxY + 60)
        view.go(to: PDFDestination(page: page, at: destinationPoint))
        view.setCurrentSelection(selection, animate: true)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var currentFile: URL?
        var lastShownTarget: PDFTarget?
        var highlights: [(PDFPage, PDFAnnotation)] = []
    }

    /// Deterministic quote finding: QuoteLocator maps the verifier-normalized
    /// match back to an exact UTF-16 range on the page, so anything the
    /// verifier accepted can be highlighted. PDFKit's findString is only a
    /// fallback.
    static func findQuote(_ quote: String, in document: PDFDocument, preferring page: PDFPage?) -> (PDFPage, PDFSelection)? {
        var pagesToTry: [PDFPage] = []
        if let page {
            pagesToTry.append(page)
            let index = document.index(for: page)
            for neighbor in [index - 1, index + 1] where neighbor >= 0 && neighbor < document.pageCount {
                if let neighborPage = document.page(at: neighbor) { pagesToTry.append(neighborPage) }
            }
        }
        pagesToTry += (0..<document.pageCount).compactMap { document.page(at: $0) }

        var seen = Set<ObjectIdentifier>()
        for candidate in pagesToTry {
            guard seen.insert(ObjectIdentifier(candidate)).inserted else { continue }
            guard let text = candidate.string,
                  let range = QuoteLocator.range(ofQuote: quote, inPageText: text),
                  let selection = candidate.selection(for: range) else { continue }
            return (candidate, selection)
        }

        // Fallback: PDFKit literal search on progressively shorter prefixes.
        var attempts = [quote]
        let words = quote.split(separator: " ").map(String.init)
        if words.count > 8 { attempts.append(words.prefix(8).joined(separator: " ")) }
        if words.count > 5 { attempts.append(words.prefix(5).joined(separator: " ")) }
        for attempt in attempts {
            let matches = document.findString(attempt, withOptions: [.caseInsensitive, .diacriticInsensitive])
            if let page, let onPage = matches.first(where: { $0.pages.contains(page) }) {
                return (page, onPage)
            }
            if let first = matches.first, let firstPage = first.pages.first {
                return (firstPage, first)
            }
        }
        return nil
    }
}
