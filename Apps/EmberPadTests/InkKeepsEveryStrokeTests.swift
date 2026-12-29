import XCTest
import PencilKit
@testable import EmberPad

/// EP94: ink the writer saw drawn is never lost. In class a bracket vanished a moment after it was written. EmberPad
/// changed the page's drawing just after each commit (the pen feel's swap, a straight line, a shape, a scribble's
/// erase, a lasso, the clear-ink restore), and PencilKit throws away a stroke it still holds, or one begun about a
/// frame after the change, when the drawing is set. The real-PencilKit tests here write with stand-in Pencil touches
/// as fast as a hand writes; before EP94 each of them lost strokes. The others drive the landing step by step.
@MainActor
final class InkKeepsEveryStrokeTests: XCTestCase {
    private var windows: [UIWindow] = []
    private var roots: [URL] = []
    private var suiteNames: [String] = []

    override func tearDown() async throws {
        windows.forEach { $0.isHidden = true }
        windows.removeAll()
        roots.forEach { try? FileManager.default.removeItem(at: $0) }
        roots.removeAll()
        suiteNames.forEach { UserDefaults(suiteName: $0)?.removePersistentDomain(forName: $0) }
        suiteNames.removeAll()
        try await super.tearDown()
    }

    // MARK: Real PencilKit, written fast

    /// The class's bracket: brackets written 5 to 20 ms apart on an empty page (before EP94, 2 to 22 of 24 stayed).
    func testFastBracketsAreAllKeptAsFountainPenInkOneUndoStepEach() throws {
        for gap in [0.005, 0.01, 0.02] {
            let page = try writingPage(baseStrokes: 0)
            page.write(count: 24, gaps: [gap])
            page.assertEveryStrokeKept(24, "brackets \(Int(gap * 1000)) ms apart")
        }
    }

    /// A long lesson: a page already holding 1500 strokes, then 120 more written in bursts and pauses.
    func testALongLessonOnABusyPageKeepsEveryStroke() throws {
        let page = try writingPage(baseStrokes: 1500)
        page.write(count: 120, gaps: [0.005, 0.01, 0.02, 0.05, 0.3])
        page.assertEveryStrokeKept(120, "120 strokes on a 1500-stroke page")
    }

    /// A slow run loop, as on a loaded CI runner: PencilKit then commits a burst late, groups its strokes' undo steps
    /// out of order, makes some steps only after their strokes have landed, and leaves a step that changes nothing
    /// for a stroke it threw away. Every undo step still takes exactly one stroke (EP98). Before EP98, at 2 ms on a
    /// busy page one step in about 120 took none, and at 6 ms whole bursts fell back to PencilKit's steps, which then
    /// took none, on a short page too (kept short, as the slowest case, so the CI shard stays well inside its limit).
    func testOnASlowRunLoopEachUndoStepStillTakesOneStroke() throws {
        for (stall, baseStrokes) in [(0.002, 1500), (0.006, 150)] {
            let page = try writingPage(baseStrokes: baseStrokes)
            page.slowingEachTurn(by: stall) {
                page.write(count: 120, gaps: [0.005, 0.01, 0.02, 0.05, 0.3])
                page.settle()
            }
            page.assertEveryStrokeKept(120, "120 strokes, each turn of the run loop \(Int(stall * 1000)) ms slower")
        }
    }

    /// EP217: the pen writes on the page's capture canvas, so a burst of strokes written before a pause changes the
    /// page canvas's drawing once, at the pause, and PencilKit redraws the whole page once for all of them (before,
    /// two or three times for each). Every stroke is still kept, visible, as its own undo step.
    func testABurstOfStrokesChangesThePageDrawingOnceAtThePause() throws {
        let page = try writingPage(baseStrokes: 150)
        let pageView = try XCTUnwrap(page.canvas.superview as? PageInkView)
        let before = pageView.pageDrawingChanges
        page.write(count: 5, gaps: [0.05])
        XCTAssertEqual(pageView.pageDrawingChanges, before, "nothing changes the page drawing while the pen writes")
        page.settle()
        XCTAssertEqual(pageView.pageDrawingChanges, before + 1, "the burst lands on the page in one change")
        XCTAssertEqual(pageView.capture?.drawing.strokes.count, 0, "an empty capture canvas takes the next stroke")
        page.assertEveryStrokeKept(5, "a burst of 5")
    }

    /// Writing that never pauses long enough for the pen's swaps: they still land once `InkLandingTiming.mostWaiting`
    /// wait, at the first safe frame, so the block that lands them stays short (each waiting stroke costs an undo of
    /// PencilKit's own step). Safe means PencilKit holds no stroke and the Pencil is up: on a loaded runner PencilKit
    /// commits a stroke only after the next has begun, so a gap of fixed length can miss every safe frame and the queue
    /// grows on (36 to 38 waited on CI). When the queue is full the next stroke waits for that frame instead (EP107).
    func testWritingThatNeverPausesLandsItsSwapsInBoundedBatches() throws {
        let page = try writingPage(baseStrokes: 150)
        var mostWaiting = 0
        for n in 0..<80 {
            page.write(count: 1, gaps: [0.1])
            mostWaiting = max(mostWaiting, page.controller.pendingInkEdits.count)
            guard page.controller.pendingInkEdits.count >= InkLandingTiming.mostWaiting else { continue }
            page.waitForASafeFrame()
            XCTAssertLessThan(page.controller.pendingInkEdits.count, InkLandingTiming.mostWaiting,
                              "the queue is bounded: a full queue lands at the first safe frame (stroke \(n + 1))")
        }
        XCTAssertGreaterThanOrEqual(mostWaiting, 24, "short bursts still wait for the pause")
        page.assertEveryStrokeKept(80, "80 strokes with no pause")
    }

    /// A stroke PencilKit throws away however it happens (here the drawing it is written on is set while it is being
    /// written: since EP217 the capture canvas's) is put back from the live pen's copy, in the pen's ink and as its
    /// own undo step, and never doubled.
    func testAStrokePencilKitThrowsAwayIsPutBackFromTheLivePen() throws {
        let page = try writingPage(baseStrokes: 0)
        page.write(count: 2, gaps: [0.05])
        page.settle()
        XCTAssertEqual(page.written, 2)
        page.stroke(3) { step in
            let input = page.canvas.pencilCanvas
            if step == 5 { input.drawing = PKDrawing(strokes: input.drawing.strokes) }
        }
        WritingPage.turn(1)
        XCTAssertEqual(page.canvas.drawing.strokes.count, 2, "PencilKit threw the stroke away")
        XCTAssertEqual(page.controller.livePen.strokes.filter(\.isLifted).count, 1, "the live pen still draws it")
        page.settle(timeout: 6)
        page.assertEveryStrokeKept(3, "a stroke PencilKit threw away")
    }

    /// A cancelled touch (palm rejection, a system gesture) commits nothing, and nothing is put back for it.
    func testACancelledTouchIsNotPutBack() throws {
        let page = try writingPage(baseStrokes: 0)
        page.write(count: 1, gaps: [0.05])
        page.stroke(2, cancelled: true)
        page.settle(timeout: 3)
        XCTAssertTrue(page.controller.recoveredInk.isEmpty)
        page.assertEveryStrokeKept(1, "after a cancelled touch")
    }

    // MARK: The landing, step by step

    /// On a busy page PencilKit makes the strokes it commits in one turn one undo step (measured on a 4000-stroke
    /// page: up to 6 strokes in one). Each still lands with the pen feel, as its own undo step.
    func testStrokesPencilKitUndoesAsOneStepEachLandWithThePenFeelAsTheirOwnStep() async throws {
        let (controller, session) = try await PenFeelTests.makeController()
        let canvas = try PenFeelTests.canvas(controller, session)
        let undo = UndoManager()
        undo.groupsByEvent = false
        controller.inkSelection.undoManagerOverride = undo
        var drawing = PKDrawing()
        undo.beginUndoGrouping()
        for n in 0..<3 {
            let before = drawing
            undo.registerUndo(withTarget: canvas) { canvas in MainActor.assumeIsolated { canvas.drawing = before } }
            drawing = PKDrawing(strokes: drawing.strokes + [Self.liveStroke(y: 100 + CGFloat(n) * 60, at: n)])
            canvas.drawing = drawing
            controller.canvasViewDrawingDidChange(canvas)
        }
        undo.endUndoGrouping()
        await InkSettle.settle()

        let strokes = canvas.drawing.strokes
        XCTAssertEqual(strokes.count, 3, "no stroke is lost")
        XCTAssertEqual(strokes.map(\.ink.inkType), Array(repeating: .fountainPen, count: 3), "each has the pen feel")
        XCTAssertEqual(strokes.map { $0.path.first?.location.y }, [100, 160, 220], "in the order written")
        XCTAssertEqual(session.drawing(on: 0).strokes.map(\.ink.inkType), Array(repeating: .fountainPen, count: 3))
        for left in [2, 1, 0] {
            XCTAssertEqual(undo.undoActionName, "Ink")
            undo.undo()
            XCTAssertEqual(canvas.drawing.strokes.count, left, "one undo takes one stroke")
        }
        XCTAssertFalse(undo.canUndo)
    }

    /// A step PencilKit left for a stroke it threw away changes nothing. Among the strokes landing, or just below
    /// them, it is dropped, so no tap of undo does nothing (EP98).
    func testAnUndoStepThatChangesNothingIsDroppedAsTheStrokesLand() async throws {
        for emptyAt in [0, 1] {
            let (controller, session) = try await PenFeelTests.makeController()
            let canvas = try PenFeelTests.canvas(controller, session)
            let undo = Self.pencilKitUndo(for: controller)
            let strokes = (0..<2).map { Self.liveStroke(y: 100 + CGFloat($0) * 60, at: $0) }
            for (n, stroke) in strokes.enumerated() {
                if n == emptyAt { Self.pencilKitStep(undo, on: canvas, removing: []) }
                Self.pencilKitStep(undo, on: canvas, removing: [stroke])
                Self.commit(stroke, on: canvas, controller)
            }
            await InkSettle.settle()
            Self.assertOneUndoStepPerStroke(canvas, undo, count: 2, "an empty step \(emptyAt == 0 ? "below" : "among") them")
        }
    }

    /// EP146: PencilKit leaves one such step for every stroke it throws away, and a landing dropped 8 at most. On a
    /// loaded Mac it threw away 13 strokes, then 50, in one stretch of writing: put back, they left 5 and 42 steps
    /// that changed nothing under their own (122 steps for 120 strokes on CI). All are dropped, with the strokes put
    /// back alone and with a committed stroke landing above them.
    func testEveryStepLeftForTheStrokesPencilKitThrewAwayIsDroppedAsTheyArePutBack() async throws {
        for committedToo in [false, true] {
            let (controller, session) = try await PenFeelTests.makeController()
            let canvas = try PenFeelTests.canvas(controller, session)
            controller.focus(canvas)
            let undo = Self.pencilKitUndo(for: controller)
            for n in 0..<12 {
                try Self.throwAway(n, on: canvas, controller)
                Self.pencilKitStep(undo, on: canvas, removing: [])
            }
            if committedToo {
                let stroke = Self.liveStroke(y: 100, at: 0)
                Self.pencilKitStep(undo, on: canvas, removing: [stroke])
                Self.commit(stroke, on: canvas, controller)
            }
            await InkSettle.settle()
            let count = committedToo ? 13 : 12
            let label = "12 strokes thrown away\(committedToo ? ", then one committed" : "")"
            XCTAssertEqual(canvas.drawing.strokes.count, count, "\(label): every stroke is on the page")
            XCTAssertEqual(session.drawing(on: 0).strokes.count, count, "\(label): and saved")
            XCTAssertEqual(controller.emptyInkStepsOwed, 0, "\(label): PencilKit's step for each was met")
            XCTAssertFalse(undo.canRedo, "\(label): the dropped steps leave no redo behind")
            Self.assertOneUndoStepPerStroke(canvas, undo, count: count, label)
        }
    }

