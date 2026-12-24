import CoreGraphics
import PencilKit

/// A page's finished ink as a picture drawn by the engine, for the class view (EP228), while "New ink (beta)" is on. It stands
/// in for `PKDrawing.image(from:scale:)` over the whole page: the same pixels across, clear where there is no ink. It only
/// reads the drawing.
enum InkEnginePicture {
    /// Draws strokes: RGBA8 pixels, or nil when the GPU did not finish.
    typealias Draw = (_ strokes: [InkEngineStroke], _ view: InkEngineRenderer.View) -> [UInt8]?

    /// `drawing`'s ink over a page of `size` points at `scale` pixels a point. Nil when the engine cannot draw it as PencilKit
    /// does (`draws`) or the GPU did not finish (iPadOS refuses an app in the background): the caller then draws the page with
    /// PencilKit, so ink is never left out.
    static func image(_ drawing: PKDrawing, size: CGSize, scale: CGFloat, draw: Draw) -> CGImage? {
        let strokes = Array(drawing.strokes), across = size.width * scale, down = size.height * scale
        guard across >= 1, down >= 1, draws(strokes, scale: scale) else { return nil }
        let width = Int(across.rounded(.up)), height = Int(down.rounded(.up))
        let view = InkEngineRenderer.View(origin: .zero, scale: scale, pixels: CGSize(width: width, height: height), edgePixels: 1)
        let stretch = CGAffineTransform(scaleX: stretch(across), y: stretch(down))
        let cut = strokes.map { stroke in
            var placed = stroke
            placed.transform = placed.transform.concatenating(stretch)
            return InkEngineStroke(placed, window: 12)
        }
        return draw(cut, view).flatMap { picture($0, width, height) }
    }

    /// How much PencilKit stretches the ink along a side `length` pixels long, whose picture is rounded up to whole pixels.
    /// It draws at the nearest whole size, the ink filling it if that is larger, then stretches that to the picture.
    static func stretch(_ length: CGFloat) -> CGFloat {
        let nearest = length.rounded(), whole = length.rounded(.up)
        return nearest < length ? whole / nearest : whole / length
    }

    // MARK: What stays PencilKit's

    /// Whether the engine draws a page of `strokes` as PencilKit does. PencilKit keeps
    /// - a picture smaller than its page, where a pen line is under a pixel wide and the two differ by more than 3%;
    /// - ink the engine does not know;
    /// - a page with highlights that may have been written in one go: it joins those, so they do not darken where they
    ///   cross, and nothing public says which they are. Two next to each other in the order that also meet may be.
    static func draws(_ strokes: [PKStroke], scale: CGFloat) -> Bool {
        guard scale >= 1, strokes.allSatisfy(InkEngineInkKind.draws) else { return false }
        var run: [PKStroke] = []
        for stroke in strokes {
            if stroke.ink.inkType == .marker { run.append(stroke); continue }
            if meet(run) { return false }
            run.removeAll()
        }
        return !meet(run)
    }

    /// Whether any two of `highlights` meet, other than pieces the eraser cut from one stroke.
    private static func meet(_ highlights: [PKStroke]) -> Bool {
        guard highlights.count > 1 else { return false }
        let boxes = highlights.map { (box: $0.renderBounds, stroke: $0) }.sorted { $0.box.minX < $1.box.minX }
        for (n, one) in boxes.enumerated() {
            for other in boxes[(n + 1)...] {
                if other.box.minX > one.box.maxX { break }
                // PencilKit's bounds leave room around the ink, so lines highlighted one under another would seem to meet.
                if other.box.intersects(one.box), !areCutFromOne(one.stroke, other.stroke),
                   InkEngineStroke(one.stroke).bounds.intersects(InkEngineStroke(other.stroke).bounds) { return true }
            }
        }
        return false
    }

    private static func areCutFromOne(_ a: PKStroke, _ b: PKStroke) -> Bool {
        a.mask != nil && b.mask != nil && a.path.creationDate == b.path.creationDate && a.path.count == b.path.count && a.path.first?.location == b.path.first?.location
    }

    // MARK: Pixels

    private static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    /// `pixels` in the order the screen keeps them, so the main thread has nothing left to convert when it shows them.
    private static func picture(_ pixels: [UInt8], _ width: Int, _ height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let drawn = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: srgb,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let screen = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        screen.setBlendMode(.copy)
        screen.interpolationQuality = .none
        screen.draw(drawn, in: CGRect(x: 0, y: 0, width: width, height: height))
        return screen.makeImage()
    }
}

/// Draws the engine's pictures away from the main thread, which the Pencil needs: one after another, on a queue below the
/// pen's work, with a renderer that is this queue's alone.
final class InkEnginePictureQueue: @unchecked Sendable {
    static let shared = InkEnginePictureQueue()

    private let queue = DispatchQueue(label: "EmberPad.InkEnginePicture", qos: .utility)
    /// Nil until first asked for, and when the GPU gives no renderer. Only ever touched on `queue`.
    private var draw: InkEnginePicture.Draw?
    private var isReady: Bool

    /// `draw` stands in for the renderer, in tests.
    init(draw: InkEnginePicture.Draw? = nil) {
        self.draw = draw
        isReady = draw != nil
    }

    /// Makes the renderer ready ahead of the first picture: making one compiles for the GPU.
    func prepare() { queue.async { self.makeReady() } }

    private func makeReady() {
        guard !isReady else { return }
        isReady = true
        if let renderer = try? InkEngineRenderer(pixelFormat: .rgba8Unorm) { draw = { renderer.image($0, view: $1)?.pixels } }
    }

    /// Draws `drawing` (`InkEnginePicture.image`) and hands the main thread the picture, or nil when the engine cannot.
    func picture(of drawing: PKDrawing, size: CGSize, scale: CGFloat, then: @escaping @MainActor (CGImage?) -> Void) {
        queue.async {
            self.makeReady()
            let image = autoreleasepool { self.draw.flatMap { InkEnginePicture.image(drawing, size: size, scale: scale, draw: $0) } }
            DispatchQueue.main.async { MainActor.assumeIsolated { then(image) } }
        }
    }
}
