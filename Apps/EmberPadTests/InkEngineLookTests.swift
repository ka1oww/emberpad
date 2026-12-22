#if DEBUG
import PencilKit
import XCTest
@testable import EmberPad

/// EP223 stage 0: the engine's ink beside PencilKit's for the same strokes (EP222 report 4.9). The engine is a
/// Debug-only spike; these hold its look to the pass mark and its pieces to what PencilKit records.
@MainActor
final class InkEngineLookTests: XCTestCase {
    private var windows: [UIWindow] = []

    override func tearDown() async throws {
        windows.forEach { $0.isHidden = true }
        windows.removeAll()
        try await super.tearDown()
    }

    // MARK: The look

    func testThePenLooksLikePencilKits() throws {
        let renderer = try InkEngineRenderer()
        for scale in [2, 4] as [CGFloat] {
            let look = try XCTUnwrap(InkEngineLook.measure(InkEngineSynthetic.penSampler(), rect: InkEngineSynthetic.samplerRect,
                                                           scale: scale, renderer: renderer)).result
            print("EP223 look: pen @\(scale): \(look)")
            XCTAssertGreaterThan(look.inkedPixels, 5000)
            XCTAssertLessThanOrEqual(look.share, InkEnginePassMarks.lookShare, "at \(scale) pixels a point: \(look)")
        }
    }

    func testTheHighlighterLooksLikePencilKits() throws {
        let look = try XCTUnwrap(InkEngineLook.measure(InkEngineSynthetic.highlightSampler(), rect: InkEngineSynthetic.highlightSamplerRect,
                                                       renderer: InkEngineRenderer())).result
        print("EP223 look: highlighter @2: \(look)")
        XCTAssertGreaterThan(look.inkedPixels, 50_000)
        XCTAssertLessThanOrEqual(look.share, InkEnginePassMarks.lookShare, "\(look)")
    }

    /// The synthetic highlights stand for real ones: PencilKit records the size `markerSize` says and lays the nib across
    /// the stroke however the Pencil is held, and a stroke it recorded itself looks the same drawn by the engine.
    func testAHighlightPencilKitRecordedItself() throws {
        for (width, step, tilt) in [(8, CGVector(dx: 3, dy: 0.12), (0, CGFloat.pi / 2)), (19.6, CGVector(dx: 2, dy: 2), (2.4, 0.6))]
            as [(CGFloat, CGVector, (CGFloat, CGFloat))] {
            let stroke = try recordedHighlight(width: width, step: step, azimuth: tilt.0, altitude: tilt.1)
            let point = stroke.path[stroke.path.count / 2], size = InkEngineSynthetic.markerSize(forWidth: width)
            XCTAssertEqual(point.size.width, size.width, accuracy: 0.05)
            XCTAssertEqual(point.size.height, size.height, accuracy: 0.05)
            XCTAssertEqual(abs(sin(point.azimuth - atan2(step.dy, step.dx))), 1, accuracy: 0.02, "the nib lies across the stroke")
            let look = try XCTUnwrap(InkEngineLook.measure([stroke], rect: stroke.renderBounds.insetBy(dx: -4, dy: -4).integral,
                                                           renderer: InkEngineRenderer())).result
            print("EP223 look: recorded highlight \(width) wide: \(look)")
            XCTAssertLessThanOrEqual(look.share, InkEnginePassMarks.lookShare, "\(width) wide: \(look)")
        }
    }

    /// PencilKit's marker leaves the ink under it as dark as it was, where plain see-through yellow would grey it.
    func testAHighlightOverPenInkLeavesItBlack() throws {
        let date = Date()
        let pen = InkEngineSynthetic.penStroke((0...60).map { CGPoint(x: 50 + CGFloat($0) * 0.02, y: 10 + CGFloat($0)) }, width: 4, date: date)
        let highlight = InkEngineSynthetic.highlightStroke(from: CGPoint(x: 10, y: 40), to: CGPoint(x: 90, y: 40), width: 19.6, date: date)
        let rect = CGRect(x: 0, y: 0, width: 100, height: 80)
        let look = try XCTUnwrap(InkEngineLook.measure([pen, highlight], rect: rect, scale: 4, renderer: InkEngineRenderer()))
        XCTAssertLessThanOrEqual(look.result.share, InkEnginePassMarks.lookShare, "\(look.result)")
        let row = (0..<400).map { x in (40 * 4 * 400 + x) * 4 }
        func darkest(_ pixels: [UInt8]) -> Int { row.map { Int(pixels[$0]) + 255 - Int(pixels[$0 + 3]) }.min() ?? 255 }
        XCTAssertLessThan(darkest(look.engine), 30)
        XCTAssertEqual(darkest(look.engine), darkest(look.pencilKit), accuracy: 12)
    }