    /// EP146: strokes PencilKit throws away between two it commits leave their steps between those two strokes'
    /// steps. The landing passes over every one of them. It gave up after as many as there were strokes landing and
    /// four more, and then landed nothing: the strokes thrown away never went back on the page.
    func testStepsLeftForStrokesThrownAwayBetweenTwoCommittedStrokesAreDropped() async throws {
        let (controller, session) = try await PenFeelTests.makeController()
        let canvas = try PenFeelTests.canvas(controller, session)
        controller.focus(canvas)
        let undo = Self.pencilKitUndo(for: controller)
        let strokes = (0..<2).map { Self.liveStroke(y: 100 + CGFloat($0) * 60, at: $0) }
        Self.pencilKitStep(undo, on: canvas, removing: [strokes[0]])
        Self.commit(strokes[0], on: canvas, controller)
        for n in 0..<9 {
            try Self.throwAway(n, on: canvas, controller)
            Self.pencilKitStep(undo, on: canvas, removing: [])
        }
        Self.pencilKitStep(undo, on: canvas, removing: [strokes[1]])
        Self.commit(strokes[1], on: canvas, controller)
        await InkSettle.settle()
        XCTAssertEqual(canvas.drawing.strokes.count, 11, "every stroke is on the page")
        XCTAssertEqual(canvas.drawing.strokes.map(\.ink.inkType), Array(repeating: .fountainPen, count: 11))
        XCTAssertEqual(session.drawing(on: 0).strokes.count, 11, "and saved")
        XCTAssertEqual(controller.emptyInkStepsOwed, 0, "PencilKit's step for each stroke it threw away was met")
        Self.assertOneUndoStepPerStroke(canvas, undo, count: 11, "9 strokes thrown away between two committed")
    }

    /// EP146: PencilKit can make its step for a stroke it threw away only after the stroke has been put back. It is
    /// dropped as the page goes idle. No watch was kept for it unless a stroke that landed was owed a step too, so it
    /// stayed on top and the newest tap of undo did nothing (25 steps for 24 brackets on CI).
    func testAStepPencilKitMakesLateForAStrokeItThrewAwayIsDropped() async throws {
        for committedToo in [false, true] {
            let (controller, session) = try await PenFeelTests.makeController()
            let canvas = try PenFeelTests.canvas(controller, session)
            controller.focus(canvas)
            let undo = Self.pencilKitUndo(for: controller)
            if committedToo {
                let stroke = Self.liveStroke(y: 100, at: 0)
                Self.pencilKitStep(undo, on: canvas, removing: [stroke])
                Self.commit(stroke, on: canvas, controller)
            }
            try Self.throwAway(0, on: canvas, controller)
            await InkSettle.settle()
            let count = committedToo ? 2 : 1
            let label = "a late step for a stroke thrown away\(committedToo ? " after one committed" : "")"
            XCTAssertEqual(canvas.drawing.strokes.count, count, "\(label): the stroke is back on the page")
            XCTAssertEqual(controller.emptyInkStepsOwed, 1, "\(label): PencilKit has not made its step yet")
            Self.pencilKitStep(undo, on: canvas, removing: [])
            await InkSettle.settle()
            XCTAssertEqual(controller.emptyInkStepsOwed, 0, "\(label): the step was met")
            XCTAssertFalse(undo.canRedo, "\(label): the dropped step leaves no redo behind")
            XCTAssertEqual(session.drawing(on: 0).strokes.count, count, "\(label): every stroke is saved")
            Self.assertOneUndoStepPerStroke(canvas, undo, count: count, label)
        }
    }

    /// EP168: with its run loop starved PencilKit makes those steps only once it is free again, which can be well after
    /// the watch's wait (`lateInkStepWait`): on a loaded CI runner, with each turn 6 ms slower, up to 12 came after
    /// it, stayed on top, and that many taps of undo in a row did nothing (132 steps for 120 strokes). The watch goes
    /// on past its wait while any is owed and the page is as the landing left it, and drops each as it comes.
    func testStepsPencilKitMakesLongAfterTheLandingForStrokesItThrewAwayAreDropped() async throws {
        let (controller, session) = try await PenFeelTests.makeController()
        let canvas = try PenFeelTests.canvas(controller, session)
        controller.focus(canvas)
        let undo = Self.pencilKitUndo(for: controller)
        let stroke = Self.liveStroke(y: 100, at: 0)
        Self.pencilKitStep(undo, on: canvas, removing: [stroke])
        Self.commit(stroke, on: canvas, controller)
        for n in 0..<2 { try Self.throwAway(n, on: canvas, controller) }
        await InkSettle.settle()
        XCTAssertEqual(canvas.drawing.strokes.count, 3, "the strokes are back on the page")
        XCTAssertEqual(controller.emptyInkStepsOwed, 2, "PencilKit has not made its steps yet")
        try await Self.waitPastTheLateStepWait()
        for _ in 0..<2 { Self.pencilKitStep(undo, on: canvas, removing: []) }
        await InkSettle.settle()
        XCTAssertEqual(controller.emptyInkStepsOwed, 0, "both steps were met")
        XCTAssertFalse(undo.canRedo, "the dropped steps leave no redo behind")
        XCTAssertEqual(session.drawing(on: 0).strokes.count, 3, "every stroke is saved")
        Self.assertOneUndoStepPerStroke(canvas, undo, count: 3, "steps made after the watch's wait")
    }

    /// EP180: on a starved run loop PencilKit can make the empty steps for strokes a landing put back only after the
    /// next landing, which no longer counts them (EP146), and past the watch's wait: two stayed on top and two taps of
    /// undo did nothing (122 steps for 120 strokes on CI, each turn 2 ms slower on a 1500-stroke page). The watch goes
    /// on for them too, and drops each as it comes.
    func testStepsPencilKitMakesForStrokesPutBackAfterTheNextLandingAreDropped() async throws {
        let (controller, session) = try await PenFeelTests.makeController()
        let canvas = try PenFeelTests.canvas(controller, session)
        controller.focus(canvas)
        let undo = Self.pencilKitUndo(for: controller)
        let first = Self.liveStroke(y: 100, at: 0)
        Self.pencilKitStep(undo, on: canvas, removing: [first])
        Self.commit(first, on: canvas, controller)
        for n in 0..<2 { try Self.throwAway(n, on: canvas, controller) }
        await InkSettle.settle()
        XCTAssertEqual(controller.emptyInkStepsOwed, 2, "PencilKit has not made its steps yet")
        let next = Self.liveStroke(y: 160, at: 1)
        Self.pencilKitStep(undo, on: canvas, removing: [next])
        Self.commit(next, on: canvas, controller)
        await InkSettle.settle()
        XCTAssertEqual(controller.emptyInkStepsOwed, 0, "the next landing no longer counts them")
        try await Self.waitPastTheLateStepWait()
        for _ in 0..<2 { Self.pencilKitStep(undo, on: canvas, removing: []) }
        await InkSettle.settle()
        XCTAssertFalse(undo.canRedo, "the dropped steps leave no redo behind")
        XCTAssertEqual(session.drawing(on: 0).strokes.count, 4, "every stroke is saved")
        Self.assertOneUndoStepPerStroke(canvas, undo, count: 4, "steps made after the next landing")
    }

    /// EP168: past its wait the watch never tries (undoes and redoes) a step for new ink, nor takes one that is not
    /// ink: a highlight written on the page ends it, and so does a step that changes no page, as a search field's
    /// typing does, sharing the window's undo stack.
    func testPastItsWaitTheWatchLeavesNewInkAndOtherStepsAlone() async throws {
        for highlight in [true, false] {
            let (controller, session) = try await PenFeelTests.makeController()
            let canvas = try PenFeelTests.canvas(controller, session)
            controller.focus(canvas)
            let undo = Self.pencilKitUndo(for: controller)
            let stroke = Self.liveStroke(y: 100, at: 0)
            Self.pencilKitStep(undo, on: canvas, removing: [stroke])
            Self.commit(stroke, on: canvas, controller)
            try Self.throwAway(0, on: canvas, controller)
            await InkSettle.settle()
            XCTAssertEqual(controller.emptyInkStepsOwed, 1, "PencilKit owes a step")
            try await Self.waitPastTheLateStepWait()
            let undone = UndoCount()
            let observer = NotificationCenter.default.addObserver(forName: .NSUndoManagerWillUndoChange, object: undo,
                                                                  queue: nil) { _ in undone.count += 1 }
            defer { NotificationCenter.default.removeObserver(observer) }
            let label = highlight ? "a highlight" : "typing"
            let token = NSObject()
            undo.beginUndoGrouping()
            if highlight {
                let line = PKStroke(ink: PKInk(.marker, color: .yellow), path: stroke.path)
                undo.registerUndo(withTarget: canvas) { canvas in
                    MainActor.assumeIsolated { canvas.drawing = PKDrawing(strokes: canvas.drawing.strokes.dropLast()) }
                }
                undo.setActionName("Added strokes")
                Self.commit(line, on: canvas, controller)
            } else {
                undo.registerUndo(withTarget: token) { _ in }
                undo.setActionName("Typing")
            }
            undo.endUndoGrouping()
            await InkSettle.settle()
            await InkSettle.turn()
            XCTAssertEqual(undone.count, 0, "\(label): no step is tried")
            XCTAssertEqual(undo.undoActionName, highlight ? "Added strokes" : "Typing", "\(label): its step is kept")
            XCTAssertEqual(canvas.drawing.strokes.count, highlight ? 3 : 2, "\(label): the page is as written")
            undo.removeAllActions(withTarget: token)
        }
    }

    /// Waits until the idle watch's own wait for PencilKit's late steps has passed (EP168).
    private static func waitPastTheLateStepWait() async throws {
        try await Task.sleep(nanoseconds: UInt64((PDFOverlayPageController.lateInkStepWait + 0.3) * 1_000_000_000))
    }

    /// EP146: a step PencilKit never makes is not waited for past the next landing, which drops only what is there.
    func testAStepPencilKitNeverMakesIsNotExpectedPastTheNextLanding() async throws {
        let (controller, session) = try await PenFeelTests.makeController()
        let canvas = try PenFeelTests.canvas(controller, session)
        controller.focus(canvas)
        let undo = Self.pencilKitUndo(for: controller)
        try Self.throwAway(0, on: canvas, controller)
        await InkSettle.settle()
        XCTAssertEqual(controller.emptyInkStepsOwed, 1, "PencilKit has not made its step yet")
        let stroke = Self.liveStroke(y: 100, at: 0)
        Self.pencilKitStep(undo, on: canvas, removing: [stroke])
        Self.commit(stroke, on: canvas, controller)
        await InkSettle.settle()
        XCTAssertEqual(controller.emptyInkStepsOwed, 0, "the next landing ends the wait")
        XCTAssertEqual(session.drawing(on: 0).strokes.count, 2, "every stroke is saved")
        Self.assertOneUndoStepPerStroke(canvas, undo, count: 2, "a step never made")
    }

