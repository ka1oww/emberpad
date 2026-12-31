import IOSurface
import PDFKit
import PencilKit
import XCTest
@testable import EmberPad
import EmberSyncKit

/// EP254: past the zoom PencilKit draws a whole page's ink for, the ink on screen is drawn again at the screen's own
/// pixels. What is checked here is what the screen shows after each frame: the ink's own pixels, layer by layer.
@MainActor
final class SharpInkTests: XCTestCase {
    private var suiteNames: [String] = []
    private var roots: [URL] = []
    private var windows: [UIWindow] = []

    override func tearDown() {
        windows.forEach { $0.isHidden = true }
        windows = []
        roots.forEach { try? FileManager.default.removeItem(at: $0) }
        roots = []
        suiteNames.forEach { UserDefaults().removePersistentDomain(forName: $0) }
        suiteNames = []
        super.tearDown()
    }

    /// At the furthest zoom the ink on screen is drawn one pixel to a pixel, where the page's own is several pixels
    /// wide; it follows a scroll, and goes when the worksheet is zoomed out.
    func testInkOnScreenIsDrawnAtTheScreensPixelsAtTheFurthestZoom() throws {
        let line = Self.line(from: CGPoint(x: 280, y: 380), to: CGPoint(x: 340, y: 430))
        let page = try page([line], zoomedOn: CGPoint(x: 306, y: 400))
        let sharp = page.ink.sharpInk, view = page.controller.pdfView
        let shown = try XCTUnwrap(sharp.shown)
        let screen = page.window.screen.scale
        XCTAssertEqual(shown.part.scale, view.scaleFactor * screen, accuracy: 0.01)
        let onScreen = page.ink.convert(view.bounds, from: view).intersection(page.ink.bounds)
        XCTAssertTrue(shown.part.rect.insetBy(dx: -0.1, dy: -0.1).contains(onScreen))
        let middle = CGPoint(x: 310, y: 405)
        XCTAssertGreaterThan(Self.pictureAlpha(page.ink, at: middle), 200, "the line is in it")
        XCTAssertEqual(page.canvas.zoomScale, PageInkView.maximumInkScale, "the page's own ink stays at its cap")
        let edge = Self.edge(across: middle, direction: CGVector(dx: -0.64, dy: 0.77), pixel: 1 / shown.part.scale) { Self.pictureAlpha(page.ink, at: $0, spread: 0) }
        XCTAssertLessThanOrEqual(edge, 3, "the line's edge is as sharp as the screen shows")

        let place = shown.part.rect
        view.go(to: PDFDestination(page: try XCTUnwrap(page.session.pdf.page(at: 0)), at: CGPoint(x: 100, y: 300)))
        wait(until: { sharp.shown.map { $0.part.rect != place } ?? false && !sharp.isWaiting }, 3)
        let next = page.ink.convert(view.bounds, from: view).intersection(page.ink.bounds)
        XCTAssertTrue(try XCTUnwrap(sharp.shown).part.rect.insetBy(dx: -0.1, dy: -0.1).contains(next), "it follows the scroll")

        view.scaleFactor = 2
        wait(until: { page.canvas.zoomScale == 2 }, 3)
        XCTAssertNil(sharp.shown, "the page's own ink is sharp here")
        XCTAssertNil(sharp.view.superview)
    }

