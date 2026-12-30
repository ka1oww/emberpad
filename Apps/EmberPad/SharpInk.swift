import PencilKit
import UIKit

/// EP254: past the zoom a whole page's ink is drawn for (`PageInkView.maximumInkScale`), one page's ink on screen, drawn
/// again at the screen's own pixels and shown in place of PencilKit's softer tiles. PencilKit draws all of a page's ink,
/// off screen too, so its memory grows with the square of the zoom (an A3 page takes 280 MB at 4 and 1.5 GB at 10, the
/// most a canvas zooms to). This picture is about a screen in size however far in the page is zoomed.
///
/// It lies just above PencilKit's tiles and below everything else on the page (the Pencil's capture canvas, the live
/// pen, lifted and set-aside ink), so writing shows on it at once. It is clear where there is no ink, so the print shows,
/// and PencilKit's views are masked off under it (`PageInkView.sharpInkDidChange`). Not white to hide them: the page's
/// ink is meant to multiply into the paper, but where Core Animation does not do that, white hides the print.
///
/// It must never show ink the page has lost, nor hide ink the page has gained:
/// - Once the page's drawing changes the picture is stale. If the page lost or changed a stroke in it, it goes. If the
///   page only gained ink, as a landing does, it stays until the next one is drawn, and meanwhile no layer showing
///   landed ink leaves for a tile it hides (`PageInkView.checkHandovers`). After `patience` it goes without the next one,
///   as soon as the tiles under it show its ink: PencilKit can take longer than that to draw them, and the ink would be
///   off the screen until it had.
/// - It gives way to whatever hides part of PencilKit's tiles, which it would cover: a scribble's cut, an erase's
///   patches, set-aside ink and the partial eraser, which changes the tiles as it goes.
/// - A new one is shown only once the tiles under it have the landed ink too, so it can always go at once.
@MainActor
final class SharpInk {
    /// How long a stale picture waits for the next one before it goes without it, once the tiles under it show its ink.
    static let patience: TimeInterval = 1.5
    /// How soon a picture that could not be drawn yet (the Pencil is down) is tried again.
    static let retryDelay: TimeInterval = 0.1
    static let drawings = DispatchQueue(label: "EmberPad.sharpInk", qos: .userInitiated)

    /// The picture, on the page's canvas only while it shows.
    let view = UIView()
    private unowned let page: PageInkView
    /// The part of the page to show, nil when the page's own ink is sharp enough.
    private(set) var wanted: SharpInkWindow.Part?
    private(set) var shown: (part: SharpInkWindow.Part, looks: Set<Look>)?
    /// When the page's drawing first changed after the picture shown was made.
    private(set) var staleSince: CFTimeInterval?
    /// Where the picture shown has ink, in page points.
    private var inkPoints: [CGPoint] = []
    private var ready: Picture?
    private var isDrawing = false
    private var refreshScheduled = false
    /// How many pictures have been drawn, and how long the last took off the main thread (for tests).
    private(set) var drawn = 0
    private(set) var lastDrawTime: CFTimeInterval = 0

    init(page: PageInkView) {
        self.page = page
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        view.backgroundColor = .clear
        view.isOpaque = false
        view.layer.contentsGravity = .resize
    }

    /// Whether anything is left to do on a coming frame.
    var isWaiting: Bool { ready != nil || staleSince != nil }
    /// The part of the page the picture hides whose ink it may not have yet, in page points.
    var staleRect: CGRect? { staleSince == nil ? nil : shown?.part.rect }

    /// The zoom or the scroll has settled with `part` to show, and `visible` of the page on screen.
    func show(_ part: SharpInkWindow.Part?, visible: CGRect) {
        guard let part else {
            wanted = nil
            ready = nil
            return drop()
        }
        guard SharpInkWindow.needsDrawing(part, shown: shown?.part, visible: visible, pageSize: page.bounds.size) else {
            wanted = shown?.part
            return
        }
        wanted = part
        refresh()
    }

    /// The page's drawing has just changed. It is read once this turn is over: a landing changes it several times.
    func pageDrawingDidChange() {
        guard wanted != nil else { return }
        ready = nil
        if shown != nil, staleSince == nil { staleSince = CACurrentMediaTime() }
        refreshSoon(after: 0)
    }