    /// On a slow run loop PencilKit can group a burst's strokes out of order: its newest step takes strokes from
    /// either side of one an older step takes. Every stroke still lands with the pen feel, as its own step (EP98).
    func testStrokesPencilKitGroupsOutOfOrderEachLandAsTheirOwnStep() async throws {
        let (controller, session) = try await PenFeelTests.makeController()
        let canvas = try PenFeelTests.canvas(controller, session)
        let undo = Self.pencilKitUndo(for: controller)
        let strokes = (0..<3).map { Self.liveStroke(y: 100 + CGFloat($0) * 60, at: $0) }
        strokes.forEach { Self.commit($0, on: canvas, controller) }
        Self.pencilKitStep(undo, on: canvas, removing: [strokes[1]])
        Self.pencilKitStep(undo, on: canvas, removing: [strokes[0], strokes[2]])
        await InkSettle.settle()
        XCTAssertEqual(canvas.drawing.strokes.map(\.ink.inkType), Array(repeating: .fountainPen, count: 3))
        Self.assertOneUndoStepPerStroke(canvas, undo, count: 3, "grouped out of order")
    }

    /// On a slow run loop PencilKit can make a stroke's undo step only after the stroke has landed. The stroke lands
    /// with a step of its own, and PencilKit's late step, which then changes nothing, is dropped (EP98).
    func testAStrokeWhoseStepPencilKitMakesLateLandsWithItsOwnStep() async throws {
        let (controller, session) = try await PenFeelTests.makeController()
        let canvas = try PenFeelTests.canvas(controller, session)
        let undo = Self.pencilKitUndo(for: controller)
        let strokes = (0..<2).map { Self.liveStroke(y: 100 + CGFloat($0) * 60, at: $0) }
        Self.pencilKitStep(undo, on: canvas, removing: [strokes[0]])
        strokes.forEach { Self.commit($0, on: canvas, controller) }
        await InkSettle.settle()
        XCTAssertEqual(canvas.drawing.strokes.map(\.ink.inkType), [.fountainPen, .fountainPen])
        Self.pencilKitStep(undo, on: canvas, removing: [])
        await InkSettle.settle()
        XCTAssertFalse(undo.canRedo, "the dropped step leaves no redo behind")
        Self.assertOneUndoStepPerStroke(canvas, undo, count: 2, "a step made late")
    }

    /// On a slow device PencilKit can make a stroke's undo step only after the stroke has landed with its own, and
    /// that late step takes the stroke back. It is dropped, as the page goes idle or as the next strokes land, so
    /// every tap of undo still takes one stroke (EP98).
    func testALateStepThatTakesBackALandedStrokeIsDropped() async throws {
        for nextStrokeFirst in [false, true] {
            let (controller, session) = try await PenFeelTests.makeController()
            let canvas = try PenFeelTests.canvas(controller, session)
            let undo = Self.pencilKitUndo(for: controller)
            let strokes = (0..<3).map { Self.liveStroke(y: 100 + CGFloat($0) * 60, at: $0) }
            Self.pencilKitStep(undo, on: canvas, removing: [strokes[0]])
            strokes[..<2].forEach { Self.commit($0, on: canvas, controller) }
            await InkSettle.settle()
            Self.pencilKitStep(undo, on: canvas, removing: [canvas.drawing.strokes[1]])
            if nextStrokeFirst {
                Self.pencilKitStep(undo, on: canvas, removing: [strokes[2]])
                Self.commit(strokes[2], on: canvas, controller)
            }
            await InkSettle.settle()
            let label = nextStrokeFirst ? "dropped as the next stroke lands" : "dropped as the page goes idle"
            let count = nextStrokeFirst ? 3 : 2
            XCTAssertEqual(canvas.drawing.strokes.map(\.ink.inkType), Array(repeating: .fountainPen, count: count), label)
            XCTAssertEqual(session.drawing(on: 0).strokes.count, count, "\(label): every stroke is saved")
            XCTAssertFalse(undo.canRedo, "\(label): the dropped step leaves no redo behind")
            Self.assertOneUndoStepPerStroke(canvas, undo, count: count, label)
        }
    }

    /// While the writing never pauses, landings come about 4 s apart (over twice that on the CI runner), longer than
    /// the idle watch for PencilKit's late steps. A late step that arrives while the next strokes wait is met only by
    /// the next landing, which still drops it (EP107). Before, it was forgotten by then and kept as a step that took
    /// the landed stroke back, which the landing then left changing nothing: a tap of undo that did nothing (122 steps
    /// for 120 strokes on CI).
    func testALateStepMetOnlyByALandingLongAfterIsDropped() async throws {
        let (controller, session) = try await PenFeelTests.makeController()
        let canvas = try PenFeelTests.canvas(controller, session)
        let undo = Self.pencilKitUndo(for: controller)
        let strokes = (0..<4).map { Self.liveStroke(y: 100 + CGFloat($0) * 60, at: $0) }
        Self.pencilKitStep(undo, on: canvas, removing: [strokes[0]])
        strokes[..<2].forEach { Self.commit($0, on: canvas, controller) }
        await InkSettle.settle()
        // The writing goes on: the Pencil keeps lifting, so nothing lands until it pauses. PencilKit's late step for
        // the landed stroke arrives as the next stroke commits.
        controller.inkTiming.lastLift = CACurrentMediaTime() + 60
        Self.pencilKitStep(undo, on: canvas, removing: [canvas.drawing.strokes[1]])
        Self.pencilKitStep(undo, on: canvas, removing: [strokes[2]])
        Self.commit(strokes[2], on: canvas, controller)
        try await Task.sleep(nanoseconds: UInt64((PDFOverlayPageController.lateInkStepWait + 0.3) * 1_000_000_000))
        Self.pencilKitStep(undo, on: canvas, removing: [strokes[3]])
        Self.commit(strokes[3], on: canvas, controller)
        XCTAssertTrue(controller.hasPendingInk, "the next strokes are still waiting")
        // The writing pauses.
        controller.inkTiming.lastLift = nil
        controller.scheduleInkLanding()
        await InkSettle.settle()
        XCTAssertEqual(canvas.drawing.strokes.map(\.ink.inkType), Array(repeating: .fountainPen, count: 4))
        XCTAssertEqual(session.drawing(on: 0).strokes.count, 4, "every stroke is saved")
        XCTAssertFalse(undo.canRedo, "the dropped step leaves no redo behind")
        Self.assertOneUndoStepPerStroke(canvas, undo, count: 4, "a late step met by a landing long after")
    }

    /// On a slow run loop PencilKit can make its late step for strokes that landed with steps of their own in the
    /// next stroke's commit: one step takes both. The landed strokes keep their own steps and stay on the page, and
    /// the next stroke lands with its own (EP107). Before, the landing gave the landed strokes a second step, and their
    /// first then took nothing: two taps of undo in a row did nothing (122 steps for 120 strokes on CI).
    func testALateStepMadeInTheNextStrokesCommitTakesOnlyThatStroke() async throws {
        for landed in [1, 2] {
            let (controller, session) = try await PenFeelTests.makeController()
            let canvas = try PenFeelTests.canvas(controller, session)
            let undo = Self.pencilKitUndo(for: controller)
            let strokes = (0..<landed + 2).map { Self.liveStroke(y: 100 + CGFloat($0) * 60, at: $0) }
            Self.pencilKitStep(undo, on: canvas, removing: [strokes[0]])
            strokes[...landed].forEach { Self.commit($0, on: canvas, controller) }
            await InkSettle.settle()
            // The writing goes on, and PencilKit's step for the landed strokes comes with the next stroke's commit.
            controller.inkTiming.lastLift = CACurrentMediaTime() + 60
            let next = strokes[landed + 1]
            Self.pencilKitStep(undo, on: canvas, removing: Array(canvas.drawing.strokes[1...landed]) + [next])
            Self.commit(next, on: canvas, controller)
            controller.inkTiming.lastLift = nil
            controller.scheduleInkLanding()
            await InkSettle.settle()
            let label = "a late step for \(landed) landed in the next stroke's commit"
            XCTAssertEqual(canvas.drawing.strokes.map(\.ink.inkType), Array(repeating: .fountainPen, count: landed + 2),
                           label)
            XCTAssertEqual(session.drawing(on: 0).strokes.count, landed + 2, "\(label): every stroke is saved")
            Self.assertOneUndoStepPerStroke(canvas, undo, count: landed + 2, label)
        }
    }

    /// A held line lands with a step of its own, named for it; when it lands before PencilKit has made its step, the
    /// next landing keeps that step, as it does an "Ink" step, however soon or long after: it takes the line back,
    /// as PencilKit's late step for it would, but is never taken for one (EP107).
    func testAHeldLinesOwnStepIsNeverTakenForPencilKitsLateOne() async throws {
        for waitsOutTheWatch in [false, true] {
            let (controller, session) = try await PenFeelTests.makeController()
            let canvas = try PenFeelTests.canvas(controller, session)
            let hold = try XCTUnwrap(PDFOverlayPageController.holdRecognizer(on: canvas))
            let undo = Self.pencilKitUndo(for: controller)
            let strokes = (0..<3).map { Self.liveStroke(y: 100 + CGFloat($0) * 60, at: $0) }
            Self.pencilKitStep(undo, on: canvas, removing: [strokes[0]])
            Self.commit(strokes[0], on: canvas, controller)
            hold.pencilStroke = true
            hold.heldAtEnd = true
            hold.lineLikeAtHold = true
            Self.commit(strokes[1], on: canvas, controller)
            await InkSettle.settle()
            let label = waitsOutTheWatch ? "the next landing long after" : "the next landing soon after"
            XCTAssertEqual(undo.undoActionName, PendingInkEdit.straightLineActionName, "\(label): the line has its own step")
            controller.inkTiming.lastLift = CACurrentMediaTime() + 60
            if waitsOutTheWatch {
                try await Task.sleep(nanoseconds: UInt64((PDFOverlayPageController.lateInkStepWait + 0.3) * 1_000_000_000))
            }
            Self.pencilKitStep(undo, on: canvas, removing: [strokes[2]])
            Self.commit(strokes[2], on: canvas, controller)
            controller.inkTiming.lastLift = nil
            controller.scheduleInkLanding()
            await InkSettle.settle()
            XCTAssertEqual(session.drawing(on: 0).strokes.count, 3, "\(label): every stroke is saved")
            for (left, name) in zip([2, 1, 0], [PendingInkEdit.inkActionName, PendingInkEdit.straightLineActionName,
                                                PendingInkEdit.inkActionName]) {
                XCTAssertEqual(undo.undoActionName, name, label)
                undo.undo()
                XCTAssertEqual(canvas.drawing.strokes.count, left, "\(label): one undo takes one stroke")
            }
            XCTAssertFalse(undo.canUndo, "\(label): no step is left over")
        }
    }

