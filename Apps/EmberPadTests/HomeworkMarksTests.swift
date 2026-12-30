import XCTest
import PDFKit
import PencilKit
import EmberSyncKit
@testable import EmberPad

/// EP248: the homework marks, looked at where the teacher and the class see them. Every worksheet is made up here: each
/// page has one label printed in blue, with other print beside it in green, and a mark is right when the baby pink box
/// found in the picture lies round the blue label and stays off the green. The label's box is measured on the page as it
/// shows, as the Mac measures it, so a page that is cropped or turned is checked from the picture alone.
@MainActor
final class HomeworkMarksTests: XCTestCase {
    private let a4 = CGSize(width: 595, height: 842)
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private var root: URL!
    private var defaults: UserDefaults!
    private var suiteName = ""
    private var windows: [UIWindow] = []
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ep248-\(UUID().uuidString)", isDirectory: true)
        suiteName = "EmberPadTests.EP248.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        clock = start
    }

    override func tearDown() async throws {
        windows.forEach { $0.isHidden = true }
        windows.removeAll()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: The right place

    func testAMarkLiesRoundItsLabelOnThePageTheProjectorAndTheMacsCopy() async throws {
        let sheet = try await worksheet([Page(), Page(label: CGPoint(x: 90, y: 500))])
        let session = try await open(sheet, homework: [mark(sheet, page: 0), mark(sheet, page: 1)])
        XCTAssertEqual(session.homeworkMarks.keys.sorted(), [0, 1])
        let shown = try show(session)
        for page in 0...1 { try await assertMarked(shown, page: page, "upright, page \(page + 1)") }
    }

    /// A page the PDF itself crops and turns.
    func testACroppedAndTurnedPDFPage() async throws {
        for rotation in [0, 90, 180, 270] {
            let sheet = try await worksheet([Page(crop: CGRect(x: 40, y: 60, width: 480, height: 700), rotation: rotation)], name: "turned-\(rotation)")
            let session = try await open(sheet, homework: [mark(sheet, page: 0)])
            try await assertMarked(show(session), page: 0, "cropped, /Rotate \(rotation)")
        }
    }

    /// Pages turned, moved, added and duplicated on the iPad, one after the other and all at once.
    func testPagesTurnedMovedAddedAndDuplicatedOnTheIPad() async throws {
        let sheet = try await worksheet([Page(label: CGPoint(x: 70, y: 120)), Page(label: CGPoint(x: 200, y: 600), rotation: 90), Page(printed: false)])
        var session = try await open(sheet, homework: [mark(sheet, page: 0), mark(sheet, page: 1)])
        let library = sheet.library, id = sheet.id

        for turn in 1...3 {
            session = try await library.editPages(id, .rotate("pdf-0", clockwise: true))
            try await assertMarked(show(session), page: 0, "Rotate Page \(turn * 90)")
        }
        session = try await library.editPages(id, .insert(.a4Squared, at: 0))
        XCTAssertEqual(session.homeworkMarks.keys.sorted(), [1, 2], "a page added in front moves none of them")
        session = try await library.editPages(id, .rotate("pdf-1", clockwise: false))
        session = try await library.editPages(id, .move("pdf-0", to: 3))
        XCTAssertEqual(session.homeworkMarks.keys.sorted(), [1, 3], "each goes where its page goes")
        session = try await library.editPages(id, .duplicate("pdf-1"))
        XCTAssertEqual(session.pages.pages.map(\.pdfPage), [nil, 1, 1, 2, 0])
        XCTAssertEqual(session.homeworkMarks.keys.sorted(), [1, 4], "a duplicate is an added page: it gets none")
        let shown = try show(session)
        try await assertMarked(shown, page: 1, "turned PDF page turned back, after an added page")
        try await assertMarked(shown, page: 4, "turned and moved to the end")
        for page in [0, 2, 3] { try await assertClean(shown, page: page, "page \(page + 1)") }
    }

    /// A question that goes over a page is marked where its label is printed, and nowhere on the page it goes on to.
    func testAQuestionThatRunsOntoASecondPageShowsNoMarkThere() async throws {
        let sheet = try await worksheet([Page(), Page()])
        let first = try mark(sheet, page: 0)
        let session = try await open(sheet, homework: [first, try HomeworkMark(question: first.question, page: 1, top: 40)])
        let shown = try show(session)
        try await assertMarked(shown, page: 0, "where the question starts")
        try await assertClean(shown, page: 1, "where it goes on")
    }

    /// Labels printed close together. A mark takes less room rather than touch the next label, marked or not.
    func testLabelsCloseTogetherInOneLine() async throws {
        for gap in [1.5, 2, 3, 4, 8] as [CGFloat] {
            let sheet = try await worksheet([Page(gap: gap)], name: "gap-\(gap)")
            let session = try await open(sheet, homework: [mark(sheet, page: 0)])
            try await assertMarked(show(session), page: 0, "the next label \(gap) points away")
        }
        // Both are homework: two marks, never one.
        let page = try XCTUnwrap(PDFDocument(data: pdf([Page(gap: 3)]))?.page(at: 0))
        let look = try measure(rasterised(page), page: CGRect(origin: .zero, size: a4), scale: 4)
        let one = try XCTUnwrap(look.label), other = try XCTUnwrap(look.next)
        let boxes = HomeworkMarkPlaces.boxes(for: [one, other], on: page)
        XCTAssertEqual(boxes.count, 2)
        XCTAssertTrue(boxes[0].contains(one) && boxes[1].contains(other))
        XCTAssertGreaterThanOrEqual(boxes[1].minX - boxes[0].maxX, 0.9)
        let below = other.offsetBy(dx: one.minX - other.minX, dy: other.height + 2)
        let stacked = HomeworkMarkPlaces.boxes(for: [one, below], on: page)
        XCTAssertGreaterThanOrEqual(stacked[1].minY - stacked[0].maxY, 0.9, "one above the other")
    }

    /// Where the place is not certain, nothing is drawn.
    func testNothingIsDrawnWhereThePlaceIsNotCertain() throws {
        let page = try XCTUnwrap(PDFDocument(data: pdf([Page()]))?.page(at: 0))
        let label = CGRect(x: 90, y: 100, width: 14, height: 12)
        XCTAssertEqual(HomeworkMarkPlaces.boxes(for: [label], on: page).count, 1)
        for outside in [CGRect(x: 590, y: 100, width: 14, height: 12), CGRect(x: 90, y: 838, width: 14, height: 12), CGRect(x: 700, y: 900, width: 5, height: 5)] {
            XCTAssertEqual(HomeworkMarkPlaces.boxes(for: [outside], on: page), [], "off the page as it shows: \(outside)")
        }
        let doubled = try XCTUnwrap(PDFDocument(data: rawPDF("/MediaBox [0 0 595 842] /UserUnit 2"))?.page(at: 0))
        XCTAssertEqual(HomeworkMarkPlaces.boxes(for: [label], on: doubled), [], "a page whose unit is not a point")
        let plain = try XCTUnwrap(PDFDocument(data: rawPDF("/MediaBox [0 0 595 842]"))?.page(at: 0))
        XCTAssertEqual(HomeworkMarkPlaces.boxes(for: [label], on: plain).count, 1)
    }

    // MARK: The right worksheet

    func testOnlyTheStudentCopyWithThatPaperAndThoseBytes() async throws {
        let marks = HomeworkMarks(defaults: defaults, now: { [unowned self] in clock })
        let student = try await worksheet([Page()], marks: marks)
        let teacher = try await worksheet([Page()], role: .teacher, name: "teacher", marks: marks)
        let otherPaper = try await worksheet([Page()], name: "other", paper: "synthetic/other", marks: marks)
        let newVersion = try await worksheet([Page(), Page(printed: false)], name: "new-version", marks: marks)
        XCTAssertEqual(teacher.hash, student.hash, "even the very same bytes")
        XCTAssertEqual(otherPaper.hash, student.hash)
        XCTAssertNotEqual(newVersion.hash, student.hash)
        try marks.take([instruction(student, [mark(student, page: 0)])])
        for (sheet, expected) in [(student, 1), (teacher, 0), (otherPaper, 0), (newVersion, 0)] {
            let session = try await sheet.library.open(sheet.id)
            XCTAssertEqual(session.homeworkMarks.count, expected)
        }
        let source = try SourcePath(classFolder: "Synthetic Class", relativePath: "loose.pdf")
        let loose = try await student.store.importPDF(data: student.data, source: source, pageCount: 1)
        let session = try await student.library.open(loose.id)
        XCTAssertEqual(session.homeworkMarks, [:], "a PDF the Mac did not prepare has no paper key")
    }

    // MARK: Changes while it is open

    /// The fault to look for: an old page copy with old marks. After each change, all three show the new state alone.
    func testAChangeWhileOpenReachesThePageTheProjectorAndTheMacsCopyTogether() async throws {
        let sheet = try await worksheet([Page()])
        let session = try await open(sheet, homework: [])
        let shown = try show(session)
        try await assertClean(shown, page: 0, "before there are any")

        try take(sheet, [mark(sheet, page: 0)])
        try await wait { session.homeworkMarks[0]?.count == 1 }
        XCTAssertEqual(shown.controller.student.snapshot?.homeworkMarks, session.homeworkMarks[0], "the class's page in the same turn")
        try await assertMarked(shown, page: 0, "marks came while it was open")

        let elsewhere = CGRect(x: 300, y: 700, width: 12, height: 12)
        try take(sheet, [try HomeworkMark(question: "9", page: 0, top: 700, label: HomeworkLabel(elsewhere))])
        try await wait { session.homeworkMarks[0]?.first?.contains(elsewhere) == true }
        for (surface, look) in try await looks(shown, page: 0) {
            let pink = try XCTUnwrap(look.pink, surface)
            XCTAssertTrue(pink.insetBy(dx: -0.5, dy: -0.5).contains(elsewhere) && pink.width < 24, "\(surface): only the new mark, \(pink)")
        }

        sheet.library.homeworkMarks.isHidden = true
        try await wait { session.homeworkMarks.isEmpty }
        try await assertClean(shown, page: 0, "hidden")
        XCTAssertTrue(HomeworkMarks(defaults: defaults).isHidden, "the switch is kept")
        sheet.library.homeworkMarks.isHidden = false
        try take(sheet, [mark(sheet, page: 0)])
        try await wait { session.homeworkMarks[0]?.first.map { $0.maxY < 300 } == true }
        try await assertMarked(shown, page: 0, "shown again")
    }

    /// EP152: a frozen class view keeps the picture it froze, marks and all, on the projector and in the Mac's copy.
    func testAFrozenClassViewKeepsItsMarks() async throws {
        let sheet = try await worksheet([Page()])
        let session = try await open(sheet, homework: [mark(sheet, page: 0)])
        let shown = try show(session)
        let student = shown.controller.student
        student.freezeClassView()
        sheet.library.homeworkMarks.isHidden = true
        try await wait { session.homeworkMarks.isEmpty }
        XCTAssertEqual(student.shown.snapshot?.homeworkMarks.count, 1)
        let frozen = try await paper(student)
        XCTAssertNotNil(frozen.pink)
        student.unfreezeClassView()
        XCTAssertEqual(student.shown.snapshot?.homeworkMarks, [])
        let live = try await paper(student)
        XCTAssertNil(live.pink)
    }

    /// While the Mac's next copy is made it keeps the one it has, never a page left out, and then only the new one.
    func testTheMacsCopyNeverGoesMissingWhenOnlyTheMarksChange() async throws {
        let page = try XCTUnwrap(PDFDocument(data: pdf([Page()]))?.page(at: 0))
        let cache = PresentPaperCache()
        XCTAssertNil(cache.paper(for: page))
        try await wait { cache.paper(for: page) != nil }
        let plain = try XCTUnwrap(cache.paper(for: page)).asset
        XCTAssertEqual(plain.bytes.count, PresentPaperCache.makeAsset(try XCTUnwrap(page.copy() as? PDFPage), size: a4)?.bytes.count, "with none, the paper of before")
        let boxes = [CGRect(x: 90, y: 100, width: 20, height: 16)]
        XCTAssertEqual(cache.paper(for: page, homeworkMarks: boxes)?.asset.hash, plain.hash, "until the new one is ready")
        try await wait { cache.paper(for: page, homeworkMarks: boxes)?.asset.hash != plain.hash }
        let marked = try XCTUnwrap(cache.paper(for: page, homeworkMarks: boxes)).asset
        XCTAssertNotNil(try look(at: marked).pink)
        XCTAssertEqual(cache.paper(for: page)?.asset.hash, plain.hash, "and each paper stays its own")
        XCTAssertLessThan(marked.bytes.count, 60_000, "still print, not a picture")
    }

    /// A page too large to send as a PDF goes as a picture, with its marks.
    func testAPageSentAsAPictureHasItsMarksToo() async throws {
        let data = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: a4)).pdfData { context in
            context.beginPage()
            noise(1_800).draw(in: CGRect(x: 60, y: 300, width: 480, height: 480))
        }
        let page = try XCTUnwrap(PDFDocument(data: data)?.page(at: 0))
        let box = CGRect(x: 90, y: 100, width: 20, height: 16)
        let asset = try XCTUnwrap(PresentPaperCache.makeAsset(page, size: a4, homeworkMarks: [box]))
        XCTAssertEqual(asset.kind, .jpeg)
        let pink = try XCTUnwrap(try look(at: asset).pink)
        XCTAssertTrue(pink.insetBy(dx: -1, dy: -1).contains(box) && box.insetBy(dx: -1, dy: -1).contains(pink), "\(pink)")
    }

    // MARK: The right lesson, kept

    func testTheMarksFollowTheLessonsAndOutliveTheLastOneAndTheApp() async throws {
        let url = root.appendingPathComponent("Homework/kept.json")
        let marks = HomeworkMarks(url: url, defaults: defaults, now: { [unowned self] in clock })
        let sheet = try await worksheet([Page(), Page()], marks: marks)
        try marks.take([instruction(sheet, [mark(sheet, page: 0)]), instruction(sheet, [mark(sheet, page: 1)], letter: "b", hours: 3)])
        let session = try await sheet.library.open(sheet.id)
        XCTAssertEqual(session.homeworkMarks.keys.sorted(), [0])
        clock = start.addingTimeInterval(3_600)
        marks.refresh()
        try await wait { session.homeworkMarks.keys.sorted() == [1] }
        clock = start.addingTimeInterval(40 * 86_400)
        marks.take([])
        marks.take(nil)
        marks.refresh()
        try await settle()
        XCTAssertEqual(session.homeworkMarks.keys.sorted(), [1], "the last lesson is long over and the list is empty")
        try await sheet.library.close(sheet.id)

        // The app again, on the same files.
        let relaunched = LibraryController(store: try LibraryStore(root: sheet.store.root), inbox: root.appendingPathComponent("Inbox"),
                                           homeworkMarks: HomeworkMarks(url: url, defaults: defaults, now: { [unowned self] in clock }))
        let again = try await relaunched.open(sheet.id)
        XCTAssertEqual(again.homeworkMarks.keys.sorted(), [1])
        XCTAssertFalse(url.path.hasPrefix(sheet.store.root.path), "kept outside the library")
    }

    /// A worksheet left open past a lesson's end changes by itself.
    func testTheNextLessonsMarksComeWhenThisOneEnds() async throws {
        clock = start
        let marks = HomeworkMarks(defaults: defaults, now: { [unowned self] in clock })
        let sheet = try await worksheet([Page(), Page()], marks: marks)
        let ends = start.addingTimeInterval(1)
        try marks.take([instruction(sheet, [mark(sheet, page: 0)], begins: ends.addingTimeInterval(-3_600)),
                        instruction(sheet, [mark(sheet, page: 1)], letter: "b", begins: ends)])
        let session = try await sheet.library.open(sheet.id)
        XCTAssertEqual(session.homeworkMarks.keys.sorted(), [0])
        // Only the lesson's end timer looks again: nothing else refreshes before the clock passes the end.
        clock = ends
        try await wait { session.homeworkMarks.keys.sorted() == [1] }
    }

    /// The whole way: the Mac lists homework, the iPad syncs, and a new version of the worksheet starts without the old
    /// marks. The PDF not arriving does not hold back marks for what is already here.
    func testMarksComeWithASyncAndNeverReachANewVersion() async throws {
        let marks = HomeworkMarks(defaults: defaults, now: { [unowned self] in clock })
        let store = try LibraryStore(root: root.appendingPathComponent("Library", isDirectory: true))
        let folder = LibrarySyncFolder(root: root.appendingPathComponent("Sync", isDirectory: true))
        let library = LibraryController(store: store, inbox: root.appendingPathComponent("Inbox"), syncFolder: folder, homeworkMarks: marks)
        let mac = SyntheticMac(), credential = try PairingCredential.generate()
        let sync = SyncClient(library: library, folder: folder, credential: { credential }, connect: { _ in try await mac.connect() }, defaults: defaults)
        func homework(_ entry: ManifestEntry) -> HomeworkInstruction? {
            guard entry.title == "Synthetic sheet-1" else { return nil }
            return try? HomeworkInstruction(id: "2027-01-15-1600-a", paperKey: PaperKey(rawValue: "synthetic/sheet-1"), sha256: entry.sha256,
                                            lessonStart: start, lessonEnd: start.addingTimeInterval(3_600), clearInkBefore: start,
                                            marks: [HomeworkMark(question: "1", page: 0, top: 100, label: HomeworkLabel(CGRect(x: 90, y: 100, width: 12, height: 12)))])
        }
        mac.publish([("sheet-1", 1)], generatedAt: start)
        sync.sync()
        await sync.waitUntilIdle()
        let id = try await XCTUnwrapAsync(try await store.documents().first).id
        let session = try await library.open(id)
        XCTAssertEqual(session.homeworkMarks, [:])

        mac.publish([("sheet-1", 1), ("sheet-2", 1)], generatedAt: start.addingTimeInterval(1), homework: homework)
        mac.withhold("sheet-2")
        sync.sync()
        await sync.waitUntilIdle()
        try await wait { session.homeworkMarks[0]?.count == 1 }
        mac.withhold(nil)
        let check = await sync.checkForChanges()
        XCTAssertEqual(check, .synced)
        let settled = await sync.checkForChanges()
        XCTAssertEqual(settled, .unchanged)
        try await library.close(id)

        mac.publish([("sheet-1", 2), ("sheet-2", 1)], generatedAt: start.addingTimeInterval(2))
        sync.sync()
        await sync.waitUntilIdle()
        let current = try await store.documents().filter { $0.title == "Synthetic sheet-1" && $0.status == .current }
        XCTAssertEqual(current.map(\.pageCount), [2])
        let updated = try await library.open(try XCTUnwrap(current.first).id)
        XCTAssertEqual(updated.homeworkMarks, [:], "the new version has none until the Mac lists some for it")
    }

    // MARK: Never ink, never in the PDF

    func testExportsTheBackupThumbnailsAndSavedInkAreClean() async throws {
        let sheet = try await worksheet([Page()])
        let session = try await open(sheet, homework: [mark(sheet, page: 0)])
        let shown = try show(session)
        try await assertMarked(shown, page: 0, "on the page")
        XCTAssertFalse(session.hasAnyInk)
        XCTAssertFalse(session.hasUnsavedInk)
        session.update(PKDrawing(strokes: [stroke(from: CGPoint(x: 100, y: 300), to: CGPoint(x: 400, y: 320))]), page: 0)
        try await session.flush()

        for ink in [true, false] {
            let url = try await sheet.library.exportFlattenedPDF(sheet.id, ink: ink)
            defer { FlattenedExport.discard(url) }
            XCTAssertNil(try look(at: try XCTUnwrap(PDFDocument(url: url)?.page(at: 0))).pink, "the shared PDF, ink \(ink)")
        }
        let record = try await sheet.store.document(sheet.id), pages = try await sheet.store.pageManifest(documentID: sheet.id)
        let saved = try await XCTUnwrapAsync(try await sheet.store.drawing(documentID: sheet.id, page: 0))
        XCTAssertEqual(try PKDrawing(data: saved).strokes.count, 1, "the saved ink is the stroke alone")
        let backup = try await FlattenedExport.backupRenderer(store: sheet.store)(record, pages, [0: saved])
        XCTAssertNil(try look(at: try XCTUnwrap(PDFDocument(data: backup)?.page(at: 0))).pink, "the ink backup's PDF")
        let original = try await sheet.store.originalURL(documentID: sheet.id)
        XCTAssertEqual(try Data(contentsOf: original), sheet.data)
        XCTAssertNil(try look(at: try XCTUnwrap(session.pdf.page(at: 0))).pink, "the open PDF itself")

        let thumbnails = PageThumbnailStore()
        let thumbnail = try XCTUnwrap(thumbnails.image(for: 0, in: session)?.cgImage)
        XCTAssertNil(try measure(thumbnail, page: CGRect(origin: .zero, size: a4), scale: CGFloat(thumbnail.width) / a4.width).pink, "thumbnails")
    }

    /// The eraser, the lasso, Clear Page and undo work on the page's drawing, which holds no mark; touches pass the marks by.
    func testAMarkIsNoInkTakesNoTouchAndMakesNoUndoStep() async throws {
        let sheet = try await worksheet([Page()])
        let session = try await open(sheet, homework: [mark(sheet, page: 0)])
        let shown = try show(session)
        let canvas = try XCTUnwrap(shown.controller.canvases[0])
        let overlay = try XCTUnwrap(canvas.superview?.superview as? PageOverlayView)
        let marks = try XCTUnwrap(overlay.marksView)
        XCTAssertEqual(overlay.subviews, [overlay.inkView])
        XCTAssertEqual(overlay.superview?.subviews, [marks, overlay], "on the page, under all its ink")
        XCTAssertTrue(canvas.drawing.strokes.isEmpty)
        XCTAssertFalse(shown.controller.undoManager?.canUndo ?? true)
        let box = try XCTUnwrap(session.homeworkMarks[0]?.first)
        let hit = try XCTUnwrap(shown.window.hitTest(marks.convert(CGPoint(x: box.midX, y: box.midY), to: nil), with: nil))
        XCTAssertFalse(hit === marks || hit === overlay)

        session.update(PKDrawing(strokes: [stroke(from: CGPoint(x: box.minX, y: box.midY), to: CGPoint(x: box.maxX, y: box.midY))]), page: 0)
        session.update(PKDrawing(), page: 0)
        XCTAssertEqual(session.homeworkMarks[0], [box], "ink over a mark, cleared away, leaves the mark")
        sheet.library.homeworkMarks.isHidden = true
        try await wait { overlay.marksView == nil }
        XCTAssertFalse(shown.controller.undoManager?.canUndo ?? true)
    }

    // MARK: No marks, no cost

    /// With none, no view, layer or paper differs from before; with some, a stroke draws nothing of them again.
    func testWithoutMarksNothingIsMadeAndAStrokeDrawsNoMarks() async throws {
        let sheet = try await worksheet([Page()])
        let session = try await open(sheet, homework: [])
        let shown = try show(session)
        let overlay = try XCTUnwrap(shown.controller.canvases[0]?.superview?.superview as? PageOverlayView)
        XCTAssertEqual(overlay.subviews, [overlay.inkView])
        XCTAssertEqual(overlay.superview?.subviews, [overlay])
        let projector = try project(shown.controller.student)
        XCTAssertEqual(projector.layer.sublayers?.first?.sublayers?.count, 3, "the page, its ink and the live ink")

        try take(sheet, [mark(sheet, page: 0)])
        try await wait { session.homeworkMarks[0] != nil }
        projector.update(try XCTUnwrap(shown.controller.student.snapshot), framing: .fullPage)
        projector.layoutIfNeeded()
        let onPage = try XCTUnwrap(overlay.marksView), page = (onPage.layer as? CAShapeLayer)?.path
        let onProjector = try XCTUnwrap(projector.visibleMarksLayers.first), before = onProjector.path
        let pictures = projector.cache.images.count
        let paper = PresentPaperCache()
        try await wait { !PresentController.input(from: shown.controller.student, paper: paper, ink: PresentInkCache()).pages.isEmpty }
        for n in 0..<5 {
            session.update(PKDrawing(strokes: [stroke(from: CGPoint(x: 100, y: 300), to: CGPoint(x: 300 + CGFloat(n) * 20, y: 320))]), page: 0)
            projector.update(try XCTUnwrap(shown.controller.student.snapshot), framing: .fullPage)
            projector.layoutIfNeeded()
            _ = PresentController.input(from: shown.controller.student, paper: paper, ink: PresentInkCache())
        }
        XCTAssertTrue((onPage.layer as? CAShapeLayer)?.path === page && overlay.marksView === onPage)
        XCTAssertTrue(onProjector.path === before)
        XCTAssertLessThanOrEqual(projector.cache.images.count, pictures + 5, "only the ink's pictures")
        XCTAssertEqual(paper.count, 1, "one paper, made once")
    }

    /// The Student copy in the slide-over panel shows what its own page shows.
    func testTheSlideOversStudentCopyFollows() async throws {
        let sheet = try await worksheet([Page()])
        let session = try await open(sheet, homework: [mark(sheet, page: 0)])
        let panel = CopyPagesPDFView(session: session, startPage: nil)
        let page = try XCTUnwrap(panel.document?.page(at: 0))
        let overlay = try XCTUnwrap(panel.pdfView(panel, overlayViewFor: page) as? PageOverlayView)
        XCTAssertEqual(overlay.homeworkMarks, session.homeworkMarks[0])
        sheet.library.homeworkMarks.isHidden = true
        try await wait { overlay.homeworkMarks.isEmpty }
    }

    // MARK: - Looking

    /// What one picture of a page holds, in the page's points: the pink, the blue label and the green print beside it.
    private struct Look { var pink: CGRect?, label: CGRect?, next: CGRect? }

    private func assertMarked(_ shown: Shown, page: Int, _ label: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        for (surface, look) in try await looks(shown, page: page) {
            let name = "\(label), \(surface)"
            let pink = try XCTUnwrap(look.pink, "\(name): there is a mark", file: file, line: line)
            let print = try XCTUnwrap(look.label, "\(name): the label can be read", file: file, line: line)
            XCTAssertTrue(pink.insetBy(dx: -0.7, dy: -0.7).contains(print), "\(name): \(pink) is round \(print)", file: file, line: line)
            // The box the Mac sends is 1 point taller above the letters and 2 below, and the mark's own room is added.
            XCTAssertTrue(print.insetBy(dx: -HomeworkMarkPlaces.room.width - 3.5, dy: -HomeworkMarkPlaces.room.width - 3.5).contains(pink),
                          "\(name): and not much larger, \(pink) round \(print)", file: file, line: line)
            let next = try XCTUnwrap(look.next, name, file: file, line: line)
            XCTAssertFalse(pink.intersects(next), "\(name): \(pink) stays off \(next)", file: file, line: line)
        }
    }

    private func assertClean(_ shown: Shown, page: Int, _ label: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        for (surface, look) in try await looks(shown, page: page) {
            XCTAssertNil(look.pink, "\(label), \(surface): no mark", file: file, line: line)
        }
    }

    /// Page `page` as the iPad, the projector and the Mac's copy show it.
    private func looks(_ shown: Shown, page index: Int) async throws -> [(String, Look)] {
        let controller = shown.controller, student = controller.student
        controller.goToPage(index)
        try await wait { controller.canvases[index]?.window != nil && student.snapshot?.pageIndex == index }
        try await settle()
        let page = try XCTUnwrap(shown.session.pdf.page(at: index)), size = page.displayedSize
        let onScreen = controller.pdfView.convert(controller.pdfView.convert(page.bounds(for: .cropBox), from: page), to: nil)
        let projector = try project(student)
        let fitted = MirrorGeometry.aspectFit(size, in: projector.bounds, margin: MirrorGeometry.fullPageMargin)
        let scale: CGFloat = 3
        return [
            ("the page", try measure(picture(shown.window, scale: scale), page: onScreen, scale: scale, points: size)),
            ("the projector", try measure(picture(projector.window!, scale: scale), page: fitted, scale: scale, points: size)),
            ("the Mac's copy", try await paper(student)),
        ]
    }

    private func project(_ student: StudentDisplayModel) throws -> StudentPageDrawingView {
        let view = StudentPageDrawingView(frame: CGRect(x: 0, y: 0, width: 820, height: 820))
        let window = try window(CGRect(x: 0, y: 0, width: 820, height: 820))
        window.addSubview(view)
        view.update(try XCTUnwrap(student.shown.snapshot), framing: .fullPage)
        view.layoutIfNeeded()
        return view
    }

    /// The paper Present on Mac sends for the page the class sees, once it is the one for these marks.
    private func paper(_ student: StudentDisplayModel) async throws -> Look {
        student.framing = .fullPage
        student.paused = false
        let cache = PresentPaperCache(), index = try XCTUnwrap(student.shown.snapshot).pageIndex
        var input = PresentController.input(from: student, paper: cache, ink: PresentInkCache())
        try await wait {
            input = PresentController.input(from: student, paper: cache, ink: PresentInkCache())
            return input.pages[index] != nil
        }
        return try look(at: XCTUnwrap(input.pages[index]?.asset()))
    }

    private func look(at asset: PresentAsset) throws -> Look {
        if asset.kind == .jpeg {
            let image = try XCTUnwrap(UIImage(data: asset.bytes)?.cgImage)
            return try measure(image, page: CGRect(origin: .zero, size: a4), scale: CGFloat(image.width) / a4.width)
        }
        return try look(at: try XCTUnwrap(PDFDocument(data: asset.bytes)?.page(at: 0)))
    }

    private func look(at page: PDFPage) throws -> Look {
        try measure(rasterised(page), page: CGRect(origin: .zero, size: page.displayedSize), scale: 4)
    }

    private func rasterised(_ page: PDFPage) throws -> CGImage {
        try XCTUnwrap(StudentPageDrawingView.rasterise(page, size: page.displayedSize, scale: 4))
    }

    private func picture(_ window: UIWindow, scale: CGFloat) throws -> CGImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let image = try XCTUnwrap(UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }.cgImage)
        return image
    }

    /// Finds the three colours in `image`, `scale` pixels a point, inside `page`, which shows a page `points` large.
    private func measure(_ image: CGImage, page: CGRect, scale: CGFloat, points: CGSize? = nil) throws -> Look {
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var found = [[Int]](repeating: [.max, .max, -1, -1], count: 3)
        let xs = max(0, Int(page.minX * scale))..<min(width, Int(page.maxX * scale)), ys = max(0, Int(page.minY * scale))..<min(height, Int(page.maxY * scale))
        bytes.withUnsafeBufferPointer { bytes in
            for y in ys {
                for x in xs {
                    let at = (y * width + x) * 4, r = Int(bytes[at]), g = Int(bytes[at + 1]), b = Int(bytes[at + 2])
                    let kind: Int
                    if abs(r - 255) < 12, abs(g - 205) < 12, abs(b - 220) < 12 { kind = 0 }
                    else if b > 140, r < 90, g < 90 { kind = 1 }
                    else if g > 100, r < 90, b < 90 { kind = 2 }
                    else { continue }
                    found[kind][0] = min(found[kind][0], x); found[kind][1] = min(found[kind][1], y)
                    found[kind][2] = max(found[kind][2], x); found[kind][3] = max(found[kind][3], y)
                }
            }
        }
        let toPoints = (points?.width ?? page.width) / page.width
        let boxes = found.map { box -> CGRect? in
            guard box[2] >= 0 else { return nil }
            return CGRect(x: (CGFloat(box[0]) / scale - page.minX) * toPoints, y: (CGFloat(box[1]) / scale - page.minY) * toPoints,
                          width: CGFloat(box[2] - box[0] + 1) / scale * toPoints, height: CGFloat(box[3] - box[1] + 1) / scale * toPoints)
        }
        return Look(pink: boxes[0], label: boxes[1], next: boxes[2])
    }

    // MARK: Fixtures

    /// One made-up page: a blue "(b)" at `label`, and green "(i)" `gap` points after it, both upright on the A4 page as
    /// drawn, which the PDF then crops and turns.
    private struct Page {
        var label = CGPoint(x: 90, y: 200)
        var gap: CGFloat = 6
        var crop: CGRect?
        var rotation = 0
        var printed = true
    }

    private struct Sheet { let library: LibraryController, store: LibraryStore, id: UUID, data: Data, paper: PaperKey
        var hash: ContentHash { .digest(data) } }
    private struct Shown { let controller: PDFOverlayPageController, session: DocumentSession, window: UIWindow }

    private var made: [String: Data] = [:]

    /// The same pages always give the same bytes, as one file sent to several folders does.
    private func pdf(_ pages: [Page]) throws -> Data {
        if let data = made["\(pages)"] { return data }
        let data = try draw(pages)
        made["\(pages)"] = data
        return data
    }

    private func draw(_ pages: [Page]) throws -> Data {
        let drawn = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: a4)).pdfData { context in
            for page in pages {
                context.beginPage()
                guard page.printed else { continue }
                let font = UIFont.boldSystemFont(ofSize: 12)
                func draw(_ text: String, _ color: UIColor, at x: CGFloat) -> CGRect {
                    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
                    let cg = context.cgContext
                    cg.saveGState()
                    cg.textMatrix = .identity
                    cg.translateBy(x: 0, y: page.label.y)
                    cg.scaleBy(x: 1, y: -1)
                    let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                    cg.textPosition = CGPoint(x: x - ink.minX, y: 0)
                    CTLineDraw(line, cg)
                    cg.restoreGState()
                    return CGRect(x: x, y: page.label.y - ink.maxY, width: ink.width, height: ink.height)
                }
                let label = draw("(b)", UIColor(red: 0, green: 0, blue: 1, alpha: 1), at: page.label.x)
                _ = draw("(i)", UIColor(red: 0, green: 0.55, blue: 0, alpha: 1), at: label.maxX + page.gap)
            }
        }
        let document = try XCTUnwrap(PDFDocument(data: drawn))
        for (index, page) in pages.enumerated() {
            let own = try XCTUnwrap(document.page(at: index))
            if let crop = page.crop { own.setBounds(crop, for: .cropBox) }
            own.rotation = page.rotation
        }
        return try XCTUnwrap(document.dataRepresentation())
    }

    /// A blank one-page PDF written by hand, with `page` in its page dictionary.
    private func rawPDF(_ page: String) -> Data {
        var text = "%PDF-1.7\n", offsets: [Int] = []
        for (n, object) in ["<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [3 0 R] /Count 1 >>", "<< /Type /Page /Parent 2 0 R \(page) >>"].enumerated() {
            offsets.append(text.utf8.count)
            text += "\(n + 1) 0 obj\n\(object)\nendobj\n"
        }
        let table = text.utf8.count
        text += "xref\n0 4\n0000000000 65535 f \n" + offsets.map { String(format: "%010d 00000 n \n", $0) }.joined()
        return Data((text + "trailer << /Size 4 /Root 1 0 R >>\nstartxref\n\(table)\n%%EOF").utf8)
    }

    private func noise(_ side: Int) -> UIImage {
        var random = SystemRandomNumberGenerator()
        var bytes = (0..<(side * side / 2)).flatMap { _ -> [UInt8] in withUnsafeBytes(of: random.next() as UInt64) { Array($0) } }
        for red in stride(from: 0, to: bytes.count, by: 4) { bytes[red] &= 0x7F } // never pink
        let context = CGContext(data: &bytes, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        return UIImage(cgImage: context.makeImage()!)
    }

    private func worksheet(_ pages: [Page], role: DocumentRole = .student, name: String = "sheet", paper: String = "synthetic/toy-trains",
                           marks: HomeworkMarks? = nil) async throws -> Sheet {
        let data = try pdf(pages), key = try PaperKey(rawValue: paper)
        let store = try LibraryStore(root: root.appendingPathComponent("Library-\(name)", isDirectory: true))
        let entry = try ManifestEntry(source: SourcePath(classFolder: "Synthetic Subject", relativePath: "\(name).pdf"), sha256: .digest(data),
                                      size: Int64(data.count), modifiedAt: start,
                                      publication: Publication(subject: "Synthetic Subject", paperKey: key, role: role, title: "Synthetic \(name)"))
        let record = try await store.importPDF(data: data, entry: entry, pageCount: pages.count)
        let library = LibraryController(store: store, inbox: root.appendingPathComponent("Inbox"),
                                        homeworkMarks: marks ?? HomeworkMarks(defaults: defaults, now: { [unowned self] in clock }))
        await library.refresh()
        return Sheet(library: library, store: store, id: record.id, data: data, paper: key)
    }

    /// The mark the Mac sends for the blue label on `page`: its box in the page as shown, a little taller than the letters.
    private func mark(_ sheet: Sheet, page index: Int) throws -> HomeworkMark {
        let page = try XCTUnwrap(PDFDocument(data: sheet.data)?.page(at: index))
        let label = try XCTUnwrap(try look(at: page).label)
        return try HomeworkMark(question: "\(index + 1)(b)", page: index, top: label.minY, label: HomeworkLabel(label))
    }

    private func instruction(_ sheet: Sheet, _ marks: [HomeworkMark], letter: String = "a", hours: Double = 0, begins: Date? = nil) throws -> HomeworkInstruction {
        let begins = begins ?? start.addingTimeInterval(hours * 3_600)
        return try HomeworkInstruction(id: "2027-01-15-1600-\(letter)", paperKey: sheet.paper, sha256: sheet.hash, lessonStart: begins,
                                       lessonEnd: begins.addingTimeInterval(3_600), clearInkBefore: begins, marks: marks)
    }

    private func take(_ sheet: Sheet, _ marks: [HomeworkMark]) throws {
        sheet.library.homeworkMarks.take([try instruction(sheet, marks)])
    }

    private func open(_ sheet: Sheet, homework: [HomeworkMark]) async throws -> DocumentSession {
        if !homework.isEmpty { try take(sheet, homework) }
        return try await sheet.library.open(sheet.id)
    }

    private func window(_ frame: CGRect) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.session.role == .windowApplication })
        let window = UIWindow(windowScene: scene)
        window.frame = frame
        window.overrideUserInterfaceStyle = .light
        window.isHidden = false
        windows.append(window)
        return window
    }

    private func show(_ session: DocumentSession) throws -> Shown {
        let tools = ToolState(defaults: defaults)
        tools.select(.pen)
        let student = StudentDisplayModel()
        student.paused = false
        student.opened(session.record)
        let controller = PDFOverlayPageController(session: session, student: student, tools: tools)
        let window = try window(CGRect(x: 0, y: 0, width: 820, height: 1_180))
        window.rootViewController = controller
        controller.view.layoutIfNeeded()
        return Shown(controller: controller, session: session, window: window)
    }

    private func stroke(from start: CGPoint, to end: CGPoint) -> PKStroke {
        let points = [start, end].enumerated().map { n, point in
            PKStrokePoint(location: point, timeOffset: Double(n) * 0.1, size: CGSize(width: 3, height: 3), opacity: 1, force: 1, azimuth: 0, altitude: 1.5)
        }
        return PKStroke(ink: PKInk(.pen, color: .black), path: PKStrokePath(controlPoints: points, creationDate: Date()))
    }

    private func wait(_ seconds: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line, until done: () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while try !done() {
            guard Date() < deadline else { return XCTFail("waited \(seconds) s", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(400)) }

    private func XCTUnwrapAsync<T>(_ value: T?) async throws -> T { try XCTUnwrap(value) }
}

private extension HomeworkLabel {
    init(_ box: CGRect) throws { try self.init(left: box.minX, top: max(box.minY - 1, 0), right: box.maxX, bottom: box.maxY + 2) }
}