    // MARK: The eraser and the page

    /// The eraser takes exactly its circle: bare inside it, whole outside it, to a pixel; and undo puts it back.
    func testTheEraserCutsExactlyItsCircle() throws {
        let renderer = try InkEngineRenderer()
        // A solid patch of ink to cut in.
        let lines = (0..<40).map { k in
            InkEngineStroke(kind: .round, color: SIMD4(0, 0, 0, 1),
                            pieces: [InkEnginePiece(a: SIMD2(0, Float(k) * 2), b: SIMD2(80, Float(k) * 2), ra: 2, rb: 2, axis: SIMD2(1, 0), aspect: 1, stroke: 0)])
        }
        var page = InkEnginePage(size: CGSize(width: 80, height: 80), strokes: lines)
        let view = InkEngineRenderer.View(origin: .zero, scale: 4, pixels: CGSize(width: 320, height: 320))
        let buffers = renderer.buffers(for: page, updating: nil)
        let before = page.beginErase()
        page.erase(from: CGPoint(x: 40, y: 40), to: CGPoint(x: 40, y: 40), radius: 10)
        XCTAssertTrue(renderer.buffers(for: page, updating: buffers) === buffers, "an erase keeps the page's pieces on the GPU")
        let cut = try XCTUnwrap(renderer.image(.init(buffers: buffers, strokes: nil), view: view)).pixels
        var wrong = 0
        for y in 20..<300 { for x in 20..<300 {
            let distance = hypot((CGFloat(x) + 0.5) / 4 - 40, (CGFloat(y) + 0.5) / 4 - 40), alpha = cut[(y * 320 + x) * 4 + 3]
            if distance < 10 - 0.3, alpha != 0 { wrong += 1 }
            if distance > 10 + 0.3, alpha != 255 { wrong += 1 }
        } }
        XCTAssertEqual(wrong, 0, "pixels on the wrong side of the eraser's circle")
        page.restoreCuts(before)
        XCTAssertTrue(page.cutStrokes.isEmpty)
        let restored = try XCTUnwrap(renderer.image(.init(buffers: renderer.buffers(for: page, updating: buffers), strokes: nil), view: view)).pixels
        XCTAssertEqual(restored[(160 * 320 + 160) * 4 + 3], 255)
    }

    func testAStraightSweepIsOneCutAndASecondSweepItsOwn() {
        let line = InkEngineStroke(kind: .round, color: SIMD4(0, 0, 0, 1),
                                   pieces: [InkEnginePiece(a: SIMD2(0, 50), b: SIMD2(400, 50), ra: 1, rb: 1, axis: SIMD2(1, 0), aspect: 1, stroke: 0)])
        var page = InkEnginePage(size: CGSize(width: 400, height: 100), strokes: [line])
        func sweep(from: CGFloat, to: CGFloat) -> [Int] {
            let counts = page.beginErase()
            var last = CGPoint(x: from, y: 50)
            page.erase(from: last, to: last, radius: 8)
            for x in stride(from: from + 4, through: to, by: 4) { page.erase(from: last, to: CGPoint(x: x, y: 50), radius: 8); last = CGPoint(x: x, y: 50) }
            return counts
        }
        _ = sweep(from: 40, to: 200)
        XCTAssertLessThanOrEqual(page.strokes[0].cuts.count, 2)
        let first = page.strokes[0].cuts
        let counts = sweep(from: 200, to: 300)
        XCTAssertGreaterThan(page.strokes[0].cuts.count, first.count)
        page.restoreCuts(counts)
        XCTAssertEqual(page.strokes[0].cuts, first, "undoing the second sweep leaves the first as it was")
    }

    /// A page kept up to date on the GPU as strokes come and go draws what one sent whole draws.
    func testAPageUpdatedStrokeByStrokeDrawsAsOneSentWhole() throws {
        let renderer = try InkEngineRenderer()
        let strokes = InkEngineSynthetic.page(strokes: 60).map { InkEngineStroke($0) }
        var page = InkEnginePage(size: InkEngineSynthetic.a3)
        var buffers: InkEngineRenderer.Buffers?
        for (k, stroke) in strokes.enumerated() {
            page.append(stroke)
            if k % 7 == 3 { page.removeLast(); buffers = renderer.buffers(for: page, updating: buffers); page.append(stroke) }
            buffers = renderer.buffers(for: page, updating: buffers)
        }
        let view = InkEngineRenderer.View(origin: CGPoint(x: 30, y: 30), scale: 2, pixels: CGSize(width: 1500, height: 300))
        let whole = try XCTUnwrap(renderer.image(strokes, view: view)).pixels
        let kept = try XCTUnwrap(renderer.image(.init(buffers: try XCTUnwrap(buffers), strokes: page.strokes(in: view.rect)), view: view)).pixels
        XCTAssertTrue(whole == kept)
        XCTAssertTrue(whole.contains { $0 != 0 })
    }