    /// EP113: a landing never tries EmberPad's own step just below it. Tried, a step is undone and redone, and
    /// PencilKit draws the page as it was in between: a straight highlight below a landing went for a frame and came
    /// back (just before an eraser took it, it was erased ink coming back).
    func testALandingNeverUndoesEmberPadsOwnStepBelowIt() async throws {
        let (controller, session) = try await PenFeelTests.makeController()
        let canvas = try PenFeelTests.canvas(controller, session)
        let hold = try XCTUnwrap(PDFOverlayPageController.holdRecognizer(on: canvas))
        let undo = Self.pencilKitUndo(for: controller)
        let strokes = (0..<2).map { Self.liveStroke(y: 100 + CGFloat($0) * 60, at: $0) }
        Self.pencilKitStep(undo, on: canvas, removing: [strokes[0]])
        hold.pencilStroke = true
        hold.heldAtEnd = true
        hold.lineLikeAtHold = true
        Self.commit(strokes[0], on: canvas, controller)
        await InkSettle.settle()
        XCTAssertEqual(undo.undoActionName, PendingInkEdit.straightLineActionName, "the line has its own step")
        let redone = UndoCount()
        let observer = NotificationCenter.default.addObserver(forName: .NSUndoManagerDidRedoChange, object: undo,
                                                              queue: nil) { _ in redone.count += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        Self.pencilKitStep(undo, on: canvas, removing: [strokes[1]])
        Self.commit(strokes[1], on: canvas, controller)
        controller.inkTiming.lastLift = nil
        controller.scheduleInkLanding()
        await InkSettle.settle()
        XCTAssertEqual(redone.count, 0, "the line's step was never undone and put back")
        XCTAssertEqual(session.drawing(on: 0).strokes.count, 2, "every stroke is saved")
        for (left, name) in zip([1, 0], [PendingInkEdit.inkActionName, PendingInkEdit.straightLineActionName]) {
            XCTAssertEqual(undo.undoActionName, name)
            undo.undo()
            XCTAssertEqual(canvas.drawing.strokes.count, left, "one undo takes one stroke")
        }
        XCTAssertFalse(undo.canUndo, "no step is left over")
    }

    private final class UndoCount: @unchecked Sendable { var count = 0 }

    /// On a slow device PencilKit can take a stroke it has committed back off the page as it commits the next one,
    /// outside undo, in a change of its own or in that commit's. The stroke goes back on the page with the pen feel,
    /// as its own undo step, and the strokes after it land too (EP98). Before, none landed (all stayed in PencilKit's
    /// ink, their undo steps taking nothing) and the stroke taken back was lost: the class's bracket on the CI runner.
    func testAStrokePencilKitTakesBackGoesBackOnThePage() async throws {
        for inTheNextCommit in [false, true] {
            let (controller, session) = try await PenFeelTests.makeController()
            let canvas = try PenFeelTests.canvas(controller, session)
            let undo = Self.pencilKitUndo(for: controller)
            let strokes = (0..<3).map { Self.liveStroke(y: 100 + CGFloat($0) * 60, at: $0) }
            Self.pencilKitStep(undo, on: canvas, removing: [strokes[0]])
            Self.commit(strokes[0], on: canvas, controller)
            if !inTheNextCommit {
                canvas.drawing = PKDrawing()
                controller.canvasViewDrawingDidChange(canvas)
            }
            Self.pencilKitStep(undo, on: canvas, removing: [strokes[1]])
            canvas.drawing = PKDrawing(strokes: [strokes[1]])
            controller.canvasViewDrawingDidChange(canvas)
            Self.pencilKitStep(undo, on: canvas, removing: [strokes[2]])
            Self.commit(strokes[2], on: canvas, controller)
            await InkSettle.settle()

            let label = inTheNextCommit ? "taken back in the next commit" : "taken back on its own"
            XCTAssertEqual(Set(canvas.drawing.strokes.map(\.path.creationDate)), Set(strokes.map(\.path.creationDate)),
                           "\(label): every stroke is on the page")
            XCTAssertEqual(canvas.drawing.strokes.map(\.ink.inkType), Array(repeating: .fountainPen, count: 3), label)
            XCTAssertEqual(session.drawing(on: 0).strokes.count, 3, "\(label): and saved")
            Self.assertOneUndoStepPerStroke(canvas, undo, count: 3, label)
        }
    }

    /// The undo manager is the window's, shared by every page: a step for another page is never taken as one that
    /// changes nothing, so its ink stays and its step with it.
    func testAStepForAnotherPageIsNeverDropped() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ep98-\(UUID().uuidString)", isDirectory: true)
        roots.append(root)
        let session = try StudentMirrorFixture.session(.student, pages: 2, root: root)
        let suiteName = "EmberPadTests.EP98.\(UUID().uuidString)"
        suiteNames.append(suiteName)
        let controller = PDFOverlayPageController(session: session, student: StudentDisplayModel(),
                                                  tools: ToolState(defaults: UserDefaults(suiteName: suiteName)!))
        controller.loadViewIfNeeded()
        let canvas = try PenFeelTests.canvas(controller, session)
        let undo = Self.pencilKitUndo(for: controller)
        let other = Self.liveStroke(y: 300, at: 9)
        session.update(PKDrawing(strokes: [PenFeel.visible(other)]), page: 1)
        undo.beginUndoGrouping()
        controller.registerInkAppend(on: undo, page: 1, strokes: [PenFeel.visible(other)])
        undo.setActionName("Paste")
        undo.endUndoGrouping()
        let stroke = Self.liveStroke(y: 100, at: 0)
        Self.pencilKitStep(undo, on: canvas, removing: [stroke])
        Self.commit(stroke, on: canvas, controller)
        await InkSettle.settle()
        XCTAssertEqual(session.drawing(on: 1).strokes.count, 1, "the other page keeps its ink")
        undo.undo()
        XCTAssertEqual(canvas.drawing.strokes.count, 0)
        XCTAssertEqual(undo.undoActionName, "Paste", "and its step")
        undo.undo()
        XCTAssertEqual(session.drawing(on: 1).strokes.count, 0)
    }

    /// PencilKit can commit a stroke before ones begun earlier (measured on a 4000-stroke page). A late commit is
    /// matched to its own flight; it never closes the flight of a stroke still being written, so nothing lands
    /// while PencilKit still holds that stroke.
    func testALateCommitNeverClosesTheFlightOfAStrokeStillBeingWritten() async throws {
        let (controller, session) = try await PenFeelTests.makeController()
        let canvas = try PenFeelTests.canvas(controller, session)
        controller.tools.select(.pen)
        var began: [Date] = []
        for _ in 0..<3 {
            // Strokes begin well apart, as at normal speed.
            if !began.isEmpty { try await Task.sleep(nanoseconds: 50_000_000) }
            controller.canvasViewDidBeginUsingTool(canvas)
            began.append(try XCTUnwrap(controller.inkFlights.flights.last?.began))
            if began.count < 3 { controller.canvasViewDidEndUsingTool(canvas) }
        }
        let first = Self.liveStroke(y: 100, at: 0, created: began[0])
        let second = Self.liveStroke(y: 160, at: 1, created: began[1])
        canvas.drawing = PKDrawing(strokes: [second])
        controller.canvasViewDrawingDidChange(canvas)
        XCTAssertEqual(controller.inkFlights.flights.map(\.overtaken), [true, false])
        canvas.drawing = PKDrawing(strokes: [second, first])
        controller.canvasViewDrawingDidChange(canvas)
        XCTAssertEqual(controller.inkFlights.flights.map(\.began), [began[2]], "the third stroke is still in flight")
        XCTAssertFalse(controller.inkEditsMayLand, "nothing lands while PencilKit holds a stroke")
        controller.inkFlights.remove(canvas: ObjectIdentifier(canvas))
        await InkSettle.settle()
        XCTAssertEqual(canvas.drawing.strokes.count, 2)
        XCTAssertTrue(controller.recoveredInk.isEmpty, "nothing was taken as thrown away")
    }

    // MARK: Strokes begun a few milliseconds apart (EP252)

    /// The slow trial, kept: on a page where every turn took 250 ms longer, the touches of fast writing waited and
    /// then came together, so strokes began 3 to 20 ms apart, and PencilKit never committed the first of them. These
    /// are the pen-down times of two such runs and what PencilKit did in each. Every stroke stays, once. Before EP252
    /// the first run lost stroke 15 (stroke 16's commit closed its flight) and the second strokes 6, 7 and 8 (each
    /// was taken for stroke 9, there on the page). The same strokes at normal speed are the repeat beside it.
    func testStrokesASlowPageBeganTogetherAreAllKeptAsAtNormalSpeed() async throws {
        let givenUpAfterTheCommits: [Double] = [0, 5.6, 10.6, 25, 30.2, 35.3, 293.9, 299.2, 558.5, 563.4, 822.3, 827.5,
                                                1086.3, 1091.9, 1101.1, 1360.5, 1365.6, 1636, 1642.5, 1899.6, 1905.3,
                                                2167.1, 2172.2, 2684.8]
        let givenUpBeforeThem: [Double] = [0, 514.9, 520.5, 525.8, 531.1, 539, 1047.6, 1053.1, 1058.3, 1063.6, 1330.3,
                                           1335.7, 1596.6, 1602.1, 1861.7, 1867.5, 1873.2, 2133.3, 2139.2, 2400.2, 2406,
                                           2667.9, 2673.7, 2935]
        for (times, neverCommitted, giveUpFirst) in [(givenUpAfterTheCommits, 16, false), (givenUpBeforeThem, 9, true)] {
            for slow in [true, false] {
                let (controller, session) = try await PenFeelTests.makeController()
                let canvas = try PenFeelTests.canvas(controller, session)
                controller.focus(canvas)
                var committed: [PKStroke] = []
                for (n, time) in times.enumerated() {
                    let stroke = try Self.write(n, at: Self.trialStart + time / 1000, on: canvas, controller)
                    if slow { committed.append(stroke) } else { Self.commit(stroke, on: canvas, controller) }
                }
                if giveUpFirst { Self.giveUp(controller) }
                for stroke in committed.dropFirst(neverCommitted) { Self.commit(stroke, on: canvas, controller) }
                Self.giveUp(controller)
                await InkSettle.settle()
                Self.assertEachOnce(0..<times.count, on: canvas, session,
                                    "\(neverCommitted) never committed, \(slow ? "slow page" : "normal speed")")
            }
        }
    }

    /// A stroke PencilKit never commits, begun 5 ms before or after one it does, is put back, once.
    func testAStrokeThrownAwayBesideAKeptOneIsPutBackOnce() async throws {
        for (gap, giveUpFirst) in [(0.005, true), (-0.005, true), (0.005, false), (-0.005, false)] {
            let (controller, session) = try await PenFeelTests.makeController()
            let canvas = try PenFeelTests.canvas(controller, session)
            controller.focus(canvas)
            let first = try Self.write(0, at: Self.trialStart, on: canvas, controller)
            let second = try Self.write(1, at: Self.trialStart + abs(gap), on: canvas, controller)
            if giveUpFirst { Self.giveUp(controller) }
            Self.commit(gap > 0 ? second : first, on: canvas, controller)
            Self.giveUp(controller)
            await InkSettle.settle()
            Self.assertEachOnce(0..<2, on: canvas, session, "the kept one begun \(gap) s after, given up first \(giveUpFirst)")
        }
    }

    /// A burst PencilKit commits all of, 5 ms apart, in whatever order and however late, or in one change: nothing is
    /// put back and nothing doubled.
    func testABurstPencilKitCommitsInAnyOrderIsNeverDoubled() async throws {
        let orders = [Array(0..<8), Array((0..<8).reversed()), [3, 0, 7, 5, 1, 6, 2, 4]]
        for order in orders {
            for (giveUpFirst, together) in [(false, false), (true, false), (false, true), (true, true)] {
                let (controller, session) = try await PenFeelTests.makeController()
                let canvas = try PenFeelTests.canvas(controller, session)
                controller.focus(canvas)
                let strokes = try (0..<8).map {
                    try Self.write($0, at: Self.trialStart + Double($0) * 0.005, on: canvas, controller)
                }
                if giveUpFirst { Self.giveUp(controller) }
                if together {
                    canvas.drawing = PKDrawing(strokes: order.map { strokes[$0] })
                    controller.canvasViewDrawingDidChange(canvas)
                } else {
                    order.forEach { Self.commit(strokes[$0], on: canvas, controller) }
                }
                if !together, !giveUpFirst { XCTAssertTrue(controller.inkFlights.isEmpty, "each commit closed its own flight") }
                Self.giveUp(controller)
                await InkSettle.settle()
                Self.assertEachOnce(0..<8, on: canvas, session,
                                    "order \(order), given up first \(giveUpFirst), together \(together)",
                                    ink: together ? .visible : .pens)
            }
        }
    }

