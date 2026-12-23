#if DEBUG
import EmberSyncKit
import PDFKit
import PencilKit
import XCTest
@testable import EmberPad

/// EP228: the class view with "New ink (beta)" on, beside the picture it shows today, at the size it really has, on every kind
/// of ink the app saves (`InkEngineSampleSet`); and how one picture follows another while the engine draws in the background.
@MainActor
final class InkEngineSurfaceTests: XCTestCase {
    private static var made: [InkEngineSampleSet.Sample]?
    private var root: URL!
    private var engine: Engine!

    /// The engine behind a queue of its own, counting what it is asked. `alter` changes what it draws; `gate` holds it back.
    private final class Engine: @unchecked Sendable {
        private let renderer: InkEngineRenderer
        private let lock = NSLock()
        private var count = 0
        var asked: Int { lock.withLock { count } }
        var alter: ((_ strokes: [InkEngineStroke]) -> [InkEngineStroke]?)?
        /// Each picture waits for one signal, when set.
        var gate: DispatchSemaphore?
        private(set) lazy var pictures = InkEnginePictureQueue { [unowned self] in draw($0, $1) }

        init() throws { renderer = try InkEngineRenderer(pixelFormat: .rgba8Unorm) }

        func draw(_ strokes: [InkEngineStroke], _ view: InkEngineRenderer.View) -> [UInt8]? {
            XCTAssertFalse(Thread.isMainThread, "the engine draws in the background")
            lock.withLock { count += 1 }
            if let gate { XCTAssertEqual(gate.wait(timeout: .now() + 20), .success) }
            guard let strokes = alter.map({ $0(strokes) }) ?? strokes else { return nil }
            return renderer.image(strokes, view: view)?.pixels
        }

