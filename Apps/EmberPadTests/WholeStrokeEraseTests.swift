import XCTest
import PDFKit
import PencilKit
import EmberSyncKit
@testable import EmberPad

/// EP99: the whole-stroke eraser in GoodNotes' sizes. Its geometry, the size choice it shares with the partial eraser
/// and how that choice is kept, and, with stand-in Pencil touches, that it waits for PencilKit's commit (EP94) and
/// keeps pen ink under "Erase highlighter only". All data is synthetic.
@MainActor
final class WholeStrokeEraseTests: XCTestCase {
    private var suiteName = ""
    private var roots: [URL] = []
    private var windows: [UIWindow] = []

    override func tearDown() {
        windows.forEach { $0.isHidden = true }
        windows = []
        roots.forEach { try? FileManager.default.removeItem(at: $0) }
        roots = []
        if !suiteName.isEmpty { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        super.tearDown()
    }

    // MARK: Geometry

    func testTheCircleTakesInkItTouchesAndLeavesInkBeyondIt() {
        let line = WholeStrokeErase.Ink(points: [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0)], halfWidth: 1)
        // Swept up and down 10 points beside the line's end: radius 9 plus its half width reaches it, 8.5 does not.
        XCTAssertTrue(line.isTouched(from: CGPoint(x: 110, y: -20), to: CGPoint(x: 110, y: 20), radius: 9.01))
        XCTAssertFalse(line.isTouched(from: CGPoint(x: 110, y: -20), to: CGPoint(x: 110, y: 20), radius: 8.5))
        // Swept across the line's middle, the smallest circle takes it.
        XCTAssertTrue(line.isTouched(from: CGPoint(x: 50, y: -20), to: CGPoint(x: 50, y: 20), radius: 0.1))
        // A tap: a sweep of no length is the circle where it touched.
        XCTAssertTrue(line.isTouched(from: CGPoint(x: 50, y: 5), to: CGPoint(x: 50, y: 5), radius: 4.5))
        XCTAssertFalse(line.isTouched(from: CGPoint(x: 50, y: 5), to: CGPoint(x: 50, y: 5), radius: 3.5))
        XCTAssertFalse(line.isTouched(from: CGPoint(x: 50, y: 5), to: CGPoint(x: 50, y: 5), radius: 0), "no circle, no erase")
        let dot = WholeStrokeErase.Ink(points: [CGPoint(x: 10, y: 10)])
        XCTAssertTrue(dot.isTouched(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 20, y: 0), radius: 10.01))
        XCTAssertFalse(dot.isTouched(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 20, y: 0), radius: 9.9))
    }

    func testTouchedListsOnlyTheStrokesWithinReach() {
        let inks = [0, 5, 15, 30].map { x in
            WholeStrokeErase.Ink(points: [CGPoint(x: x, y: 0), CGPoint(x: x, y: 100)])
        }
        let sweep = (CGPoint(x: 0, y: 20), CGPoint(x: 0, y: 80))
        XCTAssertEqual(WholeStrokeErase.touched(inks, from: sweep.0, to: sweep.1, radius: 4), [0])
        XCTAssertEqual(WholeStrokeErase.touched(inks, from: sweep.0, to: sweep.1, radius: 12), [0, 1])
        XCTAssertEqual(WholeStrokeErase.touched(inks, from: sweep.0, to: sweep.1, radius: 40), [0, 1, 2, 3])
    }

    func testStrokeInkFollowsItsTransformAndWidth() {
        let stroke = Self.line(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 0, y: 100), width: 4)
        var moved = stroke
        moved.transform = CGAffineTransform(translationX: 50, y: 0)
        let ink = WholeStrokeErase.Ink(moved)
        XCTAssertEqual(ink.halfWidth, 2, accuracy: 0.001)
        XCTAssertTrue(ink.isTouched(from: CGPoint(x: 40, y: 50), to: CGPoint(x: 40, y: 50), radius: 8.1))
        XCTAssertFalse(ink.isTouched(from: CGPoint(x: 40, y: 50), to: CGPoint(x: 40, y: 50), radius: 7.9))
        XCTAssertFalse(ink.isTouched(from: CGPoint(x: 0, y: 50), to: CGPoint(x: 0, y: 50), radius: 10), "not where it was")
    }

    /// A stroke the partial eraser cut is tested only where it still shows: the circle over the cut takes nothing.
    func testAMaskedStrokeIsTestedOnlyWhereItShows() {
        var stroke = Self.line(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 0, y: 100), width: 1)
        stroke.mask = UIBezierPath(rect: CGRect(x: -5, y: 0, width: 10, height: 40))
        let ink = WholeStrokeErase.Ink(stroke)
        XCTAssertFalse(ink.isTouched(from: CGPoint(x: 0, y: 70), to: CGPoint(x: 0, y: 70), radius: 10), "the cut part is gone")
        XCTAssertTrue(ink.isTouched(from: CGPoint(x: 0, y: 30), to: CGPoint(x: 0, y: 30), radius: 2))
    }

    func testSegmentDistance() {
        let d = WholeStrokeErase.segmentDistance(CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 0), CGPoint(x: 5, y: -5), CGPoint(x: 5, y: 5))
        XCTAssertEqual(d, 0, "crossing")
        let apart = WholeStrokeErase.segmentDistance(CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 0), CGPoint(x: 0, y: 3), CGPoint(x: 10, y: 3))
        XCTAssertEqual(apart, 3, accuracy: 0.0001)
        let ends = WholeStrokeErase.segmentDistance(CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 4, y: 4), CGPoint(x: 4, y: 8))
        XCTAssertEqual(ends, 5, accuracy: 0.0001)
    }

    // MARK: The size choice

    /// The toolbar's size dots set the whole-stroke eraser's size, and the tool is applied to the pages again.
    func testChoosingASizeWithWholeStrokeSetsItsSize() {
        let tools = makeTools()
        tools.select(.eraser)
        XCTAssertEqual(tools.settings.eraserMode, .wholeStroke, "the default eraser")
        var applied = 0
        tools.onToolChange = { _ in applied += 1 }
        for index in [0, 2, 1] {
            tools.selectEraserSize(index)
            XCTAssertEqual(tools.settings.eraserSizeIndex, index)
            XCTAssertEqual(EraserPreview.diameter(for: tools.settings), Theme.eraserSizes[index], accuracy: 0.001)
        }
        XCTAssertEqual(applied, 3, "each new size reaches the pages")
    }

    /// One size for both modes, as GoodNotes: a size chosen with one is the other's too, and it is kept on relaunch.
    func testTheSizeIsSharedByBothModesAndKept() {
        let tools = makeTools()
        tools.select(.eraser)
        tools.selectEraserSize(2)
        tools.setEraserMode(.partial)
        XCTAssertEqual(tools.settings.eraserSizeIndex, 2)
        XCTAssertEqual(try XCTUnwrap(tools.pencilTool as? PKEraserTool).width, Theme.eraserSizes[2], accuracy: 0.001)
        tools.selectEraserSize(0)
        tools.setEraserMode(.wholeStroke)
        XCTAssertEqual(EraserPreview.diameter(for: tools.settings), Theme.eraserSizes[0], accuracy: 0.001)

        let relaunched = ToolState(defaults: UserDefaults(suiteName: suiteName)!)
        XCTAssertEqual(relaunched.settings.eraserMode, .wholeStroke)
        XCTAssertEqual(relaunched.settings.eraserSizeIndex, 0)
        XCTAssertEqual(EraserPreview.diameter(for: relaunched.settings), Theme.eraserSizes[0], accuracy: 0.001)
    }

    // MARK: On the worksheet

    /// EP94: a stroke PencilKit has not committed yet (a pen stroke written just before the eraser was chosen) must
    /// not be thrown away by the erase. The erase waits for the commit, then takes what the sweep touched.
    func testTheEraseWaitsForPencilKitsCommit() throws {
        let tools = makeTools()
        let session = try makeSession()
        let controller = try host(session, tools: tools)
        let canvas = try XCTUnwrap(controller.canvases[0])
        let window = try XCTUnwrap(canvas.window)
        let lines = PKDrawing(strokes: [200, 400].map { Self.line(from: CGPoint(x: $0, y: 100), to: CGPoint(x: $0, y: 300), width: 1) })
        canvas.drawing = lines
        controller.canvasViewDrawingDidChange(canvas)
        tools.select(.eraser)
        let id = ObjectIdentifier(canvas)
        controller.inkFlights.began(canvas: id, at: Date())
        controller.inkFlights.ended(canvas: id, cancelled: false)

        let space = canvas.pageSpace
        var stroke = PencilStroke(window: window, view: canvas, recognizers: [controller.eraserTouch])
        stroke.down(at: space.convert(CGPoint(x: 200, y: 120), to: nil))
        stroke.move(to: space.convert(CGPoint(x: 200, y: 280), to: nil))
        XCTAssertEqual(canvas.drawing.strokes.count, 2, "nothing changes while PencilKit holds a stroke")
        stroke.lift()
        XCTAssertNotNil(controller.wholeStrokeErase, "the erase is still waiting")
        XCTAssertEqual(canvas.drawing.strokes.count, 2)

        controller.inkFlights.remove(canvas: id)
        let deadline = Date().addingTimeInterval(2)
        while controller.wholeStrokeErase != nil, Date() < deadline { PencilStroke.turn(0.02) }
        XCTAssertNil(controller.wholeStrokeErase)
        XCTAssertEqual(canvas.drawing.strokes.count, 1, "the swept line went once PencilKit was done")
        XCTAssertEqual(canvas.undoManager?.undoActionName, "Erase")
    }

    /// EP113: PencilKit draws every drawing it is given in turn, so an erase made while the page was still drawing ink
    /// that had just landed was drawn after the landed page, and a stroke it erased showed again for a frame. The
    /// erase waits until the page has drawn the landing, then takes what the sweep touched.
    func testTheEraseWaitsWhileThePageDrawsALanding() throws {
        let tools = makeTools()
        let session = try makeSession()
        let controller = try host(session, tools: tools)
        let canvas = try XCTUnwrap(controller.canvases[0])
        let window = try XCTUnwrap(canvas.window)
        let pageView = try XCTUnwrap(canvas.superview as? PageInkView)
        let lines = [200, 400].map { Self.line(from: CGPoint(x: $0, y: 100), to: CGPoint(x: $0, y: 300), width: 1) }
        canvas.drawing = PKDrawing(strokes: lines)
        controller.canvasViewDrawingDidChange(canvas)
        PencilStroke.turn(0.5)
        tools.select(.eraser)

        canvas.drawing = PKDrawing(strokes: lines + [Self.line(from: CGPoint(x: 300, y: 100), to: CGPoint(x: 300, y: 300), width: 1)])
        controller.canvasViewDrawingDidChange(canvas)
        PencilStroke.turn(0.5)
        // Ink lands, and the page has not redrawn a tile since: as PencilKit leaves it for the first frames after.
        let tiles = pageView.pageTiles()
        pageView.pageDrawingDidChange()
        pageView.handOver([], since: tiles)
        XCTAssertTrue(pageView.isDrawingLanding)

        let space = canvas.pageSpace
        var stroke = PencilStroke(window: window, view: canvas, recognizers: [controller.eraserTouch])
        stroke.down(at: space.convert(CGPoint(x: 200, y: 120), to: nil))
        stroke.move(to: space.convert(CGPoint(x: 200, y: 280), to: nil), steps: 2)
        XCTAssertTrue(pageView.isDrawingLanding, "a few frames on, the page has still not drawn the landing")
        XCTAssertEqual(canvas.drawing.strokes.count, 3, "nothing changes while the page draws the landing")
        stroke.lift()

        let deadline = Date().addingTimeInterval(2)
        while controller.wholeStrokeErase != nil, Date() < deadline { PencilStroke.turn(0.02) }
        XCTAssertNil(controller.wholeStrokeErase)
        XCTAssertFalse(pageView.isDrawingLanding)
        XCTAssertEqual(canvas.drawing.strokes.count, 2, "the swept line went once the page had drawn the landing")
        XCTAssertEqual(canvas.undoManager?.undoActionName, "Erase")
    }

    /// EP193: PencilKit redraws every tile holding ink for each drawing the page is given, and a sweep finds a stroke
    /// to take on almost every sample. Given one drawing a sample, a page full of ink on the iPad drew them one after
    /// another and the ink went slowly behind the Pencil. The page now has one erase drawing to draw at a time: what
    /// the sweep takes meanwhile goes in the next, and the page still ends with every touched stroke gone, saved, and
    /// one undo step. EP216: the page is given drawings during a sweep only where no patch can show the erase, as here.
    func testASweepGivesThePageOneDrawingAtATime() throws {
        let tools = makeTools()
        let session = try makeSession()
        let controller = try host(session, tools: tools)
        let canvas = try XCTUnwrap(controller.canvases[0])
        let window = try XCTUnwrap(canvas.window)
        try XCTUnwrap(canvas.superview as? PageInkView).erasePatchLimit = 0
        // A page full of ink below, and 40 lines 8 pt apart that the sweep crosses, one or so a sample.
        let filler = (0..<200).map { n -> PKStroke in
            let x = 60 + CGFloat(n % 20) * 24, y = 380 + CGFloat(n / 20) * 20
            return Self.line(from: CGPoint(x: x, y: y), to: CGPoint(x: x + 16, y: y + 10), width: 1.5)
        }
        let lines = (0..<40).map { Self.line(from: CGPoint(x: 100 + CGFloat($0) * 8, y: 100), to: CGPoint(x: 100 + CGFloat($0) * 8, y: 300), width: 1) }
        canvas.drawing = PKDrawing(strokes: filler + lines)
        controller.canvasViewDrawingDidChange(canvas)
        PencilStroke.turn(1)
        tools.select(.eraser)
        tools.selectEraserSize(0)
        PencilStroke.turn(0.3)

        // The sweep's samples come in bursts of five, as an iPad's do while PencilKit is still drawing a page full of
        // ink: straight to the eraser, with no turn of the run loop between them, so PencilKit cannot have reported
        // the last drawing drawn.
        let given = controller.wholeStrokeEraseDrawingCount
        let space = canvas.pageSpace
        var stroke = PencilStroke(window: window, view: canvas, recognizers: [controller.eraserTouch])
        stroke.down(at: space.convert(CGPoint(x: 90, y: 200), to: nil))
        var perBurst: [Int] = []
        for burst in 0..<9 {
            let start = controller.wholeStrokeEraseDrawingCount
            for step in 1...5 {
                let point = space.convert(CGPoint(x: 90 + CGFloat(burst * 5 + step) * 8, y: 200), to: controller.pdfView)
                controller.eraserTouchEvent(.moved([LiveInkSample(location: point)], predicted: []))
            }
            perBurst.append(controller.wholeStrokeEraseDrawingCount - start)
            PencilStroke.turn(1.0 / 60)
        }
        let duringSweep = controller.wholeStrokeEraseDrawingCount - given
        stroke.lift()
        let deadline = Date().addingTimeInterval(2)
        while controller.wholeStrokeErase != nil, Date() < deadline { PencilStroke.turn(0.02) }
        print("EP193 sweep: drawings given per burst \(perBurst), \(controller.wholeStrokeEraseDrawingCount - given) in all")

        XCTAssertNil(controller.wholeStrokeErase)
        XCTAssertEqual(perBurst.filter { $0 > 1 }, [], "never a second drawing before PencilKit has drawn the last")
        XCTAssertGreaterThanOrEqual(duringSweep, 1, "the erase shows during the sweep, not only on the lift")
        XCTAssertEqual(canvas.drawing.strokes.count, filler.count, "every line the sweep crossed went, and the ink below stayed")
        XCTAssertEqual(session.drawing(on: 0).dataRepresentation(), canvas.drawing.dataRepresentation(), "the page saves what is shown")
        XCTAssertEqual(canvas.undoManager?.undoActionName, "Erase", "one undo step")
        canvas.undoManager?.undo()
        XCTAssertEqual(canvas.drawing.strokes.count, filler.count + lines.count, "undo brings every erased line back")
        canvas.undoManager?.redo()
        XCTAssertEqual(canvas.drawing.strokes.count, filler.count, "redo erases them again")
    }

    /// EP216: PencilKit redraws every tile holding ink for each drawing the page is given, so on an A3 page full of
    /// ink each drawing an erase gave the page cost a full pass. While the eraser is down the page now keeps its
    /// drawing: patches over the squares under the strokes taken show the ink the page keeps there, and the page is
    /// given its drawing once, at the lift. What is erased, saved and undone is as before.
    func testALongSweepOnAFullA3PageGivesThePageOneDrawing() throws {
        let tools = makeTools()
        let (session, store) = try makeA3Session()
        let controller = try host(session, tools: tools)
        let canvas = try XCTUnwrap(controller.canvases[0])
        let window = try XCTUnwrap(canvas.window)
        let pageView = try XCTUnwrap(canvas.superview as? PageInkView)
        let space = canvas.pageSpace
        let ink = Self.fullPage(space.bounds.size)
        canvas.drawing = PKDrawing(strokes: ink)
        controller.canvasViewDrawingDidChange(canvas)
        PencilStroke.turn(1)
        tools.select(.eraser)
        tools.selectEraserSize(1)
        PencilStroke.turn(0.3)
        let before = canvas.drawing.dataRepresentation()
        let given = controller.wholeStrokeEraseDrawingCount

        // About two seconds of erasing, back and forth across the part of the page on screen.
        let shown = space.convert(window.bounds, from: window).intersection(space.bounds).insetBy(dx: 40, dy: 60)
        // Back to where the Pencil came down at the end, where the stand-in touch lifts.
        let zigzag = Self.zigzag(in: shown, passes: 4, samplesPerPass: 30)
        let path = zigzag + [zigzag[0]]
        var stroke = PencilStroke(window: window, view: canvas, recognizers: [controller.eraserTouch])
        stroke.down(at: space.convert(path[0], to: nil))
        var patched = 0
        for point in path.dropFirst() {
            controller.eraserTouchEvent(.moved([LiveInkSample(location: space.convert(point, to: controller.pdfView))], predicted: []))
            PencilStroke.turn(1.0 / 60)
            patched = max(patched, pageView.erasePatchCells.count)
        }
        PencilStroke.turn(0.5)
        let kept = try XCTUnwrap(controller.wholeStrokeErase).strokes
        print("EP216 sweep: \(ink.count) strokes, \(ink.count - kept.count) erased, at most \(patched) patches shown")
        XCTAssertGreaterThan(ink.count - kept.count, 100, "the sweep erased a good part of the page")
        XCTAssertEqual(controller.wholeStrokeEraseDrawingCount, given, "the page keeps its drawing while the eraser is down")
        XCTAssertEqual(canvas.drawing.strokes.count, ink.count)
        XCTAssertGreaterThan(patched, 0, "patches show the erase meanwhile")
        XCTAssertGreaterThan(pageView.erasePatchCells.count, 0)
        let keptIDs = Set(kept.map(InkStrokeID.init))
        for strokes in pageView.erasePatchStrokes {
            XCTAssertTrue(strokes.allSatisfy { keptIDs.contains(InkStrokeID($0)) }, "a patch draws only ink the page keeps")
        }
        XCTAssertEqual(session.drawing(on: 0).strokes.count, kept.count, "the student view follows the sweep")

        stroke.lift()
        var deadline = Date().addingTimeInterval(2)
        while controller.wholeStrokeErase != nil, Date() < deadline { PencilStroke.turn(0.02) }
        XCTAssertNil(controller.wholeStrokeErase)
        XCTAssertEqual(controller.wholeStrokeEraseDrawingCount - given, 1, "one drawing, at the lift")
        XCTAssertEqual(canvas.drawing.strokes.map(InkStrokeID.init), kept.map(InkStrokeID.init), "the page keeps what the patches showed")
        let lifted = CACurrentMediaTime()
        deadline = Date().addingTimeInterval(3)
        while pageView.erasePatchCount > 0, Date() < deadline { PencilStroke.turn(0.02) }
        XCTAssertEqual(pageView.erasePatchCount, 0, "the patches go once the page has redrawn its tiles")
        print("EP216 patches went \(Int((CACurrentMediaTime() - lifted) * 1000)) ms after the lift")
        XCTAssertFalse(canvas.subviews.contains { $0 is PKCanvasView && !pageView.isLivePenLayer($0) }, "no patch is left in the page")

        // Saved as shown, and one undo step that brings the page back exactly.
        XCTAssertEqual(session.drawing(on: 0).dataRepresentation(), canvas.drawing.dataRepresentation(), "the page saves what is shown")
        try wait { try await session.flush() }
        let pageID = session.pages.pages[0].id
        let saved = try XCTUnwrap(try wait { try await store.drawing(documentID: session.record.id, pageID: pageID) })
        XCTAssertEqual(try PKDrawing(data: saved).strokes.map(InkStrokeID.init), kept.map(InkStrokeID.init), "the file holds the erased page")
        XCTAssertEqual(canvas.undoManager?.undoActionName, "Erase", "one undo step")
        canvas.undoManager?.undo()
        XCTAssertEqual(canvas.drawing.dataRepresentation(), before, "undo brings the page back as it was")
        XCTAssertEqual(session.drawing(on: 0).dataRepresentation(), before)
        XCTAssertFalse(canvas.undoManager?.canUndo ?? true, "the sweep was one undo step")
        canvas.undoManager?.redo()
        XCTAssertEqual(canvas.drawing.strokes.map(InkStrokeID.init), kept.map(InkStrokeID.init), "redo erases it again")
        XCTAssertEqual(session.drawing(on: 0).strokes.map(InkStrokeID.init), kept.map(InkStrokeID.init))
    }

    /// EP216: the ink can be drawn for a new zoom while the eraser is down. The patches keep their squares and are cut
    /// to them again, the page is still given one drawing at the lift, and the patches still go.
    func testAZoomDuringAnEraseKeepsThePatches() throws {
        let tools = makeTools()
        let (session, _) = try makeA3Session()
        let controller = try host(session, tools: tools)
        let canvas = try XCTUnwrap(controller.canvases[0])
        let window = try XCTUnwrap(canvas.window)
        let pageView = try XCTUnwrap(canvas.superview as? PageInkView)
        let space = canvas.pageSpace
        let ink = Self.fullPage(space.bounds.size)
        canvas.drawing = PKDrawing(strokes: ink)
        controller.canvasViewDrawingDidChange(canvas)
        PencilStroke.turn(1)
        tools.select(.eraser)
        tools.selectEraserSize(0)
        PencilStroke.turn(0.3)
        let given = controller.wholeStrokeEraseDrawingCount

        let shown = space.convert(window.bounds, from: window).intersection(space.bounds).insetBy(dx: 60, dy: 80)
        var stroke = PencilStroke(window: window, view: canvas, recognizers: [controller.eraserTouch])
        func sweep(at y: CGFloat) {
            for step in 0...20 {
                let point = CGPoint(x: shown.minX + shown.width * CGFloat(step) / 20, y: y)
                controller.eraserTouchEvent(.moved([LiveInkSample(location: space.convert(point, to: controller.pdfView))], predicted: []))
                PencilStroke.turn(1.0 / 60)
            }
        }
        stroke.down(at: space.convert(CGPoint(x: shown.minX, y: shown.minY), to: nil))
        sweep(at: shown.minY)
        PencilStroke.turn(0.5)
        let cells = pageView.erasePatchCells
        XCTAssertFalse(cells.isEmpty)
        let scale = pageView.inkScale

        pageView.setPDFScale(scale * 2)
        PencilStroke.turn(0.5)
        XCTAssertEqual(pageView.inkScale, scale * 2, "the ink is drawn for the new zoom")
        let now = pageView.erasePatchCells
        XCTAssertTrue(cells.allSatisfy { now.contains($0) }, "each patch keeps its square")
        XCTAssertEqual(controller.wholeStrokeEraseDrawingCount, given, "the zoom gives the page no drawing")

        sweep(at: shown.midY)
        // Back to where the Pencil came down, where the stand-in touch lifts.
        let start = CGPoint(x: shown.minX, y: shown.minY)
        controller.eraserTouchEvent(.moved([LiveInkSample(location: space.convert(start, to: controller.pdfView))], predicted: []))
        PencilStroke.turn(0.3)
        let kept = try XCTUnwrap(controller.wholeStrokeErase).strokes
        XCTAssertGreaterThan(pageView.erasePatchCells.count, cells.count, "the squares the sweep reaches after the zoom have patches too")
        stroke.lift()
        var deadline = Date().addingTimeInterval(2)
        while controller.wholeStrokeErase != nil, Date() < deadline { PencilStroke.turn(0.02) }
        XCTAssertEqual(controller.wholeStrokeEraseDrawingCount - given, 1, "one drawing, at the lift")
        XCTAssertEqual(canvas.drawing.strokes.map(InkStrokeID.init), kept.map(InkStrokeID.init))
        XCTAssertLessThan(kept.count, ink.count)
        deadline = Date().addingTimeInterval(3)
        while pageView.erasePatchCount > 0, Date() < deadline { PencilStroke.turn(0.02) }
        XCTAssertEqual(pageView.erasePatchCount, 0, "the patches go once the page has redrawn")
    }

    /// EP216: an undo straight after an erase, while its patches still stand in for parts of the page, takes them away
    /// with the erase.
    func testAnUndoTakesThePatchesAway() throws {
        let tools = makeTools()
        let (session, _) = try makeA3Session()
        let controller = try host(session, tools: tools)
        let canvas = try XCTUnwrap(controller.canvases[0])
        let window = try XCTUnwrap(canvas.window)
        let pageView = try XCTUnwrap(canvas.superview as? PageInkView)
        let space = canvas.pageSpace
        let ink = Self.fullPage(space.bounds.size)
        canvas.drawing = PKDrawing(strokes: ink)
        controller.canvasViewDrawingDidChange(canvas)
        PencilStroke.turn(1)
        tools.select(.eraser)
        PencilStroke.turn(0.3)
        let before = canvas.drawing.dataRepresentation()
        let shown = space.convert(window.bounds, from: window).intersection(space.bounds).insetBy(dx: 60, dy: 80)
        var stroke = PencilStroke(window: window, view: canvas, recognizers: [controller.eraserTouch])
        stroke.down(at: space.convert(CGPoint(x: shown.minX, y: shown.midY), to: nil))
        for step in 0...10 {
            let point = CGPoint(x: shown.minX + shown.width * CGFloat(step) / 10, y: shown.midY)
            controller.eraserTouchEvent(.moved([LiveInkSample(location: space.convert(point, to: controller.pdfView))], predicted: []))
            PencilStroke.turn(1.0 / 60)
        }
        PencilStroke.turn(0.4)
        XCTAssertGreaterThan(pageView.erasePatchCount, 0)
        stroke.lift()
        XCTAssertNil(controller.wholeStrokeErase, "the erase is done")
        // At once, before the page has redrawn.
        canvas.undoManager?.undo()
        XCTAssertEqual(pageView.erasePatchCount, 0, "the undo takes the patches with the erase")
        XCTAssertEqual(canvas.drawing.dataRepresentation(), before)
        XCTAssertEqual(session.drawing(on: 0).dataRepresentation(), before)
    }

    /// EP216: an erase that ends while PencilKit still holds a stroke keeps its patches up, and the page is given the
    /// erase once PencilKit has committed it: the erased strokes never show again.
    func testAnEraseEndingUnderAStrokeInFlightStillGivesThePageItsDrawing() throws {
        let tools = makeTools()
        let (session, _) = try makeA3Session()
        let controller = try host(session, tools: tools)
        let canvas = try XCTUnwrap(controller.canvases[0])
        let window = try XCTUnwrap(canvas.window)
        let pageView = try XCTUnwrap(canvas.superview as? PageInkView)
        let space = canvas.pageSpace
        let ink = Self.fullPage(space.bounds.size)
        canvas.drawing = PKDrawing(strokes: ink)
        controller.canvasViewDrawingDidChange(canvas)
        PencilStroke.turn(1)
        tools.select(.eraser)
        PencilStroke.turn(0.3)
        let shown = space.convert(window.bounds, from: window).intersection(space.bounds).insetBy(dx: 60, dy: 80)
        var stroke = PencilStroke(window: window, view: canvas, recognizers: [controller.eraserTouch])
        stroke.down(at: space.convert(CGPoint(x: shown.minX, y: shown.midY), to: nil))
        for step in 0...10 {
            let point = CGPoint(x: shown.minX + shown.width * CGFloat(step) / 10, y: shown.midY)
            controller.eraserTouchEvent(.moved([LiveInkSample(location: space.convert(point, to: controller.pdfView))], predicted: []))
            PencilStroke.turn(1.0 / 60)
        }
        let kept = try XCTUnwrap(controller.wholeStrokeErase).strokes
        XCTAssertLessThan(kept.count, ink.count)
        let id = ObjectIdentifier(canvas)
        controller.inkFlights.began(canvas: id, at: Date())
        stroke.lift()
        let deadline = Date().addingTimeInterval(PDFOverlayPageController.wholeStrokeEraseMaxWait + 2)
        while controller.wholeStrokeErase != nil, Date() < deadline { PencilStroke.turn(0.02) }
        XCTAssertNil(controller.wholeStrokeErase)
        XCTAssertGreaterThan(pageView.erasePatchCount, 0, "the patches keep showing the erase")
        XCTAssertEqual(canvas.drawing.strokes.count, ink.count, "the page is not changed under the stroke in flight")

        controller.inkFlights.ended(canvas: id, cancelled: false)
        controller.inkFlights.remove(canvas: id)
        let landing = Date().addingTimeInterval(3)
        while canvas.drawing.strokes.count != kept.count, Date() < landing { PencilStroke.turn(0.02) }
        XCTAssertEqual(canvas.drawing.strokes.map(InkStrokeID.init), kept.map(InkStrokeID.init),
                       "the page is given the erase once PencilKit holds no stroke")
    }

    /// EP216: an undo that comes before an erase ending under a stroke in flight has landed leaves the undone drawing.
    func testAnUndoBeforeAnUnlandedEraseLandsIsNotOverwritten() throws {
        let tools = makeTools()
        let (session, _) = try makeA3Session()
        let controller = try host(session, tools: tools)
        let canvas = try XCTUnwrap(controller.canvases[0])
        let window = try XCTUnwrap(canvas.window)
        let pageView = try XCTUnwrap(canvas.superview as? PageInkView)
        let space = canvas.pageSpace
        let ink = Self.fullPage(space.bounds.size)
        canvas.drawing = PKDrawing(strokes: ink)
        controller.canvasViewDrawingDidChange(canvas)
        PencilStroke.turn(1)
        tools.select(.eraser)
        PencilStroke.turn(0.3)
        let before = canvas.drawing.dataRepresentation()
        let shown = space.convert(window.bounds, from: window).intersection(space.bounds).insetBy(dx: 60, dy: 80)
        var stroke = PencilStroke(window: window, view: canvas, recognizers: [controller.eraserTouch])
        stroke.down(at: space.convert(CGPoint(x: shown.minX, y: shown.midY), to: nil))
        for step in 0...10 {
            let point = CGPoint(x: shown.minX + shown.width * CGFloat(step) / 10, y: shown.midY)
            controller.eraserTouchEvent(.moved([LiveInkSample(location: space.convert(point, to: controller.pdfView))], predicted: []))
            PencilStroke.turn(1.0 / 60)
        }
        let id = ObjectIdentifier(canvas)
        controller.inkFlights.began(canvas: id, at: Date())
        stroke.lift()
        let deadline = Date().addingTimeInterval(PDFOverlayPageController.wholeStrokeEraseMaxWait + 2)
        while controller.wholeStrokeErase != nil, Date() < deadline { PencilStroke.turn(0.02) }
        XCTAssertGreaterThan(pageView.erasePatchCount, 0)
        canvas.undoManager?.undo()
        XCTAssertEqual(pageView.erasePatchCount, 0)

        controller.inkFlights.ended(canvas: id, cancelled: false)
        controller.inkFlights.remove(canvas: id)
        PencilStroke.turn(1)
        XCTAssertEqual(canvas.drawing.dataRepresentation(), before, "the page keeps the undone drawing")
        XCTAssertEqual(session.drawing(on: 0).dataRepresentation(), before)
    }

    /// EP216: a pen stroke PencilKit commits while an erase waits to land stays on the page and in the session, and
    /// the erased strokes do not come back.
    func testAStrokeCommittedWhileAnEraseWaitsToLandIsKept() throws {
        let tools = makeTools()
        let (session, _) = try makeA3Session()
        let controller = try host(session, tools: tools)
        let canvas = try XCTUnwrap(controller.canvases[0])
        let window = try XCTUnwrap(canvas.window)
        let space = canvas.pageSpace
        let ink = Self.fullPage(space.bounds.size)
        canvas.drawing = PKDrawing(strokes: ink)
        controller.canvasViewDrawingDidChange(canvas)
        PencilStroke.turn(1)
        tools.select(.eraser)
        PencilStroke.turn(0.3)
        let shown = space.convert(window.bounds, from: window).intersection(space.bounds).insetBy(dx: 60, dy: 80)
        var stroke = PencilStroke(window: window, view: canvas, recognizers: [controller.eraserTouch])
        stroke.down(at: space.convert(CGPoint(x: shown.minX, y: shown.midY), to: nil))
        for step in 0...10 {
            let point = CGPoint(x: shown.minX + shown.width * CGFloat(step) / 10, y: shown.midY)
            controller.eraserTouchEvent(.moved([LiveInkSample(location: space.convert(point, to: controller.pdfView))], predicted: []))
            PencilStroke.turn(1.0 / 60)
        }
        let kept = try XCTUnwrap(controller.wholeStrokeErase).strokes.map(InkStrokeID.init)
        XCTAssertLessThan(kept.count, ink.count)
        let id = ObjectIdentifier(canvas)
        controller.inkFlights.began(canvas: id, at: Date())
        stroke.lift()
        let deadline = Date().addingTimeInterval(PDFOverlayPageController.wholeStrokeEraseMaxWait + 2)
        while controller.wholeStrokeErase != nil, Date() < deadline { PencilStroke.turn(0.02) }

        let points = (0...6).map { k in
            PKStrokePoint(location: CGPoint(x: 5 + 3 * CGFloat(k), y: 5), timeOffset: Double(k) * 0.01,
                          size: CGSize(width: 2.4, height: 2.4), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }
        let written = PKStroke(ink: PKInk(.fountainPen, color: .black),
                               path: PKStrokePath(controlPoints: points, creationDate: Date(timeIntervalSince1970: 1_900_000_000)))
        canvas.drawing = PKDrawing(strokes: canvas.drawing.strokes + [written])
        controller.inkFlights.ended(canvas: id, cancelled: false)
        controller.inkFlights.remove(canvas: id)
        PencilStroke.turn(1)
        let expected = (kept + [InkStrokeID(written)]).sorted { $0.creationDate < $1.creationDate }
        let page = canvas.drawing.strokes.map(InkStrokeID.init).sorted { $0.creationDate < $1.creationDate }
        XCTAssertEqual(page, expected, "the page holds the new stroke and none of the erased ones")
        XCTAssertEqual(session.drawing(on: 0).strokes.map(InkStrokeID.init).sorted { $0.creationDate < $1.creationDate }, expected)
    }

    /// "Erase highlighter only" with the sized whole-stroke eraser: the highlight under the circle goes, the pen ink
    /// under it stays, and the canvas holds the whole page.
    func testHighlighterOnlyKeepsThePenInk() throws {
        let tools = makeTools()
        let session = try makeSession()
        let controller = try host(session, tools: tools)
        let canvas = try XCTUnwrap(controller.canvases[0])
        let window = try XCTUnwrap(canvas.window)
        let pen = Self.line(from: CGPoint(x: 150, y: 200), to: CGPoint(x: 450, y: 200), width: 2)
        var highlight = Self.line(from: CGPoint(x: 150, y: 210), to: CGPoint(x: 450, y: 210), width: 8)
        highlight.ink = PKInk(.marker, color: UIColor.yellow.withAlphaComponent(0.5))
        canvas.drawing = PKDrawing(strokes: [pen, highlight])
        controller.canvasViewDrawingDidChange(canvas)
        tools.setEraseHighlighterOnly(true)
        tools.select(.eraser)

        let space = canvas.pageSpace
        var stroke = PencilStroke(window: window, view: canvas, recognizers: [controller.eraserTouch], asksDelegates: true)
        stroke.down(at: space.convert(CGPoint(x: 300, y: 150), to: nil))
        stroke.move(to: space.convert(CGPoint(x: 300, y: 260), to: nil))
        stroke.lift()
        PencilStroke.turn(0.1)
        XCTAssertFalse(controller.highlighterErasePending, "no ink is set aside")
        let drawing = session.drawing(on: 0)
        XCTAssertEqual(drawing.strokes.map(\.ink.inkType), [.pen], "the highlight goes and the pen line stays")
        XCTAssertEqual(canvas.drawing.dataRepresentation(), drawing.dataRepresentation())
        XCTAssertEqual(canvas.undoManager?.undoActionName, "Erase")
    }

    /// With "Back to last tool on lift", the tool before the eraser comes back once the erase is done.
    func testLiftGoesBackToTheLastTool() throws {
        let tools = makeTools()
        let session = try makeSession()
        let controller = try host(session, tools: tools)
        let canvas = try XCTUnwrap(controller.canvases[0])
        canvas.drawing = PKDrawing(strokes: [Self.line(from: CGPoint(x: 300, y: 100), to: CGPoint(x: 300, y: 300), width: 1)])
        controller.canvasViewDrawingDidChange(canvas)
        tools.setEraserBackToLastTool(true)
        tools.select(.highlighter)
        tools.select(.eraser)
        var stroke = PencilStroke(window: try XCTUnwrap(canvas.window), view: canvas, recognizers: [controller.eraserTouch])
        stroke.down(at: canvas.pageSpace.convert(CGPoint(x: 280, y: 200), to: nil))
        stroke.move(to: canvas.pageSpace.convert(CGPoint(x: 320, y: 200), to: nil))
        stroke.lift()
        PencilStroke.turn(0.1)
        XCTAssertTrue(canvas.drawing.strokes.isEmpty)
        XCTAssertEqual(tools.current, .highlighter)
        XCTAssertTrue(canvas.drawingGestureRecognizer.isEnabled, "PencilKit takes the Pencil again")
        XCTAssertFalse(controller.wholeStrokeEraserClaim.isEnabled)
    }

    /// The partial eraser stays PencilKit's: its drawing recogniser has the Pencil and EmberPad's does not.
    func testPartialStaysWithPencilKit() throws {
        let tools = makeTools()
        let controller = try host(try makeSession(), tools: tools)
        let canvas = try XCTUnwrap(controller.canvases[0])
        tools.select(.eraser)
        XCTAssertFalse(canvas.drawingGestureRecognizer.isEnabled)
        XCTAssertTrue(controller.wholeStrokeEraserClaim.isEnabled)
        tools.setEraserMode(.partial)
        XCTAssertTrue(canvas.drawingGestureRecognizer.isEnabled)
        XCTAssertFalse(controller.wholeStrokeEraserClaim.isEnabled)
        XCTAssertEqual(try XCTUnwrap(canvas.tool as? PKEraserTool).eraserType, .fixedWidthBitmap)
        controller.setReadOnly(true)
        tools.setEraserMode(.wholeStroke)
        XCTAssertFalse(controller.wholeStrokeEraserClaim.isEnabled, "read-only: the Pencil scrolls")
    }

    // MARK: Helpers

    static func line(from start: CGPoint, to end: CGPoint, width: CGFloat) -> PKStroke {
        EraserPreviewTests.line(from: start, to: end, width: width)
    }

    private func makeTools() -> ToolState {
        suiteName = "EmberPadTests.WholeStrokeErase.\(UUID().uuidString)"
        return ToolState(defaults: UserDefaults(suiteName: suiteName)!)
    }

    private func makeSession() throws -> DocumentSession {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ep99-\(UUID().uuidString)", isDirectory: true)
        roots.append(root)
        return try StudentMirrorFixture.session(.student, pages: 1, root: root)
    }

    /// An A3 squared page as the Grid Notebook adds it, with no ink yet, and the store it saves to.
    private func makeA3Session() throws -> (DocumentSession, LibraryStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ep216-\(UUID().uuidString)", isDirectory: true)
        roots.append(root)
        let store = try LibraryStore(root: root)
        let data = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 595, height: 842)).pdfData { $0.beginPage() }
        let pdf = try XCTUnwrap(PDFDocument(data: data))
        let source = try SourcePath(classFolder: "Synthetic Subject", relativePath: "ep216.pdf")
        let record = try wait { try await store.importPDF(data: data, source: source, pageCount: 1) }
        let manifest = try wait { try await store.insertPage(.a3Squared, at: 0, documentID: record.id) }
        try WorksheetPages.apply(manifest, to: pdf)
        let session = DocumentSession(record: record, pdf: pdf, originalURL: root.appendingPathComponent("ep216.pdf"),
                                      pages: manifest, drawings: [:], store: store)
        return (session, store)
    }

    /// Short strokes, about as dense as handwriting, over the whole page: one every 16 by 14 points, in fountain pen
    /// ink, which the page's tiles draw, so a patch goes only once the page shows the ink it kept.
    static func fullPage(_ size: CGSize) -> [PKStroke] {
        var index = 0
        return stride(from: CGFloat(20), to: size.height - 20, by: 14).flatMap { y in
            stride(from: CGFloat(20), to: size.width - 20, by: 16).map { x -> PKStroke in
                index += 1
                let points = (0...12).map { k -> PKStrokePoint in
                    let t = CGFloat(k) / 12
                    return PKStrokePoint(location: CGPoint(x: x + 8 * t, y: y + 6 * t), timeOffset: Double(k) * 0.008,
                                         size: CGSize(width: 2.4, height: 2.4), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
                }
                return PKStroke(ink: PKInk(.fountainPen, color: .black),
                                path: PKStrokePath(controlPoints: points,
                                                   creationDate: Date(timeIntervalSince1970: 1_800_000_000 + Double(index))))
            }
        }
    }

    /// Back and forth across `rect`, `passes` times, from its top to its bottom.
    static func zigzag(in rect: CGRect, passes: Int, samplesPerPass: Int) -> [CGPoint] {
        (0..<passes).flatMap { pass -> [CGPoint] in
            let y = rect.minY + rect.height * CGFloat(pass) / CGFloat(max(passes - 1, 1))
            return (0...samplesPerPass).map { step in
                let t = CGFloat(step) / CGFloat(samplesPerPass)
                return CGPoint(x: pass % 2 == 0 ? rect.minX + rect.width * t : rect.maxX - rect.width * t, y: y)
            }
        }
    }

    /// Runs `work` on the main actor, turning the run loop until it is done.
    private func wait<T>(_ work: @escaping @MainActor () async throws -> T) throws -> T {
        var outcome: Result<T, Error>?
        Task { @MainActor in
            do { outcome = .success(try await work()) } catch { outcome = .failure(error) }
        }
        let deadline = Date().addingTimeInterval(10)
        while outcome == nil, Date() < deadline { PencilStroke.turn(0.02) }
        return try XCTUnwrap(outcome).get()
    }

    private func host(_ session: DocumentSession, tools: ToolState) throws -> PDFOverlayPageController {
        let model = StudentDisplayModel()
        if StudentSafeDocument(session.record) != nil { model.opened(session.record) }
        let controller = PDFOverlayPageController(session: session, student: model, tools: tools)
        let main = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication })
        let window = UIWindow(windowScene: main)
        window.frame = CGRect(x: 0, y: 0, width: 820, height: 1180)
        window.rootViewController = controller
        window.isHidden = false
        windows.append(window)
        let deadline = Date().addingTimeInterval(3)
        while controller.canvases[0]?.window == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertNotNil(controller.canvases[0]?.window, "The first page's canvas is laid out")
        return controller
    }
}