    /// PencilKit can commit a whole burst on the capture canvas only after every stroke of it went on the page from the
    /// live pen's copy, in any order: each late commit is taken off again. With 16 remembered, as before EP252, 60
    /// strokes became 104 and 80 became 144.
    func testALongBurstCommittedOnlyAfterItWentBackIsNeverDoubled() async throws {
        for (count, stride) in [(60, 1), (60, 37), (80, 1), (80, 37)] {
            let (controller, session, canvas, pageView) = try await Self.capturePage()
            let strokes = try await Self.putBack(count, on: canvas, controller)
            Self.assertEachOnce(0..<count, on: canvas, session, "\(count) put back")
            for n in 0..<count { Self.commit(strokes[n * stride % count], on: pageView.prepareCapture(), controller) }
            await InkSettle.settle()
            Self.assertEachOnce(0..<count, on: canvas, session, "\(count) committed late, every \(stride)")
            XCTAssertEqual(pageView.capture?.drawing.strokes.count, 0, "nothing is left on the capture canvas")
        }
    }

    /// A new stroke begun a few milliseconds from ones put back, whose own commits come later or never, is not taken off
    /// as the late commit of one of them.
    func testANewStrokeBesideAPutBackOneIsNotTakenOffAsItsLateCommit() async throws {
        for lateCommitsCome in [true, false] {
            let (controller, session, canvas, pageView) = try await Self.capturePage()
            let strokes = try await Self.putBack(6, on: canvas, controller)
            // Between the last two put back, then after the last.
            let new = try [(6, 0.0225), (7, 0.03)].map {
                try Self.write($0.0, at: Self.trialStart + $0.1, on: canvas, controller, onCapture: true)
            }
            new.forEach { Self.commit($0, on: pageView.prepareCapture(), controller) }
            if lateCommitsCome { strokes.reversed().forEach { Self.commit($0, on: pageView.prepareCapture(), controller) } }
            await InkSettle.settle()
            Self.assertEachOnce(0..<8, on: canvas, session, "late commits come: \(lateCommitsCome)")
        }
    }

    /// Strokes put back that the writer then erased, scribbled out, undid or cleared do not come back when PencilKit
    /// commits them after all.
    func testPutBackInkTakenOffThePageDoesNotComeBackThroughALateCommit() async throws {
        for way in ["erased", "scribbled out", "undone", "cleared"] {
            let (controller, session, canvas, pageView) = try await Self.capturePage()
            let undo = Self.pencilKitUndo(for: controller)
            let strokes = try await Self.putBack(20, on: canvas, controller)
            Self.assertEachOnce(0..<20, on: canvas, session, "20 put back")
            var left = 19
            controller.landInkEdits()
            switch way {
            case "erased":
                canvas.drawing = PKDrawing(strokes: Array(canvas.drawing.strokes.dropLast()))
                controller.canvasViewDrawingDidChange(canvas)
            case "scribbled out":
                let scribble = Self.scribble(over: 19)
                Self.pencilKitStep(undo, on: canvas, removing: [scribble])
                PDFOverlayPageController.holdRecognizer(on: canvas)?.pencilStroke = true
                Self.commit(scribble, on: canvas, controller)
            case "undone":
                undo.undo()
            default:
                controller.clearPage(0, undoManager: undo)
                left = 0
            }
            await InkSettle.settle()
            Self.assertEachOnce(0..<left, on: canvas, session, way)
            strokes.forEach { Self.commit($0, on: pageView.prepareCapture(), controller) }
            await InkSettle.settle()
            Self.assertEachOnce(0..<left, on: canvas, session, "\(way), then committed late")
        }
    }

    /// Looking for a late commit costs each new stroke little more on a page of 2,000 strokes than on one of 500, and
    /// only the newest strokes put back are remembered, however many PencilKit never commits.
    func testRememberingPutBackStrokesStaysCheapOnALongPage() async throws {
        var seconds: [Int: Double] = [:]
        for base in [500, 2000] {
            let (controller, _, canvas, pageView) = try await Self.capturePage(base: Self.handwriting(count: base))
            let most = PDFOverlayPageController.mostRecoveredFromCapture
            for round in 0..<(most / 80 + 2) {
                _ = try await Self.putBack(80, from: Self.trialStart + 10_000 + Double(round) * 10, on: canvas, controller)
            }
            XCTAssertEqual(controller.recoveredFromCapture[0]?.count, most, "only the newest are remembered")
            let capture = pageView.prepareCapture()
            seconds[base] = (0..<5).map { n -> Double in
                let new = Self.pencilKitStroke(n, at: Self.trialStart + 20_000 + Double(n))
                capture.drawing = PKDrawing(strokes: capture.drawing.strokes + [new])
                let start = ProcessInfo.processInfo.systemUptime
                controller.canvasViewDrawingDidChange(capture)
                return ProcessInfo.processInfo.systemUptime - start
            }.min()
            await InkSettle.settle()
        }
        let (short, long) = (try XCTUnwrap(seconds[500]), try XCTUnwrap(seconds[2000]))
        XCTAssertLessThan(long, 10 * short, "four times the strokes: \(short * 1000) ms, then \(long * 1000) ms")
    }

    /// PencilKit can begin its stroke a few points late, which cuts the start of a short one: it is still the same
    /// stroke, and is not put back beside its cut copy, whichever of the two is nearest.
    func testAStrokePencilKitBeginsLateIsNotDoubled() async throws {
        for giveUpFirst in [true, false] {
            let (controller, session) = try await PenFeelTests.makeController()
            let canvas = try PenFeelTests.canvas(controller, session)
            controller.focus(canvas)
            let first = try Self.write(0, at: Self.trialStart, on: canvas, controller)
            let second = try Self.write(1, at: Self.trialStart + 0.01, on: canvas, controller)
            let late = PKStroke(ink: first.ink, path: PKStrokePath(controlPoints: Array(first.path.dropFirst(3)),
                                                                   creationDate: Self.trialStart + 0.006))
            if giveUpFirst { Self.giveUp(controller) }
            Self.commit(late, on: canvas, controller)
            Self.commit(second, on: canvas, controller)
            Self.giveUp(controller)
            await InkSettle.settle()
            Self.assertEachOnce(0..<2, on: canvas, session, "begun 6 ms late, given up first \(giveUpFirst)")
        }
    }

    /// Ink the writer took off the page is never brought back beside a neighbour that stays. PencilKit committed both
    /// strokes in one change, which leaves their flights open: they are given up only after the erase or the undo.
    func testInkErasedOrUndoneIsNotPutBackBesideItsNeighbour() async throws {
        for undoes in [false, true] {
            let (controller, session) = try await PenFeelTests.makeController()
            let canvas = try PenFeelTests.canvas(controller, session)
            controller.focus(canvas)
            let undo = Self.pencilKitUndo(for: controller)
            let strokes = try (0..<2).map { try Self.write($0, at: Self.trialStart + Double($0) * 0.005, on: canvas, controller) }
            strokes.forEach { Self.pencilKitStep(undo, on: canvas, removing: [$0]) }
            canvas.drawing = PKDrawing(strokes: strokes)
            controller.canvasViewDrawingDidChange(canvas)
            // As choosing the eraser, or tapping undo, does first.
            controller.landInkEdits()
            XCTAssertEqual(canvas.drawing.strokes.count, 2)
            if undoes {
                undo.undo()
            } else {
                canvas.drawing = PKDrawing(strokes: Array(canvas.drawing.strokes.dropLast()))
                controller.canvasViewDrawingDidChange(canvas)
            }
            Self.giveUp(controller)
            await InkSettle.settle()
            Self.assertEachOnce(0..<1, on: canvas, session, undoes ? "undone" : "erased", ink: .visible)
        }
    }

    /// Nor is ink a scribble erased, or Clear Page took, though PencilKit committed it only after it was given up, or
    /// in one change with its neighbour, which leaves both flights open.
    func testInkScribbledOutOrClearedIsNotPutBack() async throws {
        for (clears, together) in [(false, false), (true, false), (false, true), (true, true)] {
            let (controller, session) = try await PenFeelTests.makeController()
            let canvas = try PenFeelTests.canvas(controller, session)
            controller.focus(canvas)
            let undo = Self.pencilKitUndo(for: controller)
            let strokes = try (0..<2).map { try Self.write($0, at: Self.trialStart + Double($0) * 0.005, on: canvas, controller) }
            if !together { Self.giveUp(controller) }
            strokes.forEach { Self.pencilKitStep(undo, on: canvas, removing: [$0]) }
            if together {
                canvas.drawing = PKDrawing(strokes: strokes)
                controller.canvasViewDrawingDidChange(canvas)
            } else {
                strokes.forEach { Self.commit($0, on: canvas, controller) }
            }
            if clears {
                controller.clearPage(0, undoManager: undo)
            } else {
                let scribble = Self.scribble(over: 1)
                Self.pencilKitStep(undo, on: canvas, removing: [scribble])
                PDFOverlayPageController.holdRecognizer(on: canvas)?.pencilStroke = true
                Self.commit(scribble, on: canvas, controller)
            }
            await InkSettle.settle()
            Self.giveUp(controller)
            await InkSettle.settle()
            Self.assertEachOnce(clears ? 0..<0 : 0..<1, on: canvas, session,
                                "\(clears ? "cleared" : "scribbled out"), together \(together)", ink: together ? .any : .pens)
        }
    }

    /// The slow trial's third loss, kept: PencilKit committed a stroke after more than 8 later touches, one of them held
    /// into a shape, and the stroke was redrawn as that shape on top of it. It stays as written, and the held stroke
    /// still becomes its shape, whether PencilKit commits that one or it goes back from the live pen.
    func testAStrokeCommittedAfterManyLaterTouchesTakesNoOtherStrokesShape() async throws {
        for heldIsCommitted in [true, false] {
            let (controller, session) = try await PenFeelTests.makeController()
            let canvas = try PenFeelTests.canvas(controller, session)
            controller.focus(canvas)
            let written = try (0..<12).map { try Self.touch($0, held: $0 == 10 ? .shape : .no, on: canvas, controller) }
            for (n, stroke) in written.enumerated() where heldIsCommitted || n != 10 {
                Self.commit(stroke.committed, on: canvas, controller)
            }
            Self.giveUp(controller)
            await InkSettle.settle()
            Self.assertDrawn(written, on: canvas, session, "the held one committed: \(heldIsCommitted)")
        }
    }

    /// Held lines and held shapes of a long burst PencilKit commits late and out of order each keep their own line or
    /// shape, and no other stroke gets it.
    func testHeldLinesAndShapesCommittedLateAndOutOfOrderKeepTheirs() async throws {
        let held: [Int: Held] = [7: .line, 22: .shape, 40: .line, 61: .shape]
        for order in [(0..<80).map { $0 * 37 % 80 }, Array((0..<80).reversed())] {
            let (controller, session) = try await PenFeelTests.makeController()
            let canvas = try PenFeelTests.canvas(controller, session)
            controller.focus(canvas)
            let written = try (0..<80).map { try Self.touch($0, held: held[$0] ?? .no, on: canvas, controller) }
            for n in order { Self.commit(written[n].committed, on: canvas, controller) }
            Self.giveUp(controller)
            await InkSettle.settle()
            Self.assertDrawn(written, on: canvas, session, "first \(order[0]), then \(order[1])")
        }
    }