    /// What the window really shows at the furthest zoom: the sheet's print under and beside the sharp ink, white paper,
    /// and the ink's own sharp edge, with none of the page's softer ink showing round it.
    func testThePrintShowsUnderTheSharpInk() throws {
        let sheet = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).pdfData { context in
            context.beginPage()
            UIColor.black.setFill()
            context.fill(CGRect(x: 290, y: 410, width: 30, height: 10))
        }
        let line = Self.line(from: CGPoint(x: 280, y: 380), to: CGPoint(x: 340, y: 430))
        let page = try page([line], zoomedOn: CGPoint(x: 306, y: 400), pdf: XCTUnwrap(PDFDocument(data: sheet)))
        HoldPage.turn(1)
        XCTAssertNotNil(page.ink.sharpInk.shown)
        let window = page.window, scale = window.screen.scale
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let picture = try XCTUnwrap(UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: false))
        }.cgImage)
        let width = picture.width, height = picture.height
        var gray = [UInt8](repeating: 0, count: width * height)
        gray.withUnsafeMutableBytes { raw in
            CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                      bitmapInfo: CGImageAlphaInfo.none.rawValue)?.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        func dark(_ point: CGPoint) -> UInt8 {
            let there = page.ink.convert(point, to: window)
            let x = Int(there.x * scale), y = Int(there.y * scale)
            guard (0..<width).contains(x), (0..<height).contains(y) else { return 0 }
            return 255 - gray[y * width + x]
        }
        XCTAssertGreaterThan(dark(CGPoint(x: 296, y: 415)), 200, "the print shows")
        XCTAssertLessThan(dark(CGPoint(x: 296, y: 404)), 20, "the paper is white")
        let middle = CGPoint(x: 298, y: 395)
        XCTAssertGreaterThan(dark(middle), 200, "the ink shows")
        let edge = Self.edge(across: middle, direction: CGVector(dx: -0.64, dy: 0.77), pixel: 1 / (page.controller.pdfView.scaleFactor * scale), alpha: dark)
        print("EP254 on screen: print \(dark(CGPoint(x: 296, y: 415))), paper \(dark(CGPoint(x: 296, y: 404))), ink \(dark(middle)), its edge \(edge) pixels")
        XCTAssertLessThanOrEqual(edge, 3, "only the sharp ink shows")
    }

    /// Strokes written at the furthest zoom, landing in bursts: from each lift on, every stroke is on screen on every
    /// frame, the ink already there too, and in the end all of it is in the sharp ink and in PencilKit's own tiles.
    func testNoInkIsMissingOnAnyFrameWhileWritingAtTheFurthestZoom() throws {
        let there = Self.line(from: CGPoint(x: 285, y: 370), to: CGPoint(x: 325, y: 372))
        let page = try page([there], zoomedOn: CGPoint(x: 306, y: 400))
        // How soon a stroke first shows is the machine's drawing speed. Once it has shown, it shows on every frame.
        let sampler = FrameSampler(page, firstShown: .infinity)
        sampler.watch(there, "there before")
        for n in 0..<9 {
            let y = 380 + CGFloat(n) * 5
            var pencil = page.pencil()
            pencil.down(at: CGPoint(x: 290, y: y))
            pencil.wobble(to: CGPoint(x: 318, y: y + 1), steps: 14)
            pencil.lift()
            let written = try XCTUnwrap(page.held.liveStrokes.last)
            sampler.watch(written, "stroke \(n)")
            // A burst, a pause long enough to land, and one that ends as the next picture is drawn.
            HoldPage.turn([0.02, 0.05, 1.1, 0.05, 0.9, 0.7, 0.02, 1.3, 0.05][n])
        }
        page.held.settle()
        // Until all of it is drawn. The run loop is turned as above: taking one event at a time, with the sampler reading
        // every frame, kept a slow machine from ever getting to the picture.
        turn(until: {
            page.ink.sharpInk.shown?.looks.count == 10 && !page.ink.sharpInk.isWaiting && page.ink.livePenViews.allSatisfy(\.isHidden)
                && page.canvas.drawing.strokes.allSatisfy { Self.points(on: $0).allSatisfy { InkStaysDrawnTests.inkAlpha(of: page.ink, at: $0) > 24 } }
        }, atMost: 20)
        HoldPage.turn(0.3)
        sampler.stop()
        XCTAssertGreaterThan(sampler.frames, 60)
        XCTAssertEqual(sampler.missing, [], "\(sampler.frames) frames read")
        XCTAssertEqual(page.canvas.drawing.strokes.count, 10)
        XCTAssertEqual(page.ink.sharpInk.shown?.looks.count, 10, "the sharp ink has every stroke")
        for view in page.ink.livePenViews {
            XCTAssertGreaterThan(view.zoomScale, 2 * PageInkView.maximumInkScale, "ink is sharp while it is written")
            XCTAssertLessThan(view.bounds.height * page.window.screen.scale, 3_200, "a layer the size of the page is slow to show a stroke")
        }
        for stroke in page.canvas.drawing.strokes {
            for point in Self.points(on: stroke) {
                XCTAssertGreaterThan(Self.pictureAlpha(page.ink, at: point), 24)
                XCTAssertGreaterThan(InkStaysDrawnTests.inkAlpha(of: page.ink, at: point), 24, "so it could go at any time")
            }
        }
        XCTAssertTrue(page.ink.livePenViews.allSatisfy(\.isHidden), "no layer is left over the ink")
        wait(until: { page.ink.livePenStrokes.isEmpty }, 5)
        XCTAssertTrue(page.ink.livePenStrokes.isEmpty, "and each is ready for another stroke")
    }

    /// Now and then PencilKit never reports that it has drawn a stroke's first drawing, a dot where the Pencil came down.
    /// The rest of the stroke does not wait for that report as long as for a later one. Waiting as long would hold back every
    /// one of these strokes, a slow machine only some, so the quickest of them tells.
    func testAStrokeShowsSoonThoughPencilKitNeverReportsItsFirstDrawing() throws {
        let page = try page([Self.line(from: CGPoint(x: 285, y: 370), to: CGPoint(x: 325, y: 372))], zoomedOn: CGPoint(x: 306, y: 400))
        var times: [CFTimeInterval] = []
        for n in 0..<5 {
            let y = 385 + CGFloat(n) * 6
            wait(until: { page.ink.livePenViews.contains(where: \.isHidden) }, 2)
            HoldPage.turn(0.1)
            let views = page.ink.livePenViews
            views.forEach { $0.delegate = nil }
            var pencil = page.pencil()
            let watch = HandoverWatch(page.ink)
            let down = CACurrentMediaTime()
            pencil.down(at: CGPoint(x: 290, y: y))
            HoldPage.turn(0.05)
            views.forEach { $0.delegate = page.ink }
            pencil.glide(to: CGPoint(x: 318, y: y + 1), steps: 6)
            pencil.lift()
            let written = try XCTUnwrap(page.held.liveStrokes.last)
            // Timed to where PencilKit is given all of the stroke: how long it then takes to draw it is the machine's.
            wait(until: { Self.isGiven(written, to: page.ink) }, 2)
            let given = CACurrentMediaTime() - down
            let held = watch.stop()
            let dot = watch.dotGiven.map { "\(Int(($0 - down) * 1000)) ms" } ?? "not seen"
            let points = Self.points(on: written)
            func isShown() -> Bool { points.allSatisfy { Self.shownAlpha(page.ink, at: $0) > 0.1 } }
            wait(until: isShown, 2)
            print("EP254 first report lost: stroke \(n) given \(Int(given * 1000)) ms, shown \(Int((CACurrentMediaTime() - down) * 1000)) ms after the Pencil came down; "
                + "its dot given \(dot), main thread held at most \(Int(held * 1000)) ms")
            times.append(given)
            XCTAssertTrue(isShown(), "stroke \(n) shows")
        }
        // Passes, so it is said: something may hold back only a page's first stroke.
        if times[0] >= 0.25, times.dropFirst().allSatisfy({ $0 < 0.25 }) {
            print("EP254 first report lost: ONLY THE FIRST STROKE took over 250 ms, \(Int(times[0] * 1000)) ms")
        }
        XCTAssertLessThan(try XCTUnwrap(times.min()), 0.25, "the quickest of \(times.map { Int($0 * 1000) }) ms")
    }

    /// Should the sharp ink never be drawn, the ink that has landed shows all the same: the old picture gives way.
    func testInkShowsThoughTheSharpInkIsNeverDrawn() throws {
        let there = Self.line(from: CGPoint(x: 285, y: 370), to: CGPoint(x: 325, y: 372))
        let page = try page([there], zoomedOn: CGPoint(x: 306, y: 400))
        // How soon a stroke first shows is the machine's drawing speed. Once it has shown, it shows on every frame.
        let sampler = FrameSampler(page, firstShown: .infinity)
        sampler.watch(there, "there before")
        SharpInk.drawings.suspend()
        var suspended = true
        defer { if suspended { SharpInk.drawings.resume() } }
        for n in 0..<2 {
            var pencil = page.pencil()
            pencil.down(at: CGPoint(x: 290, y: 385 + CGFloat(n) * 8))
            pencil.wobble(to: CGPoint(x: 318, y: 386 + CGFloat(n) * 8), steps: 14)
            pencil.lift()
            sampler.watch(try XCTUnwrap(page.held.liveStrokes.last), "stroke \(n)")
            HoldPage.turn(0.05)
        }
        page.held.settle()
        HoldPage.turn(SharpInk.patience + PageInkView.handoverPatience + 1)
        // It stays until the page's own ink is drawn under it.
        turn(until: { page.ink.sharpInk.shown == nil }, atMost: 4.5)
        XCTAssertNil(page.ink.sharpInk.shown, "the picture without them went")
        SharpInk.drawings.resume()
        suspended = false
        turn(until: { page.ink.sharpInk.shown?.looks.count == 3 }, atMost: 4)
        HoldPage.turn(0.2)
        sampler.stop()
        XCTAssertEqual(sampler.missing, [], "\(sampler.frames) frames read")
        XCTAssertEqual(page.ink.sharpInk.shown?.looks.count, 3, "and it comes back once it can be drawn")
    }

    /// While a picture from before a stroke landed hides the tiles, the stroke's own layer is all that shows it: the page
    /// having redrawn those tiles is no reason for the layer to leave.
    func testALandedStrokesLayerStaysWhileTheOldPictureHidesTheTiles() throws {
        let page = try page([Self.line(from: CGPoint(x: 285, y: 370), to: CGPoint(x: 325, y: 372))], zoomedOn: CGPoint(x: 306, y: 400))
        SharpInk.drawings.suspend()
        defer { SharpInk.drawings.resume() }
        var pencil = page.pencil()
        pencil.down(at: CGPoint(x: 290, y: 385))
        pencil.wobble(to: CGPoint(x: 318, y: 386), steps: 14)
        pencil.lift()
        page.held.settle()
        let id = try XCTUnwrap(page.controller.livePen.strokes.last { $0.committedAt != nil }?.id)
        XCTAssertNotNil(page.ink.sharpInk.staleRect, "the old picture is still up")
        var looks = 0
        while page.ink.sharpInk.staleRect != nil, page.ink.livePenLayer(id: id) != nil, looks < 500 {
            looks += 1
            XCTAssertFalse(page.ink.hasSettledWithout(liveStroke: id))
            HoldPage.turn(0.02)
        }
        XCTAssertGreaterThan(looks, 10)
    }

    /// PencilKit can take longer to draw its tiles than the old picture waits for the next one. The picture then stays until
    /// the tiles under it show its ink, or that ink is off the screen.
    func testTheOldPictureStaysUntilTheTilesUnderItShowItsInk() throws {
        let there = Self.line(from: CGPoint(x: 285, y: 370), to: CGPoint(x: 325, y: 372))
        let page = try page([there], zoomedOn: CGPoint(x: 306, y: 400))
        let sampler = FrameSampler(page)
        sampler.watch(there, "there before")
        SharpInk.drawings.suspend()
        defer { SharpInk.drawings.resume() }
        var pencil = page.pencil()
        pencil.down(at: CGPoint(x: 290, y: 385))
        pencil.wobble(to: CGPoint(x: 318, y: 386), steps: 14)
        pencil.lift()
        page.held.settle()
        wait(until: { page.ink.sharpInk.staleSince != nil }, 1)
        let since = try XCTUnwrap(page.ink.sharpInk.staleSince)
        HoldPage.turn(0.7)
        // The tiles as they are before PencilKit has drawn them: empty.
        let tiles = Self.tiles(of: page.ink)
        XCTAssertFalse(tiles.isEmpty)
        let drawn = tiles.map(\.contents)
        tiles.forEach { $0.contents = nil }
        XCTAssertLessThan(CACurrentMediaTime() - since, SharpInk.patience, "the picture is still waiting for the next one")
        HoldPage.turn(SharpInk.patience + 0.5)
        XCTAssertTrue(Self.points(on: there).allSatisfy { InkStaysDrawnTests.inkAlpha(of: page.ink, at: $0) == 0 }, "the tiles are still empty")
        XCTAssertEqual(page.ink.sharpInk.shown?.looks.count, 1, "so the old picture stays")
        for (tile, contents) in zip(tiles, drawn) { tile.contents = contents }
        wait(until: { page.ink.sharpInk.shown == nil }, 0.5)
        HoldPage.turn(0.2)
        sampler.stop()
        XCTAssertNil(page.ink.sharpInk.shown, "and goes once they show its ink")
        XCTAssertEqual(sampler.missing, [], "\(sampler.frames) frames read")
    }

    /// The layers of the page's own tiles.
    private static func tiles(of ink: PageInkView) -> [CALayer] {
        func walk(_ layer: CALayer) -> [CALayer] {
            (layer.sublayers ?? []).flatMap { sublayer -> [CALayer] in
                if let view = sublayer.delegate as? PKCanvasView, view !== ink.canvas { return [] }
                let isTile = sublayer.contents.map { $0 as AnyObject is IOSurface } ?? false
                return (isTile ? [sublayer] : []) + walk(sublayer)
            }
        }
        return walk(ink.canvas.layer)
    }

    /// Ink taken off the page is not left in the picture: an undo, a stroke recoloured, moved or cleared.
    func testInkTakenOffThePageLeavesTheSharpInk() throws {
        let kept = Self.line(from: CGPoint(x: 285, y: 370), to: CGPoint(x: 325, y: 372))
        let changed = Self.line(from: CGPoint(x: 285, y: 400), to: CGPoint(x: 325, y: 402))
        let on = try XCTUnwrap(Self.points(on: changed).first), stays = try XCTUnwrap(Self.points(on: kept).first)
        var moved = changed, red = changed
        moved.transform = CGAffineTransform(translationX: 0, y: 15)
        red.ink = PKInk(.fountainPen, color: .red)
        for (name, after, shows) in [("undone", [kept], false), ("moved", [kept, moved], false), ("recoloured", [kept, red], true)] {
            let page = try page([kept, changed], zoomedOn: CGPoint(x: 306, y: 400))
            let before = page.ink.sharpInk.shown?.looks
            XCTAssertEqual(before?.count, 2)
            page.canvas.drawing = PKDrawing(strokes: after)
            let changedAt = CACurrentMediaTime()
            wait(until: { page.ink.sharpInk.shown?.looks != before }, 2)
            XCTAssertLessThan(CACurrentMediaTime() - changedAt, 0.5, "\(name): the picture with it goes at once")
            wait(until: { page.ink.sharpInk.shown.map { $0.looks.count == after.count } ?? false && !page.ink.sharpInk.isWaiting }, 3)
            XCTAssertEqual(Self.pictureAlpha(page.ink, at: on) > 24, shows, name)
            XCTAssertGreaterThan(Self.pictureAlpha(page.ink, at: stays), 24, name)
            page.window.isHidden = true
        }
    }

    /// A highlight landing under the sharp ink never shows twice, which would darken it, nor goes missing.
    func testAHighlightLandsAtTheFurthestZoomWithoutDarkening() throws {
        let there = Self.line(from: CGPoint(x: 285, y: 370), to: CGPoint(x: 325, y: 372))
        let page = try page([there], zoomedOn: CGPoint(x: 306, y: 400))
        page.controller.tools.select(.highlighter)
        HoldPage.turn(0.2)
        var pencil = page.pencil()
        pencil.down(at: CGPoint(x: 288, y: 400))
        // Straight, as it lands: PencilKit at times draws this upright Pencil's highlight only 3 points tall, and the
        // points of a wobble then lie beside the level line it lands as.
        pencil.glide(to: CGPoint(x: 322, y: 400), steps: 30)
        pencil.lift()
        wait(until: { page.controller.inkDrawing(of: page.canvas).strokes.count == 2 }, 3)
        let sampler = FrameSampler(page)
        sampler.watch(there, "there before")
        let highlight = try XCTUnwrap(page.controller.inkDrawing(of: page.canvas).strokes.last)
        // Until PencilKit has drawn it on its tiles after the lift: what it draws it with before then cannot be read.
        wait(until: { Self.points(on: highlight).allSatisfy { Self.shownAlpha(page.ink, at: $0) > 0.1 } }, 4)
        // Nor is it dark from the first: no darker than PencilKit draws it alone.
        for point in Self.points(on: highlight) {
            XCTAssertLessThan(Self.shownAlpha(page.ink, at: point), Self.alphaAlone(highlight, at: point) + 0.06, "at \(point)")
        }
        sampler.watch(highlight, "the highlight", once: true)
        page.held.settle()
        wait(until: { page.ink.sharpInk.shown?.looks.count == 2 }, 4)
        HoldPage.turn(0.3)
        sampler.stop()
        XCTAssertEqual(page.ink.sharpInk.shown?.looks.count, 2)
        XCTAssertEqual(sampler.missing, [], "\(sampler.frames) frames read")
        XCTAssertEqual(sampler.darkened, [], "\(sampler.frames) frames read")
    }

    /// Both erasers at the furthest zoom: what they take goes, from the sharp ink too, and what they leave stays.
    func testTheErasersWorkOverTheSharpInk() throws {
        for mode in [EraserMode.wholeStroke, .partial] {
            let taken = Self.line(from: CGPoint(x: 285, y: 400), to: CGPoint(x: 327, y: 400))
            let kept = Self.line(from: CGPoint(x: 285, y: 440), to: CGPoint(x: 327, y: 440))
            let page = try page([kept, taken], zoomedOn: CGPoint(x: 306, y: 400))
            page.controller.tools.select(.eraser)
            page.controller.tools.setEraserMode(mode)
            HoldPage.turn(0.3)
            let sampler = FrameSampler(page)
            sampler.watch(kept, "the line kept")
            let cut = CGPoint(x: 306, y: 400)
            var pencil = PencilStroke(window: page.window, view: page.canvas,
                                      recognizers: [page.canvas.pencilCanvas.drawingGestureRecognizer, page.controller.eraserTouch], asksDelegates: true)
            pencil.down(at: page.ink.convert(CGPoint(x: 306, y: 385), to: nil))
            XCTAssertTrue(mode == .wholeStroke || page.ink.sharpInk.shown == nil, "PencilKit's own tiles show its eraser at work")
            pencil.move(to: page.ink.convert(CGPoint(x: 306, y: 415), to: nil))
            pencil.lift()
            wait(until: { page.canvas.drawing.strokes.count != 2 }, 3)
            wait(until: { page.ink.sharpInk.shown != nil && !page.ink.sharpInk.isWaiting }, 4)
            HoldPage.turn(0.2)
            sampler.stop()
            XCTAssertNotNil(page.ink.sharpInk.shown, "\(mode): the ink is sharp again")
            XCTAssertLessThan(Self.pictureAlpha(page.ink, at: cut), 24, "\(mode): erased")
            XCTAssertEqual(Self.pictureAlpha(page.ink, at: CGPoint(x: 290, y: 400)) > 24, mode == .partial, "\(mode): what is left of the line")
            XCTAssertEqual(sampler.missing, [], "\(mode), \(sampler.frames) frames read")
            page.window.isHidden = true
        }
    }

    /// A line scribbled out at the furthest zoom goes, from the sharp ink too, and the line beside it stays all along.
    func testAScribbleErasesOverTheSharpInk() throws {
        let taken = Self.line(from: CGPoint(x: 285, y: 390), to: CGPoint(x: 327, y: 390))
        let kept = Self.line(from: CGPoint(x: 285, y: 435), to: CGPoint(x: 327, y: 435))
        let page = try page([kept, taken], zoomedOn: CGPoint(x: 306, y: 400))
        let sampler = FrameSampler(page)
        sampler.watch(kept, "the line kept")
        let corners = ScribbleFixtures.zigzag(from: 283, to: 329, top: 378, bottom: 402, peaks: 6)
        var pencil = page.pencil()
        pencil.down(at: corners[0])
        for (from, to) in zip(corners, corners.dropFirst()) {
            for step in 1...8 {
                let t = CGFloat(step) / 8
                pencil.move(to: CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t))
            }
        }
        pencil.lift()
        XCTAssertNil(page.ink.sharpInk.shown, "the scribble's cut in PencilKit's tiles shows")
        wait(until: { page.canvas.drawing.strokes.count == 1 }, 3)
        XCTAssertEqual(page.canvas.drawing.strokes.count, 1, "the line and the scribble are gone")
        wait(until: { page.ink.sharpInk.shown != nil && !page.ink.sharpInk.isWaiting }, 5)
        HoldPage.turn(0.2)
        sampler.stop()
        XCTAssertEqual(page.ink.sharpInk.shown?.looks.count, 1, "the ink is sharp again")
        for point in Self.points(on: taken) { XCTAssertLessThan(Self.shownAlpha(page.ink, at: point), 0.1, "erased") }
        XCTAssertEqual(sampler.missing, [], "\(sampler.frames) frames read")
    }

    /// A line moved with the lasso at the furthest zoom shows where it is put and not where it was, and the line beside it
    /// stays all along.
    func testTheLassoMovesInkOverTheSharpInk() throws {
        let line = Self.line(from: CGPoint(x: 290, y: 385), to: CGPoint(x: 322, y: 385))
        let kept = Self.line(from: CGPoint(x: 285, y: 445), to: CGPoint(x: 327, y: 445))
        let page = try page([kept, line], zoomedOn: CGPoint(x: 306, y: 400))
        page.controller.tools.select(.lasso)
        HoldPage.turn(0.2)
        let sampler = FrameSampler(page)
        sampler.watch(kept, "the line kept")
        let recognizer = try XCTUnwrap(InkSelectionController.lassoRecognizer(on: page.canvas))
        func onWindow(_ degrees: Int) -> CGPoint {
            let angle = CGFloat(degrees) * .pi / 180
            return page.ink.convert(CGPoint(x: 306 + 24 * cos(angle), y: 385 + 12 * sin(angle)), to: nil)
        }
        let touch = PencilTouchStub(window: page.window, view: page.canvas, at: onWindow(0))
        recognizer.touchesBegan([touch], with: PencilEventStub(touch))
        for degrees in stride(from: 5, through: 360, by: 5) {
            HoldPage.turn(0.004)
            touch.point = onWindow(degrees)
            touch.time = ProcessInfo.processInfo.systemUptime
            touch.stubPhase = .moved
            recognizer.touchesMoved([touch], with: PencilEventStub(touch))
        }
        touch.stubPhase = .ended
        recognizer.touchesEnded([touch], with: PencilEventStub(touch))
        HoldPage.turn(0.3)
        XCTAssertEqual(page.controller.inkSelection.selection?.indices.count, 1, "the lasso selects the line")
        let overlay = page.controller.inkSelection.overlay
        func onOverlay(_ y: CGFloat) -> CGPoint { overlay.convert(CGPoint(x: 306, y: y), from: page.canvas.pageSpace) }
        _ = overlay.beginDrag(at: onOverlay(385), to: onOverlay(385))
        for step in 1...12 {
            overlay.continueDrag(to: onOverlay(385 + 30 * CGFloat(step) / 12))
            HoldPage.turn(1.0 / 60)
        }
        overlay.endDrag(at: onOverlay(415))
        page.controller.tools.select(.pen)
        wait(until: { page.canvas.drawing.strokes.count == 2 && page.ink.sharpInk.shown?.looks.count == 2 && !page.ink.sharpInk.isWaiting }, 5)
        HoldPage.turn(0.3)
        sampler.stop()
        XCTAssertEqual(page.ink.sharpInk.shown?.looks.count, 2, "the ink is sharp again")
        for point in Self.points(on: line) {
            XCTAssertLessThan(Self.shownAlpha(page.ink, at: point), 0.1, "gone from where it was")
            XCTAssertGreaterThan(Self.shownAlpha(page.ink, at: CGPoint(x: point.x, y: point.y + 30)), 0.5, "shown where it was put")
        }
        XCTAssertEqual(sampler.missing, [], "\(sampler.frames) frames read")
    }

    /// The laser at the furthest zoom points under the Pencil and leaves the sharp ink as it is.
    func testTheLaserPointsOverTheSharpInk() throws {
        let page = try page([Self.line(from: CGPoint(x: 285, y: 390), to: CGPoint(x: 327, y: 390))], zoomedOn: CGPoint(x: 306, y: 400))
        page.controller.tools.select(.laser)
        HoldPage.turn(0.3)
        for point in [CGPoint(x: 300, y: 380), CGPoint(x: 320, y: 420)] {
            page.controller.laserEvent(.moved(page.ink.convert(point, to: page.controller.pdfView)))
            let dot = page.controller.laserDot
            let there = page.ink.convert(point, to: page.controller.view)
            XCTAssertFalse(dot.isHidden)
            XCTAssertEqual(dot.position.x, there.x, accuracy: 1)
            XCTAssertEqual(dot.position.y, there.y, accuracy: 1)
            XCTAssertNotNil(page.ink.sharpInk.shown)
        }
    }

    /// On an A3 page full of ink at the furthest zoom, PencilKit's tiles take no more memory than at the most it took
    /// before EP254 (its cap), and the sharp ink about a screen more.
    func testSharpInkTakesAScreenOfMemoryOnAFullA3Page() throws {
        let size = PaperTemplate.a3Squared.pageSize
        let strokes = stride(from: CGFloat(30), to: size.height - 20, by: 24).map { y in
            Self.wave(from: CGPoint(x: 20, y: y), to: size.width - 20)
        }
        let page = try page(strokes, zoomedOn: CGPoint(x: size.width / 2, y: size.height / 2), a3: true)
        let most = size.width * size.height * pow(PageInkView.maximumInkScale * page.window.screen.scale, 2) * 4
        XCTAssertLessThan(Double(Self.tileBytes(page.ink)), most * 1.15, "PencilKit's tiles, whole ones at the edges")
        let image = try XCTUnwrap(page.ink.sharpInk.view.layer.contents) as! CGImage
        XCTAssertLessThanOrEqual(image.bytesPerRow * image.height, 48_000_000)
        print("EP254 A3 full of ink: tiles \(Self.tileBytes(page.ink) / 1_000_000) MB, sharp ink \(image.width)x\(image.height), "
            + "\(image.bytesPerRow * image.height / 1_000_000) MB, drawn in \(Int(page.ink.sharpInk.lastDrawTime * 1000)) ms")
    }

    // MARK: What holds a stroke back

    /// When a stroke's first drawing, its dot, is given to PencilKit, and the longest the main thread kept another waiting.
    @MainActor
    private final class HandoverWatch {
        private(set) var dotGiven: CFTimeInterval?
        private var observer: CFRunLoopObserver?
        private let main = MainThreadWatch()

        init(_ ink: PageInkView) {
            let before = Set(ink.livePenViews.filter { !$0.drawing.strokes.isEmpty }.map(ObjectIdentifier.init))
            let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { [weak self, weak ink] _, _ in
                MainActor.assumeIsolated {
                    guard let self, let ink, self.dotGiven == nil else { return }
                    if ink.livePenViews.contains(where: { !before.contains(ObjectIdentifier($0)) && !$0.drawing.strokes.isEmpty }) { self.dotGiven = CACurrentMediaTime() }
                }
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            self.observer = observer
        }

        /// The longest wait for the main thread, in seconds.
        func stop() -> CFTimeInterval {
            if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
            observer = nil
            return main.stop()
        }
    }

    // MARK: What the screen shows

    /// Reads the watched strokes after each frame Core Animation commits.
    @MainActor
    private final class FrameSampler {
        private struct Watched { let name: String; let points: [CGPoint]; var alpha: [CGFloat]?; let since: CFTimeInterval; var seen = false }
        /// How long after the lift the live pen may take to show the last of a stroke. Whatever it is, it must show by `stop`.
        private let firstShown: CFTimeInterval
        private let ink: PageInkView
        private var watched: [Watched] = []
        private var observer: CFRunLoopObserver?
        private var last: CFTimeInterval = 0
        private let began = CACurrentMediaTime()
        private(set) var frames = 0
        private(set) var missing: [String] = []
        private(set) var darkened: [String] = []

        init(_ page: Page, firstShown: CFTimeInterval = 0.15) {
            ink = page.ink
            self.firstShown = firstShown
            // Just after Core Animation's own commit (order 2,000,000).
            let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 2_000_001) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.read() }
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            self.observer = observer
        }

        /// `once`: it must also never show darker than it does now.
        func watch(_ stroke: PKStroke, _ name: String, once: Bool = false) {
            let points = SharpInkTests.points(on: stroke)
            watched.append(Watched(name: name, points: points, alpha: once ? points.map { SharpInkTests.shownAlpha(ink, at: $0) } : nil,
                                   since: CACurrentMediaTime()))
        }

        func stop() {
            missing += watched.filter { !$0.seen }.map { "\($0.name) never showed" }
            if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
            observer = nil
        }

        private func read() {
            let now = CACurrentMediaTime()
            guard now - last > 0.007, !watched.isEmpty else { return }
            last = now
            frames += 1
            for (index, item) in watched.enumerated() {
                let alphas = item.points.map { SharpInkTests.shownAlpha(ink, at: $0) }
                let at = "\(item.name) at \(Int((now - began) * 1000)) ms"
                let bare = alphas.contains { $0 < 0.1 }
                if !bare { watched[index].seen = true }
                if bare, item.seen || now - item.since > firstShown, missing.count < 12 { missing.append(at + ", \(item.seen ? "seen before" : "not yet seen"), at \(alphas.map { Int($0 * 255) }), "
                        + "picture \(ink.sharpInk.shown.map { "of \($0.looks.count)" } ?? "none")\(ink.sharpInk.staleSince == nil ? "" : ", stale"), "
                        + "layers \(ink.livePenViews.filter { !$0.isHidden }.map { "\($0.drawing.strokes.count)\($0.layer.mask == nil ? "" : " masked")" })") }
                if let first = item.alpha, zip(alphas, first).contains(where: { $0 > $1 + 0.06 }), darkened.count < 12 {
                    darkened.append(at + ": \(alphas.max() ?? 0) from \(first.max() ?? 0)")
                }
            }
        }
    }

    /// Turns the run loop until `done`, for a slow machine's drawing.
    private func turn(until done: () -> Bool, atMost seconds: CFTimeInterval) {
        let deadline = CACurrentMediaTime() + seconds
        while !done(), CACurrentMediaTime() < deadline { HoldPage.turn(0.05) }
    }

    /// Whether a live layer that shows has been given all of `stroke` to draw.
    fileprivate static func isGiven(_ stroke: PKStroke, to ink: PageInkView) -> Bool {
        ink.livePenViews.contains { view in
            !view.isHidden && view.drawing.strokes.contains {
                $0.path.count == stroke.path.count && $0.path.last?.location == stroke.path.last?.location
            }
        }
    }

    /// How opaque the ink on screen is at page point `point`: each layer of ink over the sharp ink, or, where there is none,
    /// over the page's own tiles.
    fileprivate static func shownAlpha(_ ink: PageInkView, at point: CGPoint) -> CGFloat {
        var clear: CGFloat = 1
        if ink.sharpInk.view.superview != nil, ink.sharpInk.shown?.part.rect.contains(point) == true {
            clear *= 1 - CGFloat(pictureAlpha(ink, at: point)) / 255
        } else {
            clear *= 1 - CGFloat(InkStaysDrawnTests.inkAlpha(of: ink, at: point)) / 255
        }
        for case let layer as PKCanvasView in ink.canvas.subviews
        where !layer.isHidden && InkStaysDrawnTests.layer(layer, shows: point, in: ink) {
            clear *= 1 - CGFloat(alpha(of: layer.layer, in: ink, at: point)) / 255
        }
        return 1 - clear
    }

    /// How opaque PencilKit draws `stroke` by itself near page point `point`.
    private static func alphaAlone(_ stroke: PKStroke, at point: CGPoint) -> CGFloat {
        let image = PKDrawing(strokes: [stroke]).image(from: CGRect(x: point.x - 0.5, y: point.y - 0.5, width: 1, height: 1), scale: 8)
        var pixels = [UInt8](repeating: 0, count: 8 * 8 * 4)
        pixels.withUnsafeMutableBytes { bytes in
            let context = CGContext(data: bytes.baseAddress, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 8 * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            image.cgImage.map { context?.draw($0, in: CGRect(x: 0, y: 0, width: 8, height: 8)) }
        }
        return CGFloat(stride(from: 3, to: pixels.count, by: 4).map { pixels[$0] }.max() ?? 0) / 255
    }

    /// The most opaque pixel within 2 pixels of `point` that PencilKit's tiles in `layer` show.
    private static func alpha(of layer: CALayer, in ink: PageInkView, at point: CGPoint) -> UInt8 {
        var best: UInt8 = 0
        for sublayer in layer.sublayers ?? [] where !sublayer.isHidden {
            if let contents = sublayer.contents, let surface = contents as AnyObject as? IOSurface, surface.bytesPerElement == 4 {
                let frame = sublayer.convert(sublayer.bounds, to: ink.layer)
                if frame.contains(point) {
                    let x = Int((point.x - frame.minX) / frame.width * CGFloat(surface.width))
                    let y = Int((point.y - frame.minY) / frame.height * CGFloat(surface.height))
                    surface.lock(options: .readOnly, seed: nil)
                    let bytes = surface.baseAddress.assumingMemoryBound(to: UInt8.self)
                    for row in max(0, y - 2)...min(surface.height - 1, y + 2) {
                        for column in max(0, x - 2)...min(surface.width - 1, x + 2) {
                            best = max(best, bytes[row * surface.bytesPerRow + column * 4 + 3])
                        }
                    }
                    surface.unlock(options: .readOnly, seed: nil)
                }
            }
            best = max(best, alpha(of: sublayer, in: ink, at: point))
        }
        return best
    }

    /// The most opaque pixel of the sharp ink within `spread` pixels of `point`; 0 where it does not show.
    fileprivate static func pictureAlpha(_ ink: PageInkView, at point: CGPoint, spread: Int = 2) -> UInt8 {
        guard ink.sharpInk.view.superview != nil, let part = ink.sharpInk.shown?.part, part.rect.contains(point),
              let contents = ink.sharpInk.view.layer.contents else { return 0 }
        let image = contents as! CGImage
        let x = Int((point.x - part.rect.minX) * part.scale) - spread, y = Int((point.y - part.rect.minY) * part.scale) - spread
        let side = 2 * spread + 1
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        pixels.withUnsafeMutableBytes { bytes in
            let context = CGContext(data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            guard let crop = image.cropping(to: CGRect(x: x, y: y, width: side, height: side)) else { return }
            context?.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
        }
        return stride(from: 3, to: pixels.count, by: 4).map { pixels[$0] }.max() ?? 0
    }

    /// How many pixels the ink takes to go from solid to clear, leaving `start` in `direction`.
    private static func edge(across start: CGPoint, direction: CGVector, pixel: CGFloat, alpha: (CGPoint) -> UInt8) -> Int {
        (0..<400).filter { step in
            let value = alpha(CGPoint(x: start.x + direction.dx * CGFloat(step) * pixel, y: start.y + direction.dy * CGFloat(step) * pixel))
            return value > 12 && value < 243
        }.count
    }

    private static func tileBytes(_ ink: PageInkView) -> Int {
        InkStaysDrawnTests.tiles(of: ink).all.reduce(0) { total, tile in
            total + ((tile.layer.contents as AnyObject as? IOSurface)?.allocationSize ?? 0)
        }
    }

    // MARK: Fixtures

    @MainActor
    private struct Page {
        let held: HoldPage
        let ink: PageInkView
        let window: UIWindow
        var controller: PDFOverlayPageController { held.controller }
        var session: DocumentSession { held.session }
        var canvas: PKCanvasView { held.canvas }
        func pencil() -> HeldPencil { held.pencil() }
    }

    /// Points along `stroke`, away from its thin ends.
    fileprivate static func points(on stroke: PKStroke) -> [CGPoint] {
        let path = stroke.path.interpolatedPoints(by: .distance(3)).map { $0.location.applying(stroke.transform) }
        return [path.count / 4, path.count / 2, path.count * 3 / 4].map { path[$0] }
    }

    private static func line(from start: CGPoint, to end: CGPoint) -> PKStroke {
        stroke((0...40).map { n in
            CGPoint(x: start.x + (end.x - start.x) * CGFloat(n) / 40, y: start.y + (end.y - start.y) * CGFloat(n) / 40)
        })
    }

    private static func wave(from start: CGPoint, to end: CGFloat) -> PKStroke {
        stroke(stride(from: start.x, through: end, by: 6).map { CGPoint(x: $0, y: start.y + 7 * sin($0 / 5)) })
    }

    private static func stroke(_ points: [CGPoint]) -> PKStroke {
        PKStroke(ink: PKInk(.fountainPen, color: .black), path: PKStrokePath(controlPoints: points.enumerated().map { n, point in
            PKStrokePoint(location: point, timeOffset: Double(n) * 0.008, size: CGSize(width: 3, height: 3), opacity: 1, force: 1,
                          azimuth: 0, altitude: .pi / 2)
        }, creationDate: Date()))
    }

    private func wait(until done: () -> Bool, _ timeout: TimeInterval) { InkStaysDrawnTests.wait(until: done, timeout: timeout) }

    /// A worksheet whose first page holds `strokes`, at the furthest zoom with page point `point` in the middle, its
    /// sharp ink showing.
    private func page(_ strokes: [PKStroke], zoomedOn point: CGPoint, a3: Bool = false, pdf: PDFDocument? = nil) throws -> Page {
        let suiteName = "EmberPadTests.EP254.\(UUID().uuidString)"
        suiteNames.append(suiteName)
        let tools = ToolState(defaults: UserDefaults(suiteName: suiteName)!)
        tools.select(.pen)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ep254-\(UUID().uuidString)", isDirectory: true)
        roots.append(root)
        var session = try StudentMirrorFixture.session(.student, pages: 2, root: root)
        if let pdf = try pdf ?? (a3 ? XCTUnwrap(PDFDocument(data: PaperTemplateRenderer.pdfData(for: .a3Squared))) : nil) {
            session = DocumentSession(record: session.record, pdf: pdf, originalURL: root.appendingPathComponent("sheet.pdf"),
                                      pages: PageManifest(pages: [.pdf(0)]), drawings: [:], store: try LibraryStore(root: root))
        }
        session.update(PKDrawing(strokes: strokes), page: 0)
        let controller = PDFOverlayPageController(session: session, student: StudentDisplayModel(), tools: tools)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication })
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 820, height: 1180)
        window.rootViewController = controller
        window.isHidden = false
        windows.append(window)
        wait(until: { controller.canvases[0]?.window != nil && controller.notesFit != nil }, 3)
        HoldPage.turn(0.5)
        let view = controller.pdfView
        view.scaleFactor = view.maxScaleFactor
        HoldPage.turn(0.3)
        let sheet = try XCTUnwrap(session.pdf.page(at: 0))
        let height = sheet.displayedSize.height, shown = view.bounds.size
        view.go(to: PDFDestination(page: sheet, at: CGPoint(x: point.x - shown.width / view.scaleFactor / 2,
                                                            y: height - point.y + shown.height / view.scaleFactor / 2)))
        let canvas = try XCTUnwrap(controller.canvases[0])
        let ink = try XCTUnwrap(canvas.superview as? PageInkView)
        HoldPage.turn(0.3)
        wait(until: { ink.sharpInk.shown != nil && !ink.sharpInk.isWaiting }, 5)
        XCTAssertNotNil(ink.sharpInk.shown, "the ink is sharp before the test begins")
        XCTAssertTrue(ink.convert(view.bounds, from: view).contains(point))
        HoldPage.turn(0.3)
        return Page(held: HoldPage(controller: controller, session: session, canvas: canvas, base: strokes.count,
                                   hold: try XCTUnwrap(PDFOverlayPageController.holdRecognizer(on: canvas))), ink: ink, window: window)
    }
}

/// Asks the main thread for an answer every 5 ms or so from a thread of its own.
private final class MainThreadWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var longest: CFTimeInterval = 0
    private var isOver = false

    init() {
        Thread.detachNewThread { [self] in
            while lock.withLock({ !isOver }) {
                let answered = DispatchSemaphore(value: 0), now = CACurrentMediaTime()
                DispatchQueue.main.async { answered.signal() }
                _ = answered.wait(timeout: .now() + 5)
                lock.withLock { longest = max(longest, CACurrentMediaTime() - now) }
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
    }

    func stop() -> CFTimeInterval { lock.withLock { isOver = true; return longest } }
}
