import Foundation
import PDFKit
import UIKit

/// EP121: where a PDF was left in view (its page, the point of that page at the view's top-left corner, and its zoom),
/// so a notebook or its Teacher copy opens again exactly there, as GoodNotes reopens a notebook on the page you
/// left it on.
struct ReadingPosition: Codable, Equatable {
    /// The zero-based page at the view's top-left corner.
    var page: Int
    /// That page's stable manifest id, for a worksheet: an added, moved or removed page moves the index, not the id.
    var pageID: String?
    /// The point of that page at the view's top-left corner, in page space (which runs upwards).
    var x: Double
    var y: Double
    /// The zoom relative to the fit-to-width scale: 1 is fitted, as a notebook first opens.
    var zoom: Double
    /// EP154: the fit `zoom` is relative to. nil, for the Teacher copy and every position saved before EP154: PDFKit's
    /// fit-to-width scale, which fits the widest page. `.notes`: the worksheet's notes fit (see `WorksheetZoom`).
    var zoomBasis: ZoomBasis? = nil

    enum ZoomBasis: String, Codable { case notes }

    /// Where `view` is now, or nil while it has no laid-out page. With `notesFit` (a worksheet, EP154) the zoom is
    /// kept relative to it; without it, relative to PDFKit's fit-to-width scale.
    @MainActor
    static func capture(from view: PDFView, pageID: (Int) -> String? = { _ in nil },
                        notesFit: CGFloat? = nil) -> ReadingPosition? {
        guard let document = view.document, view.bounds.width > 0, view.bounds.height > 0 else { return nil }
        let corner = CGPoint(x: view.bounds.minX, y: view.bounds.minY)
        guard let page = view.page(for: corner, nearest: true) else { return nil }
        let index = document.index(for: page)
        guard index != NSNotFound else { return nil }
        let point = view.convert(corner, to: page)
        if let notesFit, notesFit > 0 {
            return ReadingPosition(page: index, pageID: pageID(index), x: Double(point.x), y: Double(point.y),
                                   zoom: Double(view.scaleFactor / notesFit), zoomBasis: .notes)
        }
        let fit = view.scaleFactorForSizeToFit
        let zoom = fit > 0 ? Double(view.scaleFactor / fit) : 1
        return ReadingPosition(page: index, pageID: pageID(index), x: Double(point.x), y: Double(point.y), zoom: zoom)
    }

    /// The page this position names in `document`: the page with its id when it still has one, else its index,
    /// held to the document's pages.
    func pageIndex(pageCount: Int, indexOfPageID: (String) -> Int? = { _ in nil }) -> Int? {
        guard pageCount > 0 else { return nil }
        if let pageID, let index = indexOfPageID(pageID) { return index }
        return min(max(page, 0), pageCount - 1)
    }

    /// Zooms and scrolls `view` back here. Call after the view's first layout, or PDFKit lands on the first page.
    /// A worksheet passes its `notesFit` (EP154), already applied to the view. A position saved against it comes back
    /// at the same zoom relative to it. One saved before EP154, against the fit of the widest page, comes back fitted
    /// (now the notes fit) when it was fitted, and at the scale it was left at when it was zoomed, as before.
    @MainActor
    func restore(into view: PDFView, indexOfPageID: (String) -> Int? = { _ in nil }, notesFit: CGFloat? = nil) {
        guard let document = view.document,
              let index = pageIndex(pageCount: document.pageCount, indexOfPageID: indexOfPageID),
              let page = document.page(at: index) else { return }
        if abs(zoom - 1) > Self.zoomTolerance {
            let fit = zoomBasis == .notes ? notesFit ?? view.scaleFactorForSizeToFit : view.scaleFactorForSizeToFit
            if fit > 0 {
                let scale = min(max(fit * zoom, view.minScaleFactor), view.maxScaleFactor)
                view.scaleFactor = scale
                view.layoutIfNeeded()
            }
        }
        // A point beyond the page (the gap above it) still lands on the page's top.
        let bounds = page.bounds(for: view.displayBox)
        let point = CGPoint(x: min(max(x, bounds.minX), bounds.maxX), y: min(max(y, bounds.minY), bounds.maxY))
        view.jump(to: CGRect(origin: point, size: .zero), on: page) {
            view.go(to: PDFDestination(page: page, at: point))
        }
    }

    /// Zoom closer to the fitted scale than this is the fitted scale.
    static let zoomTolerance = 0.01
}

extension PDFView {
    /// Makes `jump`, one of PDFKit's own `go(to:)` calls, and puts right what PDFKit gets wrong (EP255): in a view
    /// within 20 points of the screen's height, as in Focus mode, it scrolls up to 20 points too far, and hides the
    /// top of `area`, the part of `page` jumped to. One correction, in the same turn as the jump, so nothing is seen
    /// to move twice. A jump that lands right, or that stops short at the end of the sheet, is left as it is.
    func jump(to area: CGRect, on page: PDFPage, by jump: () -> Void) {
        jump()
        layoutIfNeeded()
        let hidden = bounds.minY - convert(area, from: page).minY
        guard hidden > 0.5, let scrollView = PDFOverlayPageController.firstScrollView(in: self) else { return }
        scrollView.contentOffset.y = max(-scrollView.adjustedContentInset.top, scrollView.contentOffset.y - hidden)
    }
}

/// EP121: the one per-document store of reading positions, keyed by the document's library id. A notebook's position
/// and its Teacher copy's (keyed by the Teacher copy's own id) live here, so leaving a notebook, opening another,
/// flipping to the Teacher copy and back (EP177) or relaunching never loses either. Anything that keeps a per-notebook place reads and
/// writes this store rather than keeping its own.
struct ReadingPositions {
    static let defaultsKey = "readingPositions.v1"
    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func position(for id: UUID) -> ReadingPosition? { all()[id.uuidString] }

    func save(_ position: ReadingPosition, for id: UUID) {
        var stored = all()
        guard stored[id.uuidString] != position else { return }
        stored[id.uuidString] = position
        if let data = try? JSONEncoder().encode(stored) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    private func all() -> [String: ReadingPosition] {
        defaults.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode([String: ReadingPosition].self, from: $0) } ?? [:]
    }
}