    /// "Always straight" highlights, a scribble to erase and a circle to lasso do the same when PencilKit commits them
    /// only after many later touches.
    func testHighlightsScribblesAndLassosCommittedLateStillWork() async throws {
        // Highlights, out of order.
        var (controller, session) = try await PenFeelTests.makeController()
        var canvas = try PenFeelTests.canvas(controller, session)
        controller.tools.select(.highlighter)
        XCTAssertTrue(controller.tools.settings.highlighterAlwaysStraight)
        let markers = try (0..<12).map { n -> PKStroke in
            let from = CGPoint(x: 40, y: 100 + CGFloat(n) * 40), to = CGPoint(x: 400, y: 100 + CGFloat(n) * 40)
            let began = try Self.touch(from: from, to: to, on: canvas)
            return StraightHighlighterTests.wobblyMarker(from: from, to: to, created: began)
        }
        for n in 0..<12 { Self.commit(markers[n * 5 % 12], on: canvas, controller) }
        await InkSettle.settle()
        XCTAssertEqual(session.drawing(on: 0).strokes.count, 12)
        for stroke in canvas.drawing.strokes {
            let y = try XCTUnwrap(stroke.path.first).location.y
            XCTAssertTrue(stroke.path.allSatisfy { abs($0.location.y - y) < 0.001 }, "the highlight at \(y) lies flat")
        }

        // A scribble over stroke 1, then nine more strokes before PencilKit commits any of them.
        (controller, session) = try await PenFeelTests.makeController()
        canvas = try PenFeelTests.canvas(controller, session)
        controller.focus(canvas)
        let undo = Self.pencilKitUndo(for: controller)
        for n in 0..<2 {
            let stroke = try Self.touch(n, on: canvas, controller).committed
            Self.pencilKitStep(undo, on: canvas, removing: [stroke])
            Self.commit(stroke, on: canvas, controller)
        }
        controller.landInkEdits()
        let points = Self.scribble(over: 1).path
        let began = try Self.touch(from: points[0].location, to: points[points.count - 1].location, on: canvas)
        let scribble = PKStroke(ink: Self.scribble(over: 1).ink,
                                path: PKStrokePath(controlPoints: Array(points), creationDate: began))
        let later = try (2..<11).map { try Self.touch($0, on: canvas, controller).committed }
        for stroke in [scribble] + later {
            Self.pencilKitStep(undo, on: canvas, removing: [stroke])
            Self.commit(stroke, on: canvas, controller)
        }
        await InkSettle.settle()
        let left = canvas.drawing.strokes.compactMap(\.path.first).map { Self.nearestStart(to: $0.location) }
        XCTAssertEqual(left.sorted(), [0] + Array(2..<11), "the scribble erased stroke 1, and nothing else")
        XCTAssertEqual(session.drawing(on: 0).strokes.count, 10)

        // A held loop round stroke 0, then nine touches before PencilKit commits it.
        (controller, session) = try await PenFeelTests.makeController()
        canvas = try PenFeelTests.canvas(controller, session)
        controller.focus(canvas)
        let steps = Self.pencilKitUndo(for: controller)
        let inside = try Self.touch(0, on: canvas, controller).committed
        Self.pencilKitStep(steps, on: canvas, removing: [inside])
        Self.commit(inside, on: canvas, controller)
        controller.landInkEdits()
        let circle = (0...60).map { k -> CGPoint in
            let angle = CGFloat(k) / 61 * 2 * .pi
            return CGPoint(x: Self.start(of: 0).x + 15 + 45 * cos(angle), y: Self.start(of: 0).y + 45 * sin(angle))
        }
        let hold = try XCTUnwrap(PDFOverlayPageController.holdRecognizer(on: canvas))
        let loop = PKStroke(ink: inside.ink, path: PKStrokePath(
            controlPoints: LivePenTests.points(LivePenTests.samples(circle)),
            creationDate: try Self.touch(from: circle[0], to: circle[60], on: canvas) { _ in hold.heldAtEnd = true }))
        for n in 1..<10 { try Self.touch(from: Self.start(of: n), to: Self.start(of: n + 1), on: canvas) }
        Self.pencilKitStep(steps, on: canvas, removing: [loop])
        Self.commit(loop, on: canvas, controller)
        await InkSettle.settle()
        XCTAssertEqual(controller.inkSelection.selection?.indices, [0], "the loop selects the ink inside it")
        XCTAssertEqual(session.drawing(on: 0).strokes.count, 1, "and is not kept as ink")
    }

    /// A commit reads and spends the hold of its own touch only. One whose touch's hold is spent, or that is near no
    /// touch, was drawn but not held, and leaves every other touch's alone; a change without a date is the newest's.
    func testACommitSpendsOnlyItsOwnTouchesHold() throws {
        let hold = HoldRecognizer(), view = UIView(frame: CGRect(x: 0, y: 0, width: 400, height: 400))
        view.addGestureRecognizer(hold)
        func touch(held: Bool) throws -> Date {
            try Self.touch(from: CGPoint(x: 20, y: 20), to: CGPoint(x: 60, y: 20), hold, on: view) { _ in hold.heldAtEnd = held }
        }
        func commit(_ date: Date?, drawn: Bool = true, held: Bool, _ label: String, line: UInt = #line) {
            hold.beginCommit(createdAt: date)
            XCTAssertEqual(hold.pencilStroke, drawn, "\(label): drawn", line: line)
            XCTAssertEqual(hold.heldAtEnd, held, "\(label): held", line: line)
            hold.consumeHold()
            XCTAssertFalse(hold.pencilStroke || hold.heldAtEnd, "\(label): spent", line: line)
            hold.endCommit()
        }
        let first = try touch(held: true), second = try touch(held: false), third = try touch(held: true)
        let last = try touch(held: true)
        XCTAssertLessThan(last.timeIntervalSince(first), 1)
        commit(second, held: false, "beside two held ones")
        commit(second, held: false, "its own spent")
        commit(last.addingTimeInterval(5), held: false, "near no touch")
        commit(third, held: true, "after a later one")
        commit(first, held: true, "the oldest, last")
        commit(nil, held: true, "no date, the newest's")
        commit(nil, drawn: false, held: false, "nothing left")
        XCTAssertTrue(hold.earlier.isEmpty)

        for _ in 0..<HoldRecognizer.mostEarlier + 20 { try Self.touch(from: .zero, to: .zero, pause: 0, hold, on: view) }
        XCTAssertEqual(hold.earlier.count, HoldRecognizer.mostEarlier, "touches never committed are forgotten in the end")
    }

    /// PencilKit and the hold recogniser see a touch in one turn, in either order and up to 3.5 ms apart on a slow page,
    /// where the next touch can follow as closely. Each stroke is still known by its own touch.
    func testATouchIsDatedByItsStrokeWhicheverIsSeenFirst() throws {
        let hold = HoldRecognizer(), view = UIView(frame: CGRect(x: 0, y: 0, width: 400, height: 400))
        view.addGestureRecognizer(hold)
        var strokes: [(began: Date, held: Bool)] = []
        for n in 0..<12 {
            let held = n % 3 == 1
            // The recogniser first, then PencilKit first, in turn; PencilKit's strokes begin 3.5 ms apart.
            if n % 2 == 1 {
                Thread.sleep(forTimeInterval: 0.0035)
                strokes.append((Date(), held))
                hold.strokeBegan(at: strokes[n].began)
                Thread.sleep(forTimeInterval: 0.0035)
            }
            try Self.touch(from: .zero, to: .zero, pause: 0, hold, on: view) { _ in
                if n % 2 == 0 {
                    Thread.sleep(forTimeInterval: 0.0035)
                    strokes.append((Date(), held))
                    hold.strokeBegan(at: strokes[n].began)
                }
                hold.heldAtEnd = held
            }
        }
        XCTAssertEqual(hold.earlier.map(\.began), strokes.dropLast().map(\.began), "each touch has its stroke's date")
        for n in (0..<12).map({ $0 * 5 % 12 }) {
            hold.beginCommit(createdAt: strokes[n].began + 0.000045)
            XCTAssertEqual(hold.heldAtEnd, strokes[n].held, "stroke \(n)")
            hold.consumeHold()
            hold.endCommit()
        }
        XCTAssertTrue(hold.earlier.isEmpty)
        XCTAssertFalse(hold.pencilStroke)
    }

    // MARK: The pen's swaps and the pause

    /// A commit changes nothing on its own turn; the pen's swap then waits for a pause in the writing, while the
    /// page saves the stroke visible.
    func testThePensSwapWaitsForAPauseWhileThePageSavesTheStrokeVisible() async throws {
        let (controller, session) = try await PenFeelTests.makeController()
        let canvas = try PenFeelTests.canvas(controller, session)
        controller.inkTiming.lastLift = CACurrentMediaTime()
        let live = Self.liveStroke(y: 100, at: 0)
        canvas.drawing = PKDrawing(strokes: [live])
        controller.canvasViewDrawingDidChange(canvas)
        XCTAssertEqual(canvas.drawing.strokes.first?.ink.inkType, PenFeel.liveInkType, "nothing lands on the commit's turn")
        XCTAssertTrue(controller.hasPendingInk)
        let saved = try XCTUnwrap(session.drawing(on: 0).strokes.first)
        XCTAssertGreaterThan(Self.alpha(saved.ink.color), 0, "the page saves the waiting stroke visible")

        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(canvas.drawing.strokes.first?.ink.inkType, PenFeel.liveInkType, "still within the pause")
        await InkSettle.settle()
        XCTAssertEqual(canvas.drawing.strokes.first?.ink.inkType, .fountainPen, "swapped once the writing paused")
    }

    /// A shape the writer waits to see lands at the first safe frame, not after the pause.
    func testAShapeLandsWithoutWaitingForThePause() async throws {
        let (controller, session) = try await ShapeToolTests.makeController()
        let canvas = try ShapeToolTests.canvas(controller, session)
        let hold = try XCTUnwrap(PDFOverlayPageController.holdRecognizer(on: canvas))
        controller.tools.select(.shape)
        controller.inkTiming.lastLift = CACurrentMediaTime()
        let corners = [CGPoint(x: 60, y: 80), CGPoint(x: 362, y: 84), CGPoint(x: 358, y: 240), CGPoint(x: 64, y: 236)]
        hold.pencilStroke = true
        hold.heldAtEnd = true
        let drawn = ShapeToolTests.freehand(ShapeToolTests.hand(corners, closed: true))
        canvas.drawing = PKDrawing(strokes: [drawn])
        controller.canvasViewDrawingDidChange(canvas)
        await InkSettle.settle()
        XCTAssertNotEqual(canvas.drawing.strokes.first?.path.count, drawn.path.count, "the clean shape is on the page")
        XCTAssertFalse(controller.hasPendingInk)
    }

    // MARK: Fixtures

    /// A stroke as PencilKit commits it from the pen's live tool: clear, in `PenFeel.liveInkType`.
    static func liveStroke(y: CGFloat, at n: Int, created: Date? = nil) -> PKStroke {
        let points = (0..<40).map { k in
            PKStrokePoint(location: CGPoint(x: 40 + CGFloat(k) * 6, y: y), timeOffset: Double(k) / 240,
                          size: CGSize(width: 3, height: 3), opacity: 1, force: 1.2, azimuth: .pi / 4, altitude: .pi / 3)
        }
        return PKStroke(ink: PKInk(PenFeel.liveInkType, color: UIColor.black.withAlphaComponent(0)),
                        path: PKStrokePath(controlPoints: points,
                                           creationDate: created ?? Date(timeIntervalSince1970: 1_800_000_000 + Double(n))))
    }