        /// `drawing`'s picture, waited for.
        func image(_ drawing: PKDrawing, size: CGSize, scale: CGFloat) -> CGImage? {
            var image: CGImage??
            pictures.picture(of: drawing, size: size, scale: scale) { image = .some($0) }
            let deadline = Date().addingTimeInterval(20)
            while image == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.001)) }
            return image ?? nil
        }
    }

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ep228-\(UUID().uuidString)", isDirectory: true)
        engine = try Engine()
        set(newInk: false)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: NewInkSetting.defaultsKey)
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private func set(newInk: Bool) { UserDefaults.standard.set(newInk, forKey: NewInkSetting.defaultsKey) }

    private func samples() throws -> [InkEngineSampleSet.Sample] {
        if let made = Self.made { return made }
        let canvas = try InkEngineEraserCanvas()
        defer { canvas.close() }
        let samples = try InkEngineSampleSet(erasing: canvas).samples
        XCTAssertGreaterThanOrEqual(samples.count, 70)
        Self.made = samples
        return samples
    }

    // MARK: The look

    /// The class view on a Full HD projector, showing the whole page.
    func testTheClassViewLooksAsItDoesTodayOnTheWholePage() throws { try judgeClassView("whole page", visible: nil) }

    /// The same, showing the presenter's page zoomed in. A test of its own, so each has the time limit to itself.
    func testTheClassViewLooksAsItDoesTodayZoomedIn() throws { try judgeClassView("zoomed in", visible: CGRect(x: 0, y: 0, width: 612, height: 344)) }

    private func judgeClassView(_ name: String, visible: CGRect?) throws {
        let session = try StudentMirrorFixture.session(.student, pages: 1, root: root)
        let whole = CGRect(origin: .zero, size: StudentMirrorFixture.pageSize)
        let viewport = visible.map { StudentViewport(visibleRect: $0, pages: [.init(pageIndex: 0, frame: whole)]) }
        try judge("class view, \(name)", pageWidth: whole.width, pencilKits: { $0.contains("over and under") || $0.contains("turned 30 degrees") }) { drawing, newInk in
            self.set(newInk: newInk)
            session.update(drawing, page: 0)
            return try self.classViewInk(session, viewport: viewport)
        }
    }

    /// `draw` gives a surface's picture of a drawing with New ink on or off. The engine draws every sample but `pencilKits`,
    /// which stay today's picture.
    private func judge(_ what: String, pageWidth: CGFloat, pencilKits: (String) -> Bool, _ draw: (PKDrawing, Bool) throws -> CGImage) throws {
        var worst = (share: 0.0, name: "")
        for sample in try samples() {
            try autoreleasepool {
                let before = engine.asked, today = try draw(sample.drawing, false)
                XCTAssertEqual(engine.asked, before, "off, the engine is not asked")
                let new = try draw(sample.drawing, true)
                XCTAssertEqual(engine.asked - before, pencilKits(sample.name) ? 0 : 1, "\(what), \(sample.name): who draws it")
                XCTAssertEqual([new.width, new.height], [today.width, today.height], sample.name)
                let theirs = Self.pixels(today), ours = Self.pixels(new)
                if engine.asked == before { return XCTAssertTrue(ours == theirs, "\(what), \(sample.name): PencilKit's stays today's") }
                let look = InkEngineLook.compare(ours, theirs)
                XCTAssertGreaterThan(look.inkedPixels, 20, sample.name)
                XCTAssertLessThanOrEqual(look.share, InkEnginePassMarks.lookShare, "\(what), \(sample.name): \(look)")
                let scale = CGFloat(today.width) / pageWidth, added = Self.added(ours, theirs, width: today.width)
                XCTAssertLessThan(CGFloat(added.count), max(1, scale * scale), "\(what), \(sample.name): ink added at \(added.prefix(5))")
                let lost = try missing(from: ours, whole: theirs, sample.drawing, scale: scale, width: today.width) { try draw($0, false) }
                XCTAssertEqual(lost.strokes, [], "\(what), \(sample.name): strokes missing")
                XCTAssertGreaterThan(lost.seen, 0, sample.name)
                if look.share > worst.share { worst = (look.share, sample.name) }
            }
        }
        print(String(format: "EP228 look, %@: worst %.2f%% (%@)", what, worst.share * 100, worst.name))
    }

    /// The strokes of `drawing` that `ours` lacks. Around each one, `ours` must be nearer to today's picture of the page (`whole`) than
    /// to today's picture without that stroke, which holds for a dot or a pale fill as for a line. `today` draws those pictures;
    /// strokes well apart are left out together, to draw fewer.
    private func missing(from ours: [UInt8], whole: [UInt8], _ drawing: PKDrawing, scale: CGFloat, width: Int, today: (PKDrawing) throws -> CGImage) rethrows -> (strokes: [Int], seen: Int) {
        let strokes = Array(drawing.strokes), page = CGRect(x: 0, y: 0, width: width, height: ours.count / 4 / width)
        let areas = strokes.map { $0.renderBounds.applying(CGAffineTransform(scaleX: scale, y: scale)).insetBy(dx: -2, dy: -2).integral.intersection(page) }
        var groups: [[Int]] = []
        for n in strokes.indices where !areas[n].isEmpty {
            if let free = groups.firstIndex(where: { $0.allSatisfy { !areas[$0].intersects(areas[n]) } }) { groups[free].append(n) } else { groups.append([n]) }
        }
        var lost: [Int] = [], seen = 0
        for group in groups {
            let others = strokes.indices.filter { !group.contains($0) }.map { strokes[$0] }
            // With no ink left the page is clear; the class view then keeps no picture of the page's size.
            let without = others.isEmpty ? [UInt8](repeating: 0, count: whole.count) : Self.pixels(try today(PKDrawing(strokes: others)))
            for n in group {
                var with = 0, less = 0, shows = false
                for y in Int(areas[n].minY)..<Int(areas[n].maxY) {
                    for i in ((y * width + Int(areas[n].minX)) * 4)..<((y * width + Int(areas[n].maxX)) * 4) where whole[i] != without[i] {
                        shows = true
                        with += abs(Int(ours[i]) - Int(whole[i]))
                        less += abs(Int(ours[i]) - Int(without[i]))
                    }
                }
                if shows { seen += 1 }
                if shows, with >= less { lost.append(n) }
            }
        }
        return (lost.sorted(), seen)
    }

    /// How strong the ink of each of `pixels` is: its alpha less its palest colour. A plain loop, because CI builds the tests
    /// unoptimised, where `stride` and `map` took most of the look tests' time.
    private static func ink(_ pixels: [UInt8]) -> [UInt8] {
        let count = pixels.count / 4
        return [UInt8](unsafeUninitializedCapacity: count) { ink, made in
            pixels.withUnsafeBufferPointer { pixels in
                guard let from = pixels.baseAddress, let to = ink.baseAddress else { return }
                var at = 0
                while at < count {
                    let pixel = from + at * 4, alpha = pixel[3]
                    var least = alpha
                    if pixel[0] < least { least = pixel[0] }
                    if pixel[1] < least { least = pixel[1] }
                    if pixel[2] < least { least = pixel[2] }
                    to[at] = alpha - least
                    at += 1
                }
            }
            made = count
        }
    }

    /// Pixels where `ours` has at least half the page's strongest ink and today's picture has less than a quarter of that, there
    /// and in every pixel beside it. Ink added, such as a piece the eraser took away, is a square point of these or more; the
    /// two shape a stroke's very start a little differently, which can leave one.
    private static func added(_ ours: [UInt8], _ theirs: [UInt8], width: Int) -> [CGPoint] {
        let ours = ink(ours), theirs = ink(theirs), count = ours.count, height = count / width
        var added: [CGPoint] = []
        // Plain loops over the pixels, for the same reason as in `ink(_:)`.
        ours.withUnsafeBufferPointer { ours in
            theirs.withUnsafeBufferPointer { theirs in
                guard let ours = ours.baseAddress, let theirs = theirs.baseAddress else { return }
                var strongest: UInt8 = 0, at = 0
                while at < count { if theirs[at] > strongest { strongest = theirs[at] }; at += 1 }
                let least = UInt8(max(1, Int(strongest) / 2))
                at = 0
                while at < count {
                    if ours[at] >= least {
                        let x = at % width, y = at / width
                        var near: UInt8 = 0
                        for row in max(0, y - 1)...min(height - 1, y + 1) { for column in max(0, x - 1)...min(width - 1, x + 1) { near = max(near, theirs[row * width + column]) } }
                        if Int(near) * 4 < Int(ours[at]) { added.append(CGPoint(x: x, y: y)) }
                    }
                    at += 1
                }
            }
        }
        return added
    }

    /// The two checks notice any one stroke the engine leaves out, down to a dot or a fill, and a cut it does not make.
    func testAMissingStrokeAndAnUncutOneAreNoticed() throws {
        let size = CGSize(width: 612, height: 792), scale: CGFloat = 2
        for name in ["pen thin 000000", "shapes, filled 000000"] {
            let drawing = try XCTUnwrap(samples().first { $0.name == name }).drawing
            func today(_ drawing: PKDrawing) throws -> CGImage { try XCTUnwrap(InkEngineLook.pencilKitImage(drawing, rect: CGRect(origin: .zero, size: size), scale: scale)) }
            let whole = Self.pixels(try today(drawing))
            for n in drawing.strokes.indices {
                engine.alter = { strokes in strokes.enumerated().filter { $0.offset != n }.map(\.element) }
                let image = try XCTUnwrap(engine.image(drawing, size: size, scale: scale))
                let lost = try missing(from: Self.pixels(image), whole: whole, drawing, scale: scale, width: image.width, today: today)
                XCTAssertEqual(lost.strokes, [n], name)
            }
        }
        engine.alter = nil
        let canvas = try InkEngineEraserCanvas()
        defer { canvas.close() }
        let line = InkEngineSynthetic.highlightStroke(from: CGPoint(x: 20, y: 60), to: CGPoint(x: 180, y: 60), width: 8, color: .emberHighlighterYellow, date: Date())
        let cut = canvas.erase([line], along: [[CGPoint(x: 100, y: 30), CGPoint(x: 101, y: 90)]], width: 8)
        XCTAssertEqual(cut.count, 2)
        let theirs = try XCTUnwrap(InkEngineLook.pencilKitImage(PKDrawing(strokes: cut), rect: CGRect(origin: .zero, size: size), scale: scale))
        for (strokes, whole) in [(cut, false), ([line], true)] {
            let ours = Self.pixels(try XCTUnwrap(engine.image(PKDrawing(strokes: strokes), size: size, scale: scale)))
            XCTAssertEqual(CGFloat(Self.added(ours, Self.pixels(theirs), width: theirs.width).count) >= scale * scale, whole)
        }
    }

    // MARK: What PencilKit still draws

    /// Highlights next to each other that meet, unless the eraser cut them from one stroke, and a page made smaller.
    func testWhichPagesStayPencilKits() throws {
        func line(_ type: PKInk.InkType, y: CGFloat) -> PKStroke {
            let points = (0...20).map { PKStrokePoint(location: CGPoint(x: 20 + CGFloat($0) * 8, y: y), timeOffset: Double($0) / 100, size: CGSize(width: 6, height: 6), opacity: 1, force: 1, azimuth: 0.6, altitude: 1) }
            return PKStroke(ink: PKInk(type, color: .black), path: PKStrokePath(controlPoints: points, creationDate: Date(timeIntervalSince1970: 0)))
        }
        func draws(_ strokes: [PKStroke], _ scale: CGFloat = 2) -> Bool { InkEnginePicture.draws(strokes, scale: scale) }
        XCTAssertTrue(draws([line(.marker, y: 20), line(.pen, y: 22), line(.marker, y: 24)]), "ink between them keeps highlights apart")
        XCTAssertTrue(draws([line(.marker, y: 20), line(.marker, y: 90)]))
        let lines = (0..<4).map { InkEngineSynthetic.highlightStroke(from: CGPoint(x: 10, y: 26 + CGFloat($0) * 34), to: CGPoint(x: 150, y: 27 + CGFloat($0) * 34), width: 19.6, color: .emberHighlighterYellow, date: Date()) }
        XCTAssertTrue(draws(lines), "lines highlighted one under another")
        XCTAssertFalse(draws([line(.marker, y: 20), line(.marker, y: 22)]))
        XCTAssertFalse(draws([line(.pen, y: 20), line(.marker, y: 20), line(.marker, y: 90), line(.marker, y: 22), line(.pen, y: 60)]))
        XCTAssertFalse(draws([line(.pen, y: 20), line(.crayon, y: 60)]), "ink the engine does not know")

        let canvas = try InkEngineEraserCanvas()
        defer { canvas.close() }
        let cut = canvas.erase([line(.marker, y: 60)], along: [[CGPoint(x: 100, y: 30), CGPoint(x: 101, y: 90)]], width: 8)
        XCTAssertEqual(cut.count, 2)
        XCTAssertTrue(draws(cut), "two pieces of one highlight")

        XCTAssertTrue(draws([line(.pen, y: 20)], 1))
        XCTAssertFalse(draws([line(.pen, y: 20)], 0.5), "a page smaller than itself")
    }

    /// Ink the engine does not know, highlights that cross and a GPU that gives nothing each leave today's picture, pixel for pixel.
    func testWhatTheEngineCannotDrawIsTodaysPicture() throws {
        let session = try StudentMirrorFixture.session(.student, pages: 1, root: root)
        let known = PKDrawing(strokes: InkEngineSynthetic.page(strokes: 60, size: StudentMirrorFixture.pageSize))
        func highlight(_ from: CGPoint, _ to: CGPoint) -> PKStroke { InkEngineSynthetic.highlightStroke(from: from, to: to, width: 14, color: .emberHighlighterYellow, date: Date()) }
        let crossing = PKDrawing(strokes: Array(known.strokes) + [highlight(CGPoint(x: 30, y: 60), CGPoint(x: 170, y: 62)), highlight(CGPoint(x: 80, y: 20), CGPoint(x: 82, y: 120))])
        var strange = known
        strange.strokes[3].transform = CGAffineTransform(scaleX: 1.3, y: 0.8)
        func picture(_ drawing: PKDrawing, newInk: Bool) throws -> [UInt8] {
            set(newInk: newInk)
            session.update(drawing, page: 0)
            return Self.pixels(try classViewInk(session, viewport: nil))
        }
        let today = try picture(known, newInk: false)
        XCTAssertFalse(try picture(known, newInk: true) == today, "the engine draws what it can")
        XCTAssertTrue(try picture(strange, newInk: true) == picture(strange, newInk: false), "unknown ink")
        XCTAssertTrue(try picture(crossing, newInk: true) == picture(crossing, newInk: false), "highlights that cross")
        engine.alter = { _ in nil }
        XCTAssertTrue(try picture(known, newInk: true) == today, "the GPU refuses")
    }

    // MARK: The switch

    /// Off asks nothing of the engine and is today's picture at once; on, a page's first picture is today's too and only its next
    /// is the engine's. Neither changes the ink.
    func testTheSwitchAndAPagesFirstPicture() throws {
        let session = try StudentMirrorFixture.session(.student, pages: 1, root: root), strokes = InkEngineSynthetic.page(strokes: 60, size: StudentMirrorFixture.pageSize)
        session.update(PKDrawing(strokes: strokes), page: 0)
        let saved = session.drawing(on: 0).dataRepresentation(), revision = session.inkRevision(on: 0)
        let old = classView()
        try show(session, in: old)
        XCTAssertTrue(old.showsNewestInk)
        let today = try Self.pixels(ink(in: old))
        set(newInk: true)
        let view = classView()
        try show(session, in: view)
        XCTAssertTrue(view.showsNewestInk, "a first picture is there at once")
        XCTAssertTrue(try Self.pixels(ink(in: view)) == today)
        XCTAssertEqual(engine.asked, 0)

        // Switched on while a page shows: it stays until the engine's picture is ready, and that is then kept.
        try show(session, in: old, again: true)
        XCTAssertTrue(try Self.pixels(ink(in: old)) == today)
        try settle(old)
        XCTAssertEqual(engine.asked, 1)
        XCTAssertFalse(try Self.pixels(ink(in: old)) == today)
        try show(session, in: old, again: true)
        XCTAssertTrue(old.showsNewestInk)
        XCTAssertEqual(engine.asked, 1)
        XCTAssertEqual(session.drawing(on: 0).dataRepresentation(), saved)
        XCTAssertEqual(session.inkRevision(on: 0), revision)

        // Switched off while the engine draws: today's picture at once, and the engine's is dropped when it comes.
        engine.gate = DispatchSemaphore(value: 0)
        session.update(PKDrawing(strokes: strokes + strokes.prefix(1)), page: 0)
        try show(session, in: old)
        XCTAssertFalse(old.showsNewestInk)
        set(newInk: false)
        session.update(PKDrawing(strokes: strokes), page: 0)
        try show(session, in: old)
        XCTAssertTrue(old.showsNewestInk)
        XCTAssertTrue(try Self.pixels(ink(in: old)) == today)
        engine.gate?.signal()
        pump(0.3)
        XCTAssertTrue(try Self.pixels(ink(in: old)) == today)
    }

    // MARK: From one picture to the next

    /// A stroke is on the class view the whole time: its live copy stays until the picture that holds it is shown, and leaves in
    /// that same layout. The page's older ink never leaves.
    func testAStrokeAndThePagesInkStayWhileTheNextPictureIsDrawn() throws {
        set(newInk: true)
        let session = try StudentMirrorFixture.session(.student, pages: 1, root: root), model = StudentDisplayModel(), view = classView()
        let strokes = InkEngineSynthetic.page(strokes: 20, size: StudentMirrorFixture.pageSize)
        session.update(PKDrawing(strokes: strokes), page: 0)
        func publish() throws {
            model.publish(session: session, pageIndex: 0, canvasSize: StudentMirrorFixture.pageSize)
            view.update(try XCTUnwrap(model.snapshot), framing: .fullPage, liveInk: model.liveInk)
            view.layoutIfNeeded()
        }
        try publish()
        let before = try ink(in: view), style = try XCTUnwrap(LiveInkStyle(tool: PKInkingTool(.pen, color: .black, width: 3)))
        engine.gate = DispatchSemaphore(value: 0)
        for n in 1...3 {
            model.beginLiveStroke(session: session, pageIndex: 0, style: style, points: [CGPoint(x: 40, y: 700 + 10 * n), CGPoint(x: 200, y: 700 + 10 * n)])
            model.endLiveStroke(session: session, points: [])
            try publish()
            XCTAssertEqual(view.visibleLiveStrokeLayers.count, n, "written, not saved yet")
            session.update(PKDrawing(strokes: strokes + strokes.prefix(n)), page: 0)
            try publish()
            XCTAssertNil(model.liveInk, "the model has let go of it")
            XCTAssertEqual(view.visibleLiveStrokeLayers.count, n, "the class still sees it")
            XCTAssertTrue(try ink(in: view) === before, "and the page's ink")
            pump(0.05)
        }
        // The first picture holds stroke 1; strokes 2 and 3 wait for the next, which is of the newest ink.
        engine.gate?.signal()
        try wait("the first picture", in: view) { try ink(in: view) !== before }
        XCTAssertEqual(view.visibleLiveStrokeLayers.count, 2)
        engine.gate?.signal()
        try settle(view)
        XCTAssertEqual(view.visibleLiveStrokeLayers.count, 0)
        XCTAssertEqual(engine.asked, 2, "the ink between was never drawn")
        XCTAssertEqual(newestKey(view)?.revision, session.inkRevision(on: 0))
    }

    /// An undo leaves the class view with the next picture, and a stroke the model drops for no new ink (a palm) leaves at once.
    func testUndoneInkAndADroppedStrokeLeave() throws {
        set(newInk: true)
        let session = try StudentMirrorFixture.session(.student, pages: 1, root: root), model = StudentDisplayModel(), view = classView()
        let strokes = InkEngineSynthetic.page(strokes: 20, size: StudentMirrorFixture.pageSize)
        session.update(PKDrawing(strokes: strokes), page: 0)
        try show(session, in: view)
        session.update(PKDrawing(strokes: strokes.dropLast()), page: 0)
        try show(session, in: view)
        try settle(view)
        let size = StudentMirrorFixture.pageSize, shown = try ink(in: view)
        let expected = try XCTUnwrap(engine.image(PKDrawing(strokes: strokes.dropLast()), size: size, scale: CGFloat(shown.width) / size.width))
        XCTAssertTrue(Self.pixels(shown) == Self.pixels(expected))
        session.update(PKDrawing(), page: 0)
        try show(session, in: view)
        XCTAssertTrue(view.showsNewestInk, "the last ink leaves at once")
        XCTAssertEqual(try ink(in: view).width, 1)

        model.publish(session: session, pageIndex: 0, canvasSize: size)
        model.beginLiveStroke(session: session, pageIndex: 0, style: try XCTUnwrap(LiveInkStyle(tool: PKInkingTool(.pen, color: .black, width: 3))), points: [CGPoint(x: 40, y: 40), CGPoint(x: 90, y: 40)])
        view.update(try XCTUnwrap(model.snapshot), framing: .fullPage, liveInk: model.liveInk)
        view.layoutIfNeeded()
        XCTAssertEqual(view.visibleLiveStrokeLayers.count, 1)
        view.update(try XCTUnwrap(model.snapshot), framing: .fullPage, liveInk: nil)
        XCTAssertEqual(view.visibleLiveStrokeLayers.count, 0)
    }

    /// A picture that comes after the class has moved on is dropped: one older than what the page shows by then, and one of a
    /// worksheet that has closed.
    func testALatePictureIsDropped() throws {
        set(newInk: true)
        let session = try StudentMirrorFixture.session(.student, pages: 4, root: root), view = classView()
        let strokes = InkEngineSynthetic.page(strokes: 20, size: StudentMirrorFixture.pageSize)
        for page in 0..<4 { session.update(PKDrawing(strokes: strokes), page: page) }
        try show(session, in: view)
        engine.gate = DispatchSemaphore(value: 0)
        session.update(PKDrawing(strokes: strokes.dropLast()), page: 0)
        try show(session, in: view)
        XCTAssertFalse(view.showsNewestInk)
        // Away until the page is forgotten, and back to newer ink, which is a first picture again.
        for page in 1..<4 { try show(session, page: page, in: view) }
        session.update(PKDrawing(strokes: strokes.dropLast(2)), page: 0)
        try show(session, in: view)
        XCTAssertTrue(view.showsNewestInk)
        let newest = try ink(in: view)
        engine.gate?.signal()
        pump(0.3)
        view.layoutIfNeeded()
        XCTAssertTrue(try ink(in: view) === newest)

        session.update(PKDrawing(strokes: strokes), page: 0)
        try show(session, in: view)
        XCTAssertFalse(view.showsNewestInk)
        let other = try StudentMirrorFixture.session(.student, pages: 1, root: root.appendingPathComponent("other"))
        try show(other, in: view)
        engine.gate?.signal()
        pump(0.3)
        view.layoutIfNeeded()
        XCTAssertTrue(view.showsNewestInk)
        XCTAssertEqual(try ink(in: view).width, 1, "the other worksheet is blank")
    }

    // MARK: Helpers

    private func classView() -> StudentPageDrawingView {
        let view = StudentPageDrawingView(frame: CGRect(origin: .zero, size: StressGate.projector))
        view.traitOverrides.displayScale = 1
        view.inkPictures = engine.pictures
        return view
    }

    /// Lays `page` out as it is now. `again` lays it out though nothing in it changed.
    private func show(_ session: DocumentSession, page: Int = 0, viewport: StudentViewport? = nil, in view: StudentPageDrawingView, again: Bool = false) throws {
        view.update(try StudentPageSnapshot(session: session, pageIndex: page, canvasSize: StudentMirrorFixture.pageSize, viewport: viewport),
                    framing: viewport == nil ? .fullPage : .presenterPage)
        if again { view.setNeedsLayout() }
        view.updateTraitsIfNeeded()
        view.layoutIfNeeded()
    }

    private func pump(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func wait(_ what: String, in view: StudentPageDrawingView, until done: () throws -> Bool) throws {
        let deadline = Date().addingTimeInterval(20)
        while try !done() {
            guard Date() < deadline else { return XCTFail("\(what) never came") }
            pump(0.002)
            view.layoutIfNeeded()
        }
    }

    private func settle(_ view: StudentPageDrawingView) throws { try wait("the newest ink", in: view) { view.showsNewestInk } }

    /// The newest ink kept of the page laid out first.
    private func newestKey(_ view: StudentPageDrawingView) -> (revision: UInt64, image: CGImage)? {
        guard let page = view.shownPageIndexes.first else { return nil }
        return view.cache.images.compactMap { key, image -> (revision: UInt64, image: CGImage)? in
            guard key.pageIndex == page, case .ink(_, let revision, _) = key.kind else { return nil }
            return (revision, image)
        }.max { $0.revision < $1.revision }
    }

    private func ink(in view: StudentPageDrawingView) throws -> CGImage { try XCTUnwrap(newestKey(view)).image }

    /// The ink picture the class view lays over page 0. With New ink on the page shows other ink first: a first picture is
    /// PencilKit's.
    private func classViewInk(_ session: DocumentSession, viewport: StudentViewport?) throws -> CGImage {
        let view = classView()
        if NewInkSetting.isOn() {
            let drawing = session.drawing(on: 0)
            session.update(PKDrawing(strokes: InkEngineSynthetic.page(strokes: 2, size: StudentMirrorFixture.pageSize)), page: 0)
            try show(session, viewport: viewport, in: view)
            session.update(drawing, page: 0)
        }
        try show(session, viewport: viewport, in: view)
        try settle(view)
        return try ink(in: view)
    }

    /// `image` as RGBA8 premultiplied pixels, rows top down.
    private static func pixels(_ image: CGImage) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        pixels.withUnsafeMutableBytes { raw in
            let context = CGContext(data: raw.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.interpolationQuality = .none
            context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return pixels
    }
}
#endif
