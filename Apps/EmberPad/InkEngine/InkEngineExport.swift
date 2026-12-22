import CoreGraphics
import PencilKit

/// A page's finished ink as the engine puts it in a PDF (EP227): pen ink and shapes as filled outlines, sharp at any
/// zoom, and each run of highlighter strokes as a picture, because the highlighter's soft build-up is not a shape.
///
/// PencilKit draws those pictures. It alone knows which highlights were written in one go and so must not darken where
/// they cross: nothing public says so. That also leaves the export with no GPU work of its own for iPadOS to refuse when
/// the app is in the background.
struct InkEngineExport {
    enum Item {
        case fill(CGPath, CGColor, InkEngineMask?)
        case picture(CGImage, CGRect)
    }

    private(set) var items: [Item] = []

    /// Draws a highlighter run: `drawing` over a rectangle in page points, at a scale. Nil when it could not.
    typealias Picture = (_ drawing: PKDrawing, _ rect: CGRect, _ scale: CGFloat) -> CGImage?

    /// `drawing`'s ink on a page covering `page`, highlighter pictures at `scale` pixels a point. Nil when the engine cannot
    /// draw all of it as PencilKit does (`InkEngineInkKind.draws`), so the caller draws the page with PencilKit instead:
    /// ink is never left out.
    init?(_ drawing: PKDrawing, page: CGRect, scale: CGFloat, picture: Picture) {
        let strokes = drawing.strokes
        var next = 0
        while next < strokes.count {
            let stroke = strokes[next]
            guard InkEngineInkKind.draws(stroke) else { return nil }
            if stroke.ink.inkType == .marker {
                // Only strokes next to each other: PencilKit joins highlights written in one go, unless another stroke lies
                // between them.
                var run: [PKStroke] = []
                while next < strokes.count, strokes[next].ink.inkType == .marker {
                    guard InkEngineInkKind.draws(strokes[next]) else { return nil }
                    run.append(strokes[next])
                    next += 1
                }
                let bounds = run.reduce(CGRect.null) { $0.union($1.renderBounds) }.intersection(page)
                guard !bounds.isNull, bounds.width > 0, bounds.height > 0 else { continue }
                // Whole pixels of the page's own picture, so the highlight is not resampled.
                let left = (bounds.minX * scale).rounded(.down) / scale, top = (bounds.minY * scale).rounded(.down) / scale
                let rect = CGRect(x: left, y: top, width: ((bounds.maxX - left) * scale).rounded(.up) / scale,
                                  height: ((bounds.maxY - top) * scale).rounded(.up) / scale)
                guard let image = picture(PKDrawing(strokes: run), rect, scale) else { return nil }
                items.append(.picture(image, rect))
                continue
            }
            next += 1
            let color = InkEngineColor.rgba(stroke.ink.color)
            guard color.w > 0, !stroke.path.isEmpty else { continue }
            let outline = InkEngineOutline.path(stroke), box = outline.boundingBoxOfPath
            guard !outline.isEmpty, box.minX.isFinite, box.minY.isFinite, box.width.isFinite, box.height.isFinite else { return nil }
            guard box.intersects(page) else { continue }
            let components = [color.x, color.y, color.z, color.w].map { CGFloat($0) }
            guard let ink = CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: components) else { return nil }
            items.append(.fill(outline, ink, InkEngineStroke.mask(stroke)))
        }
    }

    /// Draws the ink over the page already in `context` (y down), multiplied into it as the page's ink is on screen (EP71).
    /// The strokes cover each other first, in a layer of their own, as they do in PencilKit's picture.
    func draw(in context: CGContext, page: CGRect) {
        guard !items.isEmpty else { return }
        context.saveGState()
        context.clip(to: page)
        context.setBlendMode(.multiply)
        context.beginTransparencyLayer(in: page, auxiliaryInfo: nil)
        for item in items {
            switch item {
            case .fill(let outline, let color, let mask):
                context.saveGState()
                context.setBlendMode(.normal)
                if let mask {
                    context.addPath(mask.path)
                    context.clip(using: mask.evenOdd ? .evenOdd : .winding)
                }
                context.setFillColor(color)
                context.addPath(outline)
                context.fillPath(using: .winding)
                context.restoreGState()
            case .picture(let image, let rect):
                context.saveGState()
                // A highlight never greys the pen ink under it.
                context.setBlendMode(.multiply)
                context.translateBy(x: rect.minX, y: rect.maxY)
                context.scaleBy(x: 1, y: -1)
                context.draw(image, in: CGRect(origin: .zero, size: rect.size))
                context.restoreGState()
            }
        }
        context.endTransparencyLayer()
        context.restoreGState()
    }
}