    /// An undo manager standing in for the window's, grouping only where a step says so, as in a test there is no
    /// event to group by.
    private static func pencilKitUndo(for controller: PDFOverlayPageController) -> UndoManager {
        let undo = UndoManager()
        undo.groupsByEvent = false
        controller.inkSelection.undoManagerOverride = undo
        return undo
    }

    /// PencilKit commits `stroke`: it is put on the end of the canvas.
    private static func commit(_ stroke: PKStroke, on canvas: PKCanvasView, _ controller: PDFOverlayPageController) {
        canvas.drawing = PKDrawing(strokes: canvas.drawing.strokes + [stroke])
        controller.canvasViewDrawingDidChange(canvas)
    }

    /// PencilKit throws a stroke away: the pen draws stroke `n` live, PencilKit begins its own for the same touch and
    /// never commits it, and its flight is given up, so the live pen's copy waits to go on the page.
    private static func throwAway(_ n: Int, on canvas: PKCanvasView, _ controller: PDFOverlayPageController,
                                  file: StaticString = #filePath, line: UInt = #line) throws {
        let wave = LivePenTests.wave(length: 60).map { CGPoint(x: $0.x, y: $0.y + 300 + CGFloat(n) * 14) }
        let samples = LivePenTests.samples(wave)
        XCTAssertNotNil(controller.liveInkTarget(at: samples[0].location, on: canvas), "a pen stroke on the focused page",
                        file: file, line: line)
        controller.liveInk.onStroke?(.began(Array(samples.prefix(1))))
        controller.canvasViewDidBeginUsingTool(canvas)
        controller.liveInk.onStroke?(.moved(Array(samples.dropFirst().dropLast()), predicted: []))
        controller.liveInk.onStroke?(.ended(Array(samples.suffix(1))))
        controller.canvasViewDidEndUsingTool(canvas)
        let waiting = controller.recoveredInk.count
        let flights = controller.inkFlights.flights
        controller.inkFlights.remove(canvas: ObjectIdentifier(canvas))
        controller.recoverDiscarded(flights)
        XCTAssertEqual(controller.recoveredInk.count, waiting + 1, "the live pen's copy waits to go on the page",
                       file: file, line: line)
    }

    /// EP252: when the strokes of the slow trial began.
    private static let trialStart = Date(timeIntervalSince1970: 1_800_000_000)

    /// Where stroke `n` of the slow trial begins: rows of eight, well apart.
    private static func start(of n: Int) -> CGPoint { CGPoint(x: 60 + CGFloat(n % 8) * 60, y: 120 + CGFloat(n / 8) * 60) }

    /// The Pencil's samples for stroke `n` of the slow trial.
    private static func samples(_ n: Int) -> [LiveInkSample] {
        let origin = start(of: n)
        return LivePenTests.samples((0...60).map {
            CGPoint(x: origin.x + CGFloat($0) / 2, y: origin.y + 5 * sin(CGFloat($0) / 20))
        })
    }

    /// Stroke `n` as PencilKit commits it, begun at `began`: clear, and dated as close to it as measured on a slow page.
    private static func pencilKitStroke(_ n: Int, at began: Date, samples drawn: [LiveInkSample]? = nil) -> PKStroke {
        PKStroke(ink: PKInk(PenFeel.liveInkType, color: UIColor.black.withAlphaComponent(0)),
                 path: PKStrokePath(controlPoints: LivePenTests.points(drawn ?? samples(n)), creationDate: began + 0.000045))
    }

    private static func scribble(over n: Int) -> PKStroke {
        let start = start(of: n)
        return ScribbleEraseTests.liveScribble(ScribbleEraseTests.zigzag(
            from: start.x - 5, to: start.x + 35, top: start.y - 14, bottom: start.y + 14, peaks: 4))
    }

    /// A page to write on, already holding `base`, with its capture canvas.
    private static func capturePage(base: [PKStroke] = []) async throws
        -> (PDFOverlayPageController, DocumentSession, PKCanvasView, PageInkView) {
        let (controller, session) = try await PenFeelTests.makeController()
        if !base.isEmpty { session.update(PKDrawing(strokes: base), page: 0) }
        let canvas = try PenFeelTests.canvas(controller, session)
        controller.focus(canvas)
        return (controller, session, canvas, try XCTUnwrap(canvas.superview as? PageInkView))
    }

    /// Writes the first `count` strokes 5 ms apart from `began` on the capture canvas, and lets them all go on the page
    /// from the live pen's copies. Returns them as PencilKit may commit them later.
    private static func putBack(_ count: Int, from began: Date = trialStart, on canvas: PKCanvasView,
                                _ controller: PDFOverlayPageController) async throws -> [PKStroke] {
        let strokes = try (0..<count).map {
            try write($0, at: began + Double($0) * 0.005, on: canvas, controller, onCapture: true)
        }
        giveUp(controller)
        await InkSettle.settle()
        return strokes
    }

    /// The pen writes stroke `n` of the slow trial, and PencilKit begins its own for the same touch at `date`, or now.
    /// It is lifted and its flight is open. Returns the stroke as PencilKit commits it, if it does.
    private static func write(_ n: Int, at date: Date?, on canvas: PKCanvasView, _ controller: PDFOverlayPageController,
                              onCapture: Bool = false, samples drawn: [LiveInkSample]? = nil, atItsEnd: () throws -> Void = {},
                              file: StaticString = #filePath, line: UInt = #line) throws -> PKStroke {
        let samples = drawn ?? samples(n)
        XCTAssertNotNil(controller.liveInkTarget(at: samples[0].location, on: canvas), "a pen stroke on the focused page",
                        file: file, line: line)
        let id = ObjectIdentifier(canvas)
        let open = controller.inkFlights.flights
        controller.liveInk.onStroke?(.began(Array(samples.prefix(1))))
        controller.canvasViewDidBeginUsingTool(canvas)
        controller.liveInk.onStroke?(.moved(Array(samples.dropFirst().dropLast()), predicted: []))
        try atItsEnd()
        controller.liveInk.onStroke?(.ended(Array(samples.suffix(1))))
        controller.canvasViewDidEndUsingTool(canvas)
        // The same flights, this one begun when the trial's was.
        let flight = try XCTUnwrap(controller.inkFlights.flights.last, file: file, line: line)
        let liveID = try XCTUnwrap(flight.liveID, file: file, line: line), began = date ?? flight.began
        controller.inkFlights.remove(canvas: id)
        for (date, live) in open.map({ ($0.began, $0.liveID) }) + [(began, liveID)] {
            controller.inkFlights.began(canvas: id, at: date, liveID: live, onCapture: onCapture)
            controller.inkFlights.ended(canvas: id, cancelled: false)
        }
        return pencilKitStroke(n, at: began, samples: samples)
    }

    /// How a stroke of the slow trial is held still at its end: not, or into the straight line or the curve it nearly is.
    private enum Held {
        case no, line, shape
        /// The stroke's samples from `start`: a bow that wavers, or a line that does.
        @MainActor func samples(from start: CGPoint) -> [LiveInkSample]? {
            guard self != .no else { return nil }
            return LivePenTests.samples((0...60).map { k in
                let t = CGFloat(k) / 60
                return CGPoint(x: start.x + 36 * t, y: start.y + sin(6 * .pi * t) - (self == .shape ? 12 * sin(.pi * t) : 0))
            })
        }
    }

    /// A stroke written with a touch of its own: as PencilKit commits it, and what it is to be on the page, within
    /// `tolerance`.
    private struct Written {
        let committed: PKStroke
        let outline: [CGPoint]
        let tolerance: CGFloat
    }

    /// The pen writes stroke `n` of the slow trial as `write` does, 5 ms after the last, and the page's hold recogniser
    /// sees its touch, which PencilKit's stroke is dated by.
    private static func touch(_ n: Int, held: Held = .no, on canvas: PKCanvasView,
                              _ controller: PDFOverlayPageController) throws -> Written {
        let hold = try XCTUnwrap(PDFOverlayPageController.holdRecognizer(on: canvas))
        let samples = held.samples(from: start(of: n)) ?? samples(n)
        var outline = samples.map(\.location), stroke: PKStroke?
        let ends = (outline[0], outline[outline.count - 1])
        try touch(from: ends.0, to: ends.1, on: canvas) { _ in
            stroke = try write(n, at: nil, on: canvas, controller, samples: samples) {
                guard held != .no else { return }
                hold.lineLikeAtHold = true
                hold.heldAtEnd = true
                hold.onHold?(hold)
                // A held shape turns and scales with the Pencil until the lift.
                outline = held == .line ? [ends.0, ends.1]
                    : try XCTUnwrap(hold.heldShape, "held into a shape").shape(to: ends.1).outline()
            }
        }
        return Written(committed: try XCTUnwrap(stroke), outline: outline, tolerance: held == .no ? 1.5 : 0.3)
    }

    /// A Pencil touch only the hold recogniser of `view` sees, from `start` to `end` in page points. Returns when it began.
    @discardableResult
    private static func touch(from start: CGPoint, to end: CGPoint, pause: TimeInterval = 0.005, _ own: HoldRecognizer? = nil,
                              on view: UIView, atItsEnd: (Date) throws -> Void = { _ in }) throws -> Date {
        let hold = try XCTUnwrap(own ?? (view as? PKCanvasView).flatMap(PDFOverlayPageController.holdRecognizer))
        let space: UIView = (view as? PKCanvasView)?.pageSpace ?? view
        let touch = PencilTouchStub(window: UIWindow(), view: view, at: space.convert(start, to: nil))
        let event = PencilEventStub(touch)
        let began = Date()
        hold.touchesBegan([touch], with: event)
        touch.point = space.convert(end, to: nil)
        touch.stubPhase = .moved
        hold.touchesMoved([touch], with: event)
        try atItsEnd(began)
        touch.stubPhase = .ended
        hold.touchesEnded([touch], with: event)
        Thread.sleep(forTimeInterval: pause)
        return began
    }

    /// Exactly the strokes `written`, stroke 0 first, are on the page and saved, each once, and each as it is to be.
    private static func assertDrawn(_ written: [Written], on canvas: PKCanvasView, _ session: DocumentSession,
                                    _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        assertEachOnce(0..<written.count, on: canvas, session, label, file: file, line: line)
        for stroke in canvas.drawing.strokes {
            let n = nearestStart(to: stroke.path.first?.location ?? .zero)
            guard n < written.count else { continue }
            let outline = written[n].outline
            let off = stroke.path.map { point in
                zip(outline, outline.dropFirst())
                    .map { ShapeRecognizer.distance(from: point.location, toSegment: $0, $1) }.min() ?? 0
            }.max() ?? .infinity
            XCTAssertLessThan(off, written[n].tolerance, "\(label): stroke \(n) is what was drawn, or held",
                              file: file, line: line)
        }
    }

    /// The stroke of the slow trial that begins nearest `point`.
    private static func nearestStart(to point: CGPoint) -> Int {
        (0..<80).min { hypot(start(of: $0).x - point.x, start(of: $0).y - point.y)
            < hypot(start(of: $1).x - point.x, start(of: $1).y - point.y) } ?? -1
    }

    /// PencilKit commits nothing more for as long as the quiet checks wait: every flight still open is given up.
    private static func giveUp(_ controller: PDFOverlayPageController) {
        for _ in 0..<InkFlights.quietChecksBeforeGivingUp { controller.recoverDiscarded(controller.inkFlights.quietCheck()) }
    }

    /// The ink the strokes are to be in. Those PencilKit commits in one change keep its own ink, made visible once
    /// something lands for them, and still clear beside a scribble's erase; it has only been seen to commit one at a time.
    private enum ExpectedInk { case pens, visible, any }