    func testThePageFindsTheStrokesARectangleShows() {
        let page = InkEnginePage(size: InkEngineSynthetic.a3, strokes: InkEngineSynthetic.page(strokes: 300).map { InkEngineStroke($0) })
        for rect in [CGRect(x: 100, y: 100, width: 90, height: 40), CGRect(x: -50, y: -50, width: 200, height: 200),
                     CGRect(origin: .zero, size: InkEngineSynthetic.a3)] {
            XCTAssertEqual(page.strokes(in: rect), page.strokes.indices.filter { page.strokes[$0].bounds.intersects(rect) })
        }
    }

    func testStrokesPastAnyEdgeOfThePageAreFiledFoundErasedAndRemoved() {
        let size = CGSize(width: 400, height: 300)
        let spots = [CGPoint(x: 900, y: 150), CGPoint(x: -500, y: 150), CGPoint(x: 200, y: 800), CGPoint(x: 200, y: -600)]
        for spot in spots {
            var page = InkEnginePage(size: size, strokes: [])
            let line = InkEngineStroke(kind: .round, color: SIMD4(0, 0, 0, 1),
                                       pieces: [InkEnginePiece(a: SIMD2(Float(spot.x), Float(spot.y)), b: SIMD2(Float(spot.x) + 20, Float(spot.y) + 20),
                                                               ra: 2, rb: 2, axis: SIMD2(1, 0), aspect: 1, stroke: 0)])
            page.append(line)
            let around = CGRect(x: spot.x - 30, y: spot.y - 30, width: 80, height: 80)
            XCTAssertEqual(page.strokes(in: around), [0])
            XCTAssertEqual(page.strokes(in: CGRect(x: spot.x + 5000, y: spot.y + 5000, width: 10, height: 10)), [])
            XCTAssertEqual(page.erase(from: spot, to: CGPoint(x: spot.x + 20, y: spot.y + 20), radius: 5), 1)
            page.removeLast()
            XCTAssertEqual(page.strokes(in: around), [])
        }
    }

    // MARK: The numbers

    func testPercentilesAreNearestRank() {
        XCTAssertNil(InkEngineSeries().p95)
        let series = InkEngineSeries(values: (1...20).map(Double.init).shuffled())
        XCTAssertEqual(series.p50, 10)
        XCTAssertEqual(series.p95, 19)
        XCTAssertEqual(series.max, 20)
    }

    /// Pen to ink runs to the first display frame that can read the ink, not to the GPU finishing, and pen to screen to the
    /// time the display gives.
    func testTheLedgerTimesEachSampleToTheFrameThatShowsIt() throws {
        var ledger = InkEngineLatencyLedger()
        ledger.sample(at: 10.000)
        ledger.sample(at: 10.004)
        let samples = ledger.pending
        XCTAssertEqual(ledger.frameEncoded(1), 2)
        XCTAssertEqual(ledger.frameEncoded(2), 0, "a frame with no new sample times nothing")
        ledger.displayFrame(at: 10.008)
        XCTAssertEqual(ledger.penToInk.count, 0, "the GPU has not drawn it yet")
        ledger.frameCompleted(1, gpuDoneAt: 10.010)
        XCTAssertTrue(ledger.awaitsDisplay)
        ledger.displayFrame(at: 10.016)
        ledger.displayFrame(at: 10.024)
        XCTAssertFalse(ledger.awaitsDisplay)
        XCTAssertEqual(ledger.penToGPU.max ?? 0, 10, accuracy: 0.001)
        XCTAssertEqual(ledger.penToInk.values.count, 2)
        XCTAssertEqual(ledger.penToInk.max ?? 0, 16, accuracy: 0.001)
        ledger.framePresented(samples, at: 10.025)
        XCTAssertEqual(ledger.penToScreen.max ?? 0, 25, accuracy: 0.001)
        ledger.framePresented(samples, at: 0)
        XCTAssertEqual(ledger.framesWithoutPresentTime, 1)
        XCTAssertEqual(ledger.penToScreen.count, 2)
    }