    /// Takes the picture away at once: the tiles under it show. The next one is drawn when it may be.
    func drop() {
        ready = nil
        staleSince = nil
        guard shown != nil else { return }
        shown = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.removeFromSuperview()
        view.layer.contents = nil
        page.sharpInkDidChange()
        CATransaction.commit()
        if wanted != nil { refreshSoon(after: Self.retryDelay) }
    }

    /// Before the page's handovers are checked: shows the picture waiting, once `tilesShowLandedInk`. `tilesShowInk` is
    /// whether the tiles show ink at each of some page points.
    func check(tilesShowInk: ([CGPoint]) -> Bool, tilesShowLandedInk: () -> Bool) {
        if let since = staleSince, CACurrentMediaTime() - since > Self.patience, tilesShowInk(inkPoints) { drop() }
        guard let picture = ready, picture.changes == page.pageDrawingChanges, page.mayShowSharpInk, tilesShowLandedInk() else { return }
        ready = nil
        staleSince = nil
        shown = (picture.part, picture.looks)
        inkPoints = picture.inkPoints
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let scale = page.inkScale
        view.frame = picture.part.rect.applying(CGAffineTransform(scaleX: scale, y: scale))
        view.layer.contents = picture.image
        page.place(sharpInk: view)
        page.sharpInkDidChange()
        CATransaction.commit()
    }