    /// Exactly the strokes `numbers` of the slow trial are on the page and saved, each once, in the `ink` expected.
    private static func assertEachOnce(_ numbers: Range<Int>, on canvas: PKCanvasView, _ session: DocumentSession,
                                       _ label: String, ink: ExpectedInk = .pens,
                                       file: StaticString = #filePath, line: UInt = #line) {
        for (place, strokes) in [("on the page", canvas.drawing.strokes), ("saved", session.drawing(on: 0).strokes)] {
            let found = strokes.map { nearestStart(to: $0.path.first?.location ?? .zero) }
            XCTAssertEqual(found.sorted(), Array(numbers), "\(label): each stroke \(place) once", file: file, line: line)
            if ink != .any {
                XCTAssertTrue(strokes.allSatisfy { alpha($0.ink.color) == 1 }, "\(label): visible, \(place)",
                              file: file, line: line)
            }
            if ink == .pens {
                XCTAssertTrue(strokes.allSatisfy { $0.ink.inkType == .fountainPen }, "\(label): in the pen's ink, \(place)",
                              file: file, line: line)
            }
        }
    }

    /// An undo step as PencilKit makes one: `strokes` come off the canvas wherever they are, and redo puts the page
    /// back. One for strokes no longer on the page changes nothing.
    private static func pencilKitStep(_ undo: UndoManager, on canvas: PKCanvasView, removing strokes: [PKStroke]) {
        let ids = strokes.map(InkStrokeID.init)
        undo.beginUndoGrouping()
        undo.registerUndo(withTarget: canvas) { canvas in
            MainActor.assumeIsolated {
                let kept = canvas.drawing.strokes.filter { !ids.contains(InkStrokeID($0)) }
                PenFeelTests.registerPencilKitStep(on: undo, canvas: canvas, restoring: canvas.drawing)
                if kept.count < canvas.drawing.strokes.count { canvas.drawing = PKDrawing(strokes: kept) }
            }
        }
        undo.setActionName("Added strokes")
        undo.endUndoGrouping()
    }

    /// Each of the `count` undo steps takes one stroke, an "Ink" step, and none is left over.
    private static func assertOneUndoStepPerStroke(_ canvas: PKCanvasView, _ undo: UndoManager, count: Int, _ label: String,
                                                   file: StaticString = #filePath, line: UInt = #line) {
        for left in (0..<count).reversed() {
            XCTAssertEqual(undo.undoActionName, PendingInkEdit.inkActionName, label, file: file, line: line)
            undo.undo()
            XCTAssertEqual(canvas.drawing.strokes.count, left, "\(label): one undo takes one stroke", file: file, line: line)
        }
        XCTAssertFalse(undo.canUndo, "\(label): no step is left over", file: file, line: line)
    }

    static func alpha(_ color: UIColor) -> CGFloat {
        var alpha: CGFloat = 1
        color.getRed(nil, green: nil, blue: nil, alpha: &alpha)
        return alpha
    }

    /// `count` short handwriting-like fountain-pen strokes spread over the page.
    static func handwriting(count: Int) -> [PKStroke] {
        (0..<count).map { i in
            let x = 30 + CGFloat(i % 40) * 13.5, y = 40 + CGFloat((i / 40) % 38) * 13
            let points = (0..<24).map { k -> PKStrokePoint in
                let t = CGFloat(k) / 23
                let location = CGPoint(x: x + 9 * t + 2 * sin(t * 9 + CGFloat(i)), y: y + 8 * sin(t * .pi * 2 + CGFloat(i)))
                return PKStrokePoint(location: location, timeOffset: Double(k) * 0.008, size: CGSize(width: 2.4, height: 2.4),
                                     opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
            }
            return PKStroke(ink: PKInk(.fountainPen, color: .black),
                            path: PKStrokePath(controlPoints: points,
                                               creationDate: Date(timeIntervalSince1970: 1_800_000_000 + Double(i))))
        }
    }

    /// A worksheet on screen with the pen, its first page already holding `baseStrokes` strokes.
    private func writingPage(baseStrokes: Int) throws -> WritingPage {
        let suiteName = "EmberPadTests.EP94.\(UUID().uuidString)"
        suiteNames.append(suiteName)
        let tools = ToolState(defaults: UserDefaults(suiteName: suiteName)!)
        tools.select(.pen)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ep94-\(UUID().uuidString)", isDirectory: true)
        roots.append(root)
        let session = try StudentMirrorFixture.session(.student, pages: 2, root: root)
        if baseStrokes > 0 { session.update(PKDrawing(strokes: Self.handwriting(count: baseStrokes)), page: 0) }
        let model = StudentDisplayModel()
        let controller = PDFOverlayPageController(session: session, student: model, tools: tools)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication })
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 820, height: 1180)
        window.rootViewController = controller
        window.isHidden = false
        windows.append(window)
        let deadline = Date().addingTimeInterval(3)
        while controller.canvases[0]?.window == nil, Date() < deadline { WritingPage.turn(0.05) }
        WritingPage.turn(0.3)
        let canvas = try XCTUnwrap(controller.canvases[0])
        return WritingPage(controller: controller, session: session, canvas: canvas, base: baseStrokes,
                           hold: try XCTUnwrap(PDFOverlayPageController.holdRecognizer(on: canvas)))
    }
}

/// A page written on with stand-in Pencil touches, the run loop turning only as a hand's samples arrive, so strokes
/// can follow each other as fast as real writing.
@MainActor
private final class WritingPage {
    let controller: PDFOverlayPageController
    let session: DocumentSession
    let canvas: PKCanvasView
    let base: Int
    let hold: UIGestureRecognizer

    init(controller: PDFOverlayPageController, session: DocumentSession, canvas: PKCanvasView, base: Int,
         hold: UIGestureRecognizer) {
        self.controller = controller; self.session = session; self.canvas = canvas; self.base = base; self.hold = hold
    }

    /// Strokes the page saves beyond the ones it started with.
    var written: Int { session.drawing(on: 0).strokes.count - base }

    static func turn(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    /// Writes `count` brackets, each lift followed by the next pen-down after the next of `gaps`, in turn.
    func write(count: Int, gaps: [TimeInterval]) {
        let first = written
        for n in 0..<count {
            stroke(first + n)
            Self.turn(gaps[n % gaps.count])
        }
    }

    /// Bracket number `n`, a short arc as "(" sampled about every 4 ms, always on the 612 by 792 page (a touch off it
    /// never reaches the canvas); `during` runs at each sample.
    func stroke(_ n: Int, cancelled: Bool = false, during: (Int) -> Void = { _ in }) {
        let origin = CGPoint(x: 60 + CGFloat(n % 12) * 40 + CGFloat((n / 120) % 4) * 6,
                             y: 120 + CGFloat((n / 12) % 10) * 64)
        let arc = (0...10).map { k -> CGPoint in
            let angle = CGFloat.pi * (0.65 + 0.7 * CGFloat(k) / 10)
            return CGPoint(x: origin.x + 14 + 14 * cos(angle), y: origin.y - 18 * sin(angle))
        }
        let space = canvas.pageSpace
        let window = canvas.window!
        let recognizers = [canvas.pencilCanvas.drawingGestureRecognizer, controller.liveInk, hold]
        let touch = PencilTouchStub(window: window, view: canvas, at: space.convert(arc[0], to: nil))
        for recognizer in recognizers { _ = recognizer.delegate?.gestureRecognizer?(recognizer, shouldReceive: touch) }
        recognizers.forEach { $0.touchesBegan([touch], with: PencilEventStub(touch)) }
        for (k, point) in arc.dropFirst().enumerated() {
            touch.point = space.convert(point, to: nil)
            touch.time = ProcessInfo.processInfo.systemUptime
            touch.stubPhase = .moved
            recognizers.forEach { $0.touchesMoved([touch], with: PencilEventStub(touch)) }
            during(k)
            if k % 3 == 0 { Self.turn(0.004) }
        }
        touch.time = ProcessInfo.processInfo.systemUptime
        touch.stubPhase = cancelled ? .cancelled : .ended
        if cancelled {
            recognizers.forEach { $0.touchesCancelled([touch], with: PencilEventStub(touch)) }
        } else {
            recognizers.forEach { $0.touchesEnded([touch], with: PencilEventStub(touch)) }
        }
    }

    /// Lets everything waiting land: PencilKit's commits, the swaps, and any stroke put back from the live pen. EP146:
    /// and lets PencilKit make the step it leaves for each stroke it threw away, which the page then drops; it can
    /// come after the stroke is back on the page, and a fixed wait could end just before it was dropped.
    func settle(timeout: TimeInterval = 6) {
        let deadline = Date().addingTimeInterval(timeout)
        Self.turn(0.1)
        while controller.hasPendingInk || !controller.inkFlights.isEmpty || !controller.livePen.strokes.allSatisfy(\.isLifted)
                || controller.livePen.strokes.contains(where: \.owed) || controller.emptyInkStepsOwed > 0, Date() < deadline {
            Self.turn(0.02)
        }
        Self.turn(0.2)
    }

    /// Waits until a queued landing may happen, PencilKit having committed every stroke with the Pencil up (or given
    /// up on one it never commits, after `InkFlights.quietChecksBeforeGivingUp` checks), and then for three display
    /// frames, once the latest commit has settled (`InkLandingTiming.commitSettle`).
    func waitForASafeFrame(timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        while !controller.inkEditsMayLand, Date() < deadline { Self.turn(0.005) }
        Self.turn(InkLandingTiming.commitSettle)
        PencilStroke.waitForFrames(3, timeout: max(deadline.timeIntervalSinceNow, 0))
    }

    /// Runs `body` with every turn of the main run loop `stall` seconds slower, as on a loaded CI runner.
    func slowingEachTurn(by stall: TimeInterval, _ body: () -> Void) {
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, 0) { _, _ in
            let end = ProcessInfo.processInfo.systemUptime + stall
            while ProcessInfo.processInfo.systemUptime < end {}
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        defer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        body()
    }

    /// Every one of `count` strokes written is on the canvas and saved, exactly once, visible, in the fountain pen,
    /// and each is its own undo step: no step takes none, or more than one.
    func assertEveryStrokeKept(_ count: Int, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        settle()
        let saved = Array(session.drawing(on: 0).strokes.dropFirst(base))
        let shown = Array(canvas.drawing.strokes.dropFirst(base))
        XCTAssertEqual(saved.count, count, "\(label): every stroke is saved, none twice", file: file, line: line)
        XCTAssertEqual(shown.count, count, "\(label): every stroke is on the page", file: file, line: line)
        XCTAssertEqual(saved.filter { $0.ink.inkType != .fountainPen }.count, 0, "\(label): all in the pen's ink",
                       file: file, line: line)
        XCTAssertEqual(shown.filter { InkKeepsEveryStrokeTests.alpha($0.ink.color) == 0 }.count, 0,
                       "\(label): none left clear", file: file, line: line)
        guard let undo = canvas.undoManager else { return XCTFail("no undo manager", file: file, line: line) }
        var steps = 0
        while undo.canUndo, steps < 2 * count + 10 {
            let before = canvas.drawing.strokes.count
            let name = undo.undoActionName
            undo.undo()
            steps += 1
            XCTAssertEqual(canvas.drawing.strokes.count, before - 1,
                           "\(label): undo \(steps) (\"\(name)\") takes one stroke", file: file, line: line)
        }
        XCTAssertEqual(steps, count, "\(label): one undo step per stroke", file: file, line: line)
        for _ in 0..<steps { undo.redo() }
        XCTAssertEqual(canvas.drawing.strokes.count - base, count, "\(label): redo brings every stroke back",
                       file: file, line: line)
    }
}