    func testFramesASecondAndReadings() {
        var clock = InkEngineFrameClock()
        XCTAssertNil(clock.fps)
        for k in 0...60 { clock.frame(at: 5 + Double(k) / 60) }
        XCTAssertEqual(clock.fps ?? 0, 60, accuracy: 0.001)
        XCTAssertEqual(clock.gaps.max ?? 0, 1000.0 / 60, accuracy: 0.001)
        XCTAssertEqual(InkEngineReading(name: "", value: 28, unit: "ms", passMark: 28, atMost: true).passed, true)
        XCTAssertEqual(InkEngineReading(name: "", value: 54, unit: "fps", passMark: 55, atMost: false).passed, false)
        XCTAssertNil(InkEngineReading(name: "", value: nil, unit: "ms", passMark: 28, atMost: true).passed)
        XCTAssertGreaterThan(InkEngineMemory.footprintBytes() ?? 0, 1_000_000)
    }

    /// The Pencil writes, erases and undoes on the engine's own surface, and its samples are timed.
    func testWritingErasingAndUndoOnTheEnginesSurface() throws {
        let stage = try InkEngineStage(strokes: [])
        defer { stage.close() }
        stage.pen((0...60).map { CGPoint(x: 100 + CGFloat($0) * 3, y: 200) })
        // Every sample's frame has been drawn and read, however slow the machine.
        let end = CACurrentMediaTime() + 10
        while stage.canvas.ledger.penToInk.count < 62, CACurrentMediaTime() < end { StressPage.pump(0.02) }
        XCTAssertEqual(stage.canvas.strokeCount, 1)
        XCTAssertEqual(stage.canvas.ledger.penToInk.count, 62, "every sample is timed once: the touch, 60 moves and the lift")
        XCTAssertGreaterThan(stage.canvas.redrawTotal.count, 0)
        let everywhere = CGRect(origin: .zero, size: InkEngineSynthetic.a3)
        XCTAssertEqual(stage.canvas.strokesShown(in: everywhere), [0])
        stage.canvas.tool = .eraser
        stage.pen((0...20).map { CGPoint(x: 190, y: 180 + CGFloat($0) * 2) })
        XCTAssertEqual(stage.canvas.page.cutStrokes, [0])
        stage.canvas.undoLast()
        XCTAssertEqual(stage.canvas.page.cutStrokes, [])
        stage.canvas.tool = .highlighter
        stage.pen((0...60).map { CGPoint(x: 100 + CGFloat($0) * 3, y: 260) })
        XCTAssertEqual(stage.canvas.writtenStrokes.map(\.ink.inkType), [.fountainPen, .marker])
        XCTAssertEqual(stage.canvas.strokesShown(in: everywhere), [0, 1], "a stroke just written is drawn from the page")
        stage.canvas.undoLast()
        stage.canvas.undoLast()
        XCTAssertEqual(stage.canvas.strokeCount, 0)
        XCTAssertEqual(stage.canvas.strokesShown(in: everywhere), [])
        XCTAssertTrue(stage.canvas.writtenStrokes.isEmpty)
    }

    // MARK: Helpers

    /// A highlight drawn through PencilKit's own drawing recogniser with EmberPad's highlighter tool `width` wide, as
    /// PencilKit records it.
    private func recordedHighlight(width: CGFloat, step: CGVector, azimuth: CGFloat, altitude: CGFloat) throws -> PKStroke {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication })
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        let canvas = PKCanvasView(frame: window.bounds)
        canvas.drawingPolicy = .pencilOnly
        canvas.backgroundColor = .white
        // EmberPad's highlighter tool (`ToolSettings.pencilTool(for: .highlighter)`) in its default yellow.
        canvas.tool = PKInkingTool(.marker, color: UIColor.emberHighlighterYellow.withAlphaComponent(Theme.highlighterDefaultOpacity),
                                   width: width)
        let root = UIViewController()
        root.view.addSubview(canvas)
        window.rootViewController = root
        window.isHidden = false
        windows.append(window)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let recognizer = canvas.drawingGestureRecognizer
        let points = (0...80).map { CGPoint(x: 300 + CGFloat($0) * step.dx, y: 100 + CGFloat($0) * step.dy) }
        let touch = PencilTouchStub(window: window, view: canvas, at: canvas.convert(points[0], to: nil))
        touch.tilt = (azimuth, altitude)
        _ = recognizer.delegate?.gestureRecognizer?(recognizer, shouldReceive: touch)
        recognizer.touchesBegan([touch], with: PencilEventStub(touch))
        for point in points.dropFirst() {
            touch.point = canvas.convert(point, to: nil)
            touch.time = ProcessInfo.processInfo.systemUptime
            touch.stubPhase = .moved
            recognizer.touchesMoved([touch], with: PencilEventStub(touch))
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 240))
        }
        touch.time = ProcessInfo.processInfo.systemUptime
        touch.stubPhase = .ended
        recognizer.touchesEnded([touch], with: PencilEventStub(touch))
        let end = Date().addingTimeInterval(3)
        while canvas.drawing.strokes.isEmpty, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return try XCTUnwrap(canvas.drawing.strokes.last)
    }
}
#endif
