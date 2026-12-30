import CoreGraphics

/// EP254: past the zoom a whole page's ink is drawn for (`PageInkView.maximumInkScale(pageSize:)`), the part of the ink
/// on screen is to be drawn again as one picture at the screen's own pixels, once the zoom has settled. This says which
/// part, and at how many pixels a point. The picture is about a screen in size however far in the page is zoomed and
/// however large the page is, where the whole page's ink would grow with the square of the zoom.
///
/// Only the arithmetic: nothing draws or shows such a picture yet.
enum SharpInkWindow {
    /// A part of a page, in page points, and the pixels a point its ink is drawn at.
    struct Part: Equatable {
        let rect: CGRect
        let scale: CGFloat

        var pixels: CGFloat { rect.width * rect.height * scale * scale }
    }

    /// How far past the screen the picture reaches on each side, as a share of what is on screen, so that a small
    /// scroll stays sharp.
    static let margin: CGFloat = 0.125
    /// The most pixels one picture may have: 10 million, 40 MB at 4 bytes each. An 11-inch iPad's screen with its margin
    /// is about 6 million.
    static let mostPixels: CGFloat = 10_000_000

    /// The part to draw for a page of `pageSize` points of which `visible` (page points) is on screen, zoomed to
    /// `pdfScale`, on a screen of `screenScale` pixels a point. Nil when the page's own ink, drawn for `inkScale`, is
    /// already as sharp as the screen, or none of the page is on screen.
    static func part(visible: CGRect, pageSize: CGSize, pdfScale: CGFloat, inkScale: CGFloat, screenScale: CGFloat) -> Part? {
        guard pdfScale.isFinite, screenScale > 0, inkScale > 0, pdfScale > inkScale * 1.001 else { return nil }
        let page = CGRect(origin: .zero, size: pageSize)
        let shown = visible.intersection(page)
        guard !shown.isNull, shown.width > 0, shown.height > 0 else { return nil }
        let scale = pdfScale * screenScale
        let wide = onPixels(visible.insetBy(dx: -visible.width * margin, dy: -visible.height * margin).intersection(page), scale: scale)
        let whole = Part(rect: wide, scale: scale)
        if whole.pixels <= mostPixels { return whole }
        // Too large with its margin: just what is on screen, and on a screen larger than any iPad's, a little softer.
        let rect = onPixels(shown, scale: scale)
        let room = (mostPixels / (rect.width * rect.height)).squareRoot()
        return Part(rect: rect, scale: min(scale, room))
    }

    /// Whether `shown` no longer does for `wanted`: none is up, the zoom has changed, or some of `visible` is outside it.
    static func needsDrawing(_ wanted: Part, shown: Part?, visible: CGRect, pageSize: CGSize) -> Bool {
        guard let shown, abs(shown.scale - wanted.scale) <= wanted.scale * 0.001 else { return true }
        let onPage = visible.intersection(CGRect(origin: .zero, size: pageSize))
        // Half a pixel, for rounding.
        let slack = 0.5 / shown.scale
        return !shown.rect.insetBy(dx: -slack, dy: -slack).contains(onPage)
    }

    /// `rect` grown to whole pixels at `scale` pixels a point, counted from the page's top left corner.
    private static func onPixels(_ rect: CGRect, scale: CGFloat) -> CGRect {
        let left = (rect.minX * scale + 0.01).rounded(.down), top = (rect.minY * scale + 0.01).rounded(.down)
        let right = (rect.maxX * scale - 0.01).rounded(.up), bottom = (rect.maxY * scale - 0.01).rounded(.up)
        return CGRect(x: left / scale, y: top / scale, width: (right - left) / scale, height: (bottom - top) / scale)
    }
}