    private func refreshSoon(after delay: TimeInterval) {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            self.refresh()
        }
    }

    /// Draws the picture of `wanted` off the main thread, one at a time.
    private func refresh() {
        guard let part = wanted, page.window != nil, !isDrawing else { return }
        guard page.mayReadSharpInk else { return refreshSoon(after: Self.retryDelay) }
        isDrawing = true
        let changes = page.pageDrawingChanges
        let before = shown
        let made = PageInkView.MadeDrawing(page.canvas.drawing)
        Self.drawings.async { [weak self] in
            let started = CACurrentMediaTime()
            let strokes = made.drawing?.strokes.filter { $0.ink.color.cgColor.alpha > 0.01 } ?? []
            made.drawing = nil
            if let before, !before.looks.isSubset(of: Self.looks(of: strokes, in: before.part.rect)) {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.shown?.part == before.part, self.shown?.looks == before.looks else { return }
                    self.drop()
                }
            }
            let near = strokes.filter { Self.reach(of: $0).intersects(part.rect) }
            let image = near.isEmpty ? nil : Self.draw(near, part: part)
            let picture = Picture(part: part, looks: Self.looks(of: near, in: part.rect), inkPoints: Self.inkPoints(of: near, in: part.rect),
                                  image: image, changes: changes)
            let time = CACurrentMediaTime() - started
            DispatchQueue.main.async { [weak self] in self?.didDraw(picture, in: time) }
        }
    }

    private func didDraw(_ picture: Picture, in time: CFTimeInterval) {
        isDrawing = false
        drawn += 1
        lastDrawTime = time
        guard let wanted else { return }
        // Scrolled, zoomed or changed since: the next one is drawn instead.
        guard wanted == picture.part, picture.changes == page.pageDrawingChanges else { return refresh() }
        ready = picture
        page.checkSharpInk()
    }

    // MARK: Drawing

    private struct Picture: @unchecked Sendable {
        let part: SharpInkWindow.Part
        let looks: Set<Look>
        let inkPoints: [CGPoint]
        let image: CGImage?
        /// `PageInkView.pageDrawingChanges` when the drawing it shows was read.
        let changes: Int
    }

    /// What a stroke looks like: another look is another stroke, moved, recoloured, reshaped or partly erased.
    struct Look: Hashable, Sendable {
        let seed: UInt32
        let points: Int
        let ink: String
        let color: [Int]
        let place: [Int]

        init(_ stroke: PKStroke) {
            func rounded(_ values: [CGFloat], _ steps: CGFloat) -> [Int] {
                values.map { $0.isFinite ? Int(($0 * steps).rounded()) : 0 }
            }
            seed = stroke.randomSeed
            points = stroke.path.count
            ink = stroke.ink.inkType.rawValue
            color = rounded(stroke.ink.color.cgColor.components ?? [], 255)
            let t = stroke.transform
            let mask = stroke.mask.map { ($0.cgPath.boundingBoxOfPath, stroke.maskedPathRanges.count) }
            place = rounded([t.a, t.b, t.c, t.d], 1000)
                + rounded([t.tx, t.ty] + (stroke.path.first.map { [$0.location.x, $0.location.y] } ?? []), 10)
                + (mask.map { rounded([$0.0.minX, $0.0.minY, $0.0.width, $0.0.height], 10) + [$0.1] } ?? [])
        }
    }

    private nonisolated static func reach(of stroke: PKStroke) -> CGRect { stroke.renderBounds.insetBy(dx: -2, dy: -2) }

    private nonisolated static func looks(of strokes: [PKStroke], in rect: CGRect) -> Set<Look> {
        Set(strokes.filter { reach(of: $0).intersects(rect) }.map(Look.init))
    }

    /// Points along `strokes` in `rect`, in page points: along what an eraser left of each, leaving out its ends, where the
    /// pen's tips thin out to nothing.
    private nonisolated static func inkPoints(of strokes: [PKStroke], in rect: CGRect) -> [CGPoint] {
        strokes.flatMap { stroke in
            let path = stroke.path
            let ranges = stroke.mask == nil ? [0...CGFloat(max(path.count - 1, 0))] : stroke.maskedPathRanges
            return ranges.flatMap { range -> [CGPoint] in
                guard !path.isEmpty else { return [] }
                let points = path.interpolatedPoints(in: range, by: .distance(inkPointSpacing)).map { $0.location.applying(stroke.transform) }
                return points.count > 4 ? Array(points.dropFirst(2).dropLast(2)) : points.isEmpty ? [] : [points[points.count / 2]]
            }
        }.filter(rect.contains)
    }
    private nonisolated static let inkPointSpacing: CGFloat = 4

    nonisolated static func draw(_ strokes: [PKStroke], part: SharpInkWindow.Part) -> CGImage? {
        autoreleasepool {
            let drawing = PKDrawing(strokes: strokes.map { smooth($0, scale: part.scale) })
            var image: CGImage?
            // Never inverted in dark mode: the paper is white.
            UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
                image = drawing.image(from: part.rect, scale: part.scale).cgImage
            }
            return image
        }
    }

    /// The most pixels between two points of a stroke that `PKDrawing.image` draws as a smooth curve: it draws a few
    /// straight pieces between two points, whatever the scale, so a stroke with few points shows corners.
    private nonisolated static let smoothSpacing: CGFloat = 10

    /// `stroke` with points close enough for its curves to be drawn smooth at `scale` pixels a point.
    private nonisolated static func smooth(_ stroke: PKStroke, scale: CGFloat) -> PKStroke {
        switch stroke.ink.inkType {
        case .pen, .fountainPen, .monoline, .marker: break
        default: return stroke // Its texture follows its points.
        }
        let path = stroke.path
        guard path.count > 2, scale > 0 else { return stroke }
        let grown = max(hypot(stroke.transform.a, stroke.transform.b), 0.01)
        let spacing = smoothSpacing / scale / grown
        var length: CGFloat = 0
        for index in 1..<path.count {
            length += hypot(path[index].location.x - path[index - 1].location.x, path[index].location.y - path[index - 1].location.y)
        }
        guard length / CGFloat(path.count - 1) > spacing * 1.2 else { return stroke }
        var points = Array(path.interpolatedPoints(by: .distance(spacing)))
        if let last = path.last { points.append(last) }
        return PKStroke(ink: stroke.ink, path: PKStrokePath(controlPoints: points, creationDate: path.creationDate),
                        transform: stroke.transform, mask: stroke.mask, randomSeed: stroke.randomSeed)
    }
}

/// EP254: which part of a page `SharpInk` draws, and at how many pixels a point: what is on screen with a margin round it,
/// at the screen's own pixels.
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
