import XCTest
import PDFKit
import PencilKit
@testable import EmberPad
import EmberSyncKit

/// EP154: a worksheet keeps GoodNotes' zoom. It fits its A4 notes to the width of the view, and paper the teacher adds
/// never changes that: the notes stay the size they were, an A3 page shows larger, centred, and scrolls sideways, and
/// the same pen draws the same line on screen on every page. Before, PDFKit fitted the widest page, so one added A3
/// page shrank the whole worksheet and its ink to 72%. Synthetic PDFs only.
@MainActor
final class WorksheetZoomTests: XCTestCase {
    private var roots: [URL] = []
    private var windows: [UIWindow] = []
    private var suites: [String] = []

    override func tearDown() {
        windows.forEach { $0.isHidden = true }
        windows = []
        roots.forEach { try? FileManager.default.removeItem(at: $0) }
        roots = []
        suites.forEach { UserDefaults().removePersistentDomain(forName: $0) }
        suites = []
        super.tearDown()
    }

    /// The scale that fits an A4 page, with PDFView's 24 pt margins either side, to a view `width` points wide: what
    /// PDFKit fits a worksheet of A4 notes alone at.
    private static func notesFit(_ width: CGFloat) -> CGFloat { width / (595 + 24 + 24) }

    private static let portrait = CGSize(width: 820, height: 1180)
    private static let landscape = CGSize(width: 1180, height: 820)
    /// The narrow side of a split view.
    private static let split = CGSize(width: 400, height: 1180)
    private static let a5 = PaperTemplate(kind: .ruled, size: .a5)
    private static let a3Landscape = PaperTemplate(kind: .squared, size: .a3, orientation: .landscape)

    // MARK: Layout

    func testAddedPaperLeavesTheA4NotesTheSameSizeOnScreen() throws {
        let notesOnly = try host([.pdf(0), .pdf(1)])
        let notesWidth = shown(0, in: notesOnly.controller).width
        XCTAssertGreaterThan(notesWidth, 700, "an A4 page fills the width of an 820 pt iPad, as before")
        for added in [PaperTemplate.a3Squared, Self.a3Landscape, Self.a5] {
            let worksheet = try host([.pdf(0), .pdf(1), .template(added)])
            let view = worksheet.controller.pdfView
            XCTAssertEqual(shown(0, in: worksheet.controller).width, notesWidth, accuracy: 0.01,
                           "adding \(added.size) \(added.orientation) paper leaves the A4 notes the size they were")
            XCTAssertEqual(shown(0, in: worksheet.controller).midX, view.bounds.midX, accuracy: 1, "the notes stay centred")
            let paper = shown(2, in: worksheet.controller)
            XCTAssertEqual(paper.width / notesWidth, added.pageSize.width / 595, accuracy: 0.001,
                           "\(added.size) \(added.orientation) paper shows at the notes' scale")
            XCTAssertEqual(paper.midX, view.bounds.midX, accuracy: 1, "the added page is centred under the notes")
        }
    }

    func testAnA3PageWiderThanTheViewScrollsSideways() throws {
        let worksheet = try host([.pdf(0), .pdf(1), .template(.a3Squared)])
        worksheet.controller.goToPage(2)
        PencilStroke.turn(0.3)
        let scrollView = try XCTUnwrap(Self.firstScrollView(in: worksheet.controller.pdfView))
        let paper = shown(2, in: worksheet.controller)
        XCTAssertGreaterThan(paper.width, worksheet.controller.pdfView.bounds.width, "the A3 page is wider than the iPad")
        XCTAssertLessThan(paper.minX, 0, "it overflows on the left")
        XCTAssertGreaterThan(paper.maxX, worksheet.controller.pdfView.bounds.maxX, "and on the right")
        XCTAssertGreaterThan(scrollView.contentSize.width, scrollView.bounds.width, "so the worksheet pans sideways")
        let wholePage = min(worksheet.controller.pdfView.bounds.width / (842 + 48), worksheet.controller.pdfView.bounds.height / (1191 + 16))
        XCTAssertLessThanOrEqual(worksheet.controller.pdfView.minScaleFactor, wholePage, "a pinch out shows the whole A3 page")
    }

    func testTheNotesFitTracksRotationUntilTheTeacherZooms() throws {
        let worksheet = try host([.pdf(0), .pdf(1), .template(.a3Squared)])
        let controller = worksheet.controller
        let portraitWidth = shown(0, in: controller).width
        rotate(worksheet.window, to: Self.landscape)
        let landscapeWidth = shown(0, in: controller).width
        XCTAssertEqual(portraitWidth, 595 * Self.notesFit(820), accuracy: 0.01, "upright, the A4 notes fit the width")
        XCTAssertEqual(landscapeWidth, 595 * Self.notesFit(1180), accuracy: 0.01,
                       "turned to landscape, the A4 notes fit its width, not the A3 page's")
        XCTAssertEqual(shown(0, in: controller).midX, controller.pdfView.bounds.midX, accuracy: 1, "and stay centred")
        let fitted = controller.pdfView.scaleFactor
        controller.pdfView.scaleFactor = fitted * 1.5
        PencilStroke.turn(0.3)
        rotate(worksheet.window, to: Self.portrait)
        XCTAssertEqual(controller.pdfView.scaleFactor, fitted * 1.5, accuracy: 0.001, "a zoom the teacher chose stays when the iPad turns")
    }

    // MARK: How far it zooms in (EP254)

    func testTheFurthestScaleIsAMultipleOfTheFitAndNeverLessThanPDFKits() {
        XCTAssertEqual(WorksheetZoom.furthestScale(fit: 1.25, standard: 5), 1.25 * WorksheetZoom.furthestZoom)
        XCTAssertEqual(WorksheetZoom.furthestScale(fit: 0.1, standard: 5), 5, "a sheet shown very small keeps PDFKit's limit")
    }

    /// Every kind of sheet zooms in to the same multiple of its fit, upright, on its side and in a split view, never
    /// less than PDFKit let it; and a sheet left at the limit is at the limit after the iPad turns, not past it.
    func testEverySheetZoomsInEquallyFarHoweverTheIPadIsHeld() throws {
        // PDFKit's own limit for a worksheet, before EP254.
        let standard: CGFloat = 5
        let a4 = CGSize(width: 595, height: 842), a3 = CGSize(width: 842, height: 1191)
        let a4Landscape = CGSize(width: 842, height: 595)
        let two: [PageEntry] = [.pdf(0), .pdf(1)]
        let sheets: [(name: String, entries: [PageEntry], data: Data, role: DocumentRole)] = [
            ("A4 notes", two, Self.notesPDF(), .student),
            ("A4 notes and added A3 paper", two + [.template(.a3Squared)], Self.notesPDF(), .student),
            ("A4 landscape", two, Self.notesPDF([a4Landscape, a4Landscape]), .student),
            ("A3", two, Self.notesPDF([a3, a3]), .student),
            ("A4 and A3 in one PDF", two, Self.notesPDF([a4, a3]), .student),
            ("blank A3 squared", [.pdf(0)], PaperTemplateRenderer.pdfData(for: .a3Squared), .student),
            ("Teacher copy", two, Self.notesPDF(), .teacher),
        ]
        for sheet in sheets {
            let worksheet = try host(sheet.entries, data: sheet.data, role: sheet.role)
            let view = worksheet.controller.pdfView
            for size in [Self.portrait, Self.landscape, Self.split, Self.portrait, Self.split] {
                let was = view.scaleFactor
                if view.bounds.size != size { rotate(worksheet.window, to: size) }
                let label = "\(sheet.name), \(Int(size.width)) x \(Int(size.height))"
                let fit = try XCTUnwrap(worksheet.controller.notesFit)
                let furthest = max(fit * WorksheetZoom.furthestZoom, standard)
                XCTAssertEqual(view.maxScaleFactor, furthest, accuracy: 0.001, "\(label): the limit follows the fit")
                XCTAssertGreaterThanOrEqual(view.maxScaleFactor, standard, "\(label): never less than before")
                XCTAssertLessThanOrEqual(view.scaleFactor, furthest + 0.001, "\(label): not left past the limit")
                if was > furthest { XCTAssertEqual(view.scaleFactor, furthest, accuracy: 0.001, "\(label): still at the limit") }
                view.scaleFactor = furthest
                PencilStroke.turn(0.3)
                XCTAssertEqual(view.scaleFactor, furthest, accuracy: 0.001, "\(label): it zooms to the limit")
            }
            worksheet.window.isHidden = true
        }
    }

    func testAWorksheetLeftAtTheFurthestZoomReopensThere() throws {
        let store = ReadingPositions(defaults: try defaults())
        let entries: [PageEntry] = [.pdf(0), .pdf(1)]
        let first = try host(entries, positions: store)
        let view = first.controller.pdfView
        view.scaleFactor = view.maxScaleFactor
        PencilStroke.turn(0.3)
        view.go(to: PDFDestination(page: try XCTUnwrap(first.session.pdf.page(at: 1)), at: CGPoint(x: 200, y: 500)))
        PencilStroke.turn(0.3)
        first.controller.saveReadingPosition()
        let left = try XCTUnwrap(store.position(for: first.session.record.id))
        XCTAssertEqual(left.page, 1)
        XCTAssertEqual(left.zoom, Double(WorksheetZoom.furthestZoom), accuracy: 0.001)
        first.window.isHidden = true

        // As it was, then with an A3 page added (an edit reopens the worksheet), then with the iPad on its side.
        for (label, pages, size) in [("as it was", entries, Self.portrait),
                                     ("with an A3 page added", entries + [.template(.a3Squared)], Self.portrait),
                                     ("on its side", entries, Self.landscape)] {
            store.save(left, for: first.session.record.id)
            let again = try host(pages, size: size, record: first.session.record, positions: store)
            let fit = try XCTUnwrap(again.controller.notesFit)
            XCTAssertEqual(again.controller.pdfView.scaleFactor / fit, WorksheetZoom.furthestZoom, accuracy: 0.001,
                           "\(label): back at the furthest zoom")
            let place = try XCTUnwrap(ReadingPosition.capture(from: again.controller.pdfView, notesFit: fit))
            XCTAssertEqual(place.page, left.page, "\(label): on the page it was left on")
            XCTAssertEqual(place.y, left.y, accuracy: 2, "\(label): at the height it was left at")
            if size == Self.portrait { XCTAssertEqual(place.x, left.x, accuracy: 2, "\(label): at the side it was left at") }
            again.window.isHidden = true
        }
    }

    /// The Pencil's line is on the page under where it was drawn, on an A4 and an A3 page at the furthest zoom, where
    /// the ink is drawn at its cap and magnified the rest of the way.
    func testAStrokeAtTheFurthestZoomLandsWhereThePencilWas() throws {
        let worksheet = try host([.pdf(0), .pdf(1), .template(.a3Squared)])
        let view = worksheet.controller.pdfView
        view.scaleFactor = view.maxScaleFactor
        PencilStroke.turn(0.3)
        for index in [0, 2] {
            let line = try writeLine(page: index, in: worksheet)
            XCTAssertEqual(view.scaleFactor, view.maxScaleFactor, accuracy: 0.001, "still at the limit")
            XCTAssertEqual(line.canvas.zoomScale, PageInkView.maximumInkScale, accuracy: 0.001,
                           "page \(index): the ink is drawn at its cap")
            // Read off the screen: PencilKit's `renderBounds` is rounded out to whole page points, so at this zoom
            // its middle is up to 5 points of screen off the line it holds.
            let ink = try XCTUnwrap(Self.darkBox(in: worksheet.window, around: CGRect(x: line.start.x - 20, y: line.start.y - 40,
                                                                                      width: line.end.x - line.start.x + 40, height: 80)),
                                    "page \(index): the line shows")
            XCTAssertEqual(ink.midY, line.start.y, accuracy: 3, "page \(index): level with the Pencil")
            XCTAssertEqual(ink.midX, (line.start.x + line.end.x) / 2, accuracy: 8,
                           "page \(index): along the Pencil's path")
        }
    }

    /// What Present sends the Mac at the furthest zoom is exactly what the iPad shows.
    func testTheClassViewFollowsToTheFurthestZoom() throws {
        let worksheet = try host([.pdf(0), .pdf(1)])
        let view = worksheet.controller.pdfView
        view.scaleFactor = view.maxScaleFactor
        PencilStroke.turn(0.3)
        view.go(to: PDFDestination(page: try XCTUnwrap(worksheet.session.pdf.page(at: 1)), at: CGPoint(x: 200, y: 500)))
        PencilStroke.turn(0.5)
        let snapshot = try XCTUnwrap(worksheet.controller.student.snapshot)
        XCTAssertEqual(snapshot.slices.map(\.pageIndex), [1], "only the page on screen")
        let visible = try XCTUnwrap(snapshot.visibleRect)
        let paper = shown(1, in: worksheet.controller)
        XCTAssertEqual(visible.width, view.bounds.width / view.scaleFactor, accuracy: 0.05)
        XCTAssertEqual(visible.height, view.bounds.height / view.scaleFactor, accuracy: 0.05)
        XCTAssertEqual(visible.minX, -paper.minX / view.scaleFactor, accuracy: 0.05)
        XCTAssertEqual(visible.minY, -paper.minY / view.scaleFactor, accuracy: 0.05)
    }

    /// Zooming a page full of ink to the limit, again and again, stays within what a whole lesson may add (EP160).
    func testAPageFullOfInkAtTheFurthestZoomKeepsMemoryBounded() throws {
        let paper: [(name: String, size: CGSize, data: Data)] = [
            ("A3", PaperTemplate.a3Squared.pageSize, PaperTemplateRenderer.pdfData(for: .a3Squared)),
            ("A4", PaperTemplate.a4Squared.pageSize, PaperTemplateRenderer.pdfData(for: .a4Squared)),
        ]
        for (name, size, data) in paper {
            let worksheet = try host([.pdf(0)], data: data, drawings: [0: Self.fullOfInk(size)])
            let view = worksheet.controller.pdfView
            let fit = try XCTUnwrap(worksheet.controller.notesFit)
            let start = MemoryStaysBoundedTests.footprintMB()
            var peaks: [Double] = []
            for _ in 0..<4 {
                view.scaleFactor = view.maxScaleFactor
                var peak = 0.0
                for corner in [CGPoint(x: 0, y: size.height), CGPoint(x: size.width / 2, y: size.height / 2), CGPoint(x: size.width * 0.8, y: 200)] {
                    view.go(to: PDFDestination(page: try XCTUnwrap(worksheet.session.pdf.page(at: 0)), at: corner))
                    for _ in 0..<10 { PencilStroke.turn(0.05); peak = max(peak, MemoryStaysBoundedTests.footprintMB()) }
                }
                peaks.append(peak)
                view.scaleFactor = fit
                PencilStroke.turn(0.5)
            }
            print("EP254 \(name) full of ink: start \(Int(start)) MB, peaks \(peaks.map { Int($0) }) MB")
            XCTAssertLessThan((peaks.max() ?? 0) - start, MemoryStaysBoundedTests.budgetMB, "\(name): the furthest zoom's memory")
            XCTAssertLessThan(peaks[3] - peaks[1], MemoryStaysBoundedTests.lastThirdGrowthMB, "\(name): zooming again adds nothing")
            worksheet.window.isHidden = true
        }
    }

    // MARK: Ink

    func testThePenDrawsTheSameLineOnScreenOnAnA3PageAsOnTheA4Notes() throws {
        let notesOnly = try host([.pdf(0), .pdf(1)])
        let onNotes = try onScreenLineWidth(page: 0, in: notesOnly)
        notesOnly.window.isHidden = true
        let worksheet = try host([.pdf(0), .pdf(1), .template(.a3Squared)])
        let onA3 = try onScreenLineWidth(page: 2, in: worksheet)
        let onNotesBesideA3 = try onScreenLineWidth(page: 0, in: worksheet)
        XCTAssertEqual(onA3, onNotes, accuracy: 0.01, "the pen draws as wide a line on the A3 page as on the A4 notes")
        XCTAssertEqual(onNotesBesideA3, onNotes, accuracy: 0.01, "and adding the A3 page leaves the notes' line as it was")
    }

    // MARK: Reading position

    func testAWorksheetReopensAtTheZoomItWasLeftAtRelativeToItsNotes() throws {
        let store = ReadingPositions(defaults: try defaults())
        let entries: [PageEntry] = [.pdf(0), .pdf(1), .template(.a3Squared)]
        let first = try host(entries, positions: store)
        let fit = try XCTUnwrap(first.controller.notesFit)
        XCTAssertEqual(fit, Self.notesFit(820), accuracy: 0.0001, "the notes fit is the A4 notes' fit, not the A3 page's")
        first.controller.goToPage(2)
        PencilStroke.turn(0.3)
        first.controller.pdfView.scaleFactor = fit * 1.5
        PencilStroke.turn(0.3)
        first.controller.saveReadingPosition()
        let left = try XCTUnwrap(store.position(for: first.session.record.id))
        XCTAssertEqual(left.zoomBasis, .notes)
        XCTAssertEqual(left.zoom, 1.5, accuracy: 0.001, "kept relative to the notes fit")
        XCTAssertEqual(ReadingPositions(defaults: store.defaults).position(for: first.session.record.id), left,
                       "the basis survives a relaunch")
        first.window.isHidden = true

        let again = try host(entries, record: first.session.record, positions: store)
        XCTAssertEqual(again.controller.pdfView.scaleFactor, fit * 1.5, accuracy: 0.001, "back at the zoom it was left at")
        XCTAssertEqual(page(in: again.controller), 2, "on the page it was left on")
        again.controller.pdfView.scaleFactor = fit
        PencilStroke.turn(0.3)
        again.controller.goToPage(0)
        PencilStroke.turn(0.3)
        again.controller.saveReadingPosition()
        again.window.isHidden = true

        let fitted = try host(entries, record: first.session.record, positions: store)
        XCTAssertEqual(fitted.controller.pdfView.scaleFactor, fit, accuracy: 0.001, "left fitted, it reopens fitted")
        XCTAssertEqual(shown(0, in: fitted.controller).midX, fitted.controller.pdfView.bounds.midX, accuracy: 1,
                       "with the notes centred")
    }

    func testAPositionSavedBeforeTheNotesFitStillRestores() throws {
        let store = ReadingPositions(defaults: try defaults())
        let entries: [PageEntry] = [.pdf(0), .pdf(1), .template(.a3Squared)]
        let probe = try host(entries)
        let fit = try XCTUnwrap(probe.controller.notesFit)
        let widestFit = probe.controller.pdfView.scaleFactorForSizeToFit
        XCTAssertLessThan(widestFit, fit * 0.8, "PDFKit's fit is the A3 page's")
        let record = probe.session.record
        probe.window.isHidden = true

        // Saved fitted, before EP154: relative to the widest page, with no basis. It opens at the notes fit.
        let legacyJSON = #"{"\#(record.id.uuidString)":{"page":1,"pageID":"pdf-1","x":0,"y":842,"zoom":1}}"#
        store.defaults.set(Data(legacyJSON.utf8), forKey: ReadingPositions.defaultsKey)
        XCTAssertNil(store.position(for: record.id)?.zoomBasis, "an old position reads with no basis")
        let fitted = try host(entries, record: record, positions: store)
        XCTAssertEqual(fitted.controller.pdfView.scaleFactor, fit, accuracy: 0.001, "a fitted old position opens at the notes fit")
        XCTAssertEqual(page(in: fitted.controller), 1)
        fitted.window.isHidden = true

        // Saved zoomed: the same scale on screen as it was left at.
        store.save(ReadingPosition(page: 2, pageID: nil, x: 0, y: 1191, zoom: 2), for: record.id)
        let zoomed = try host(entries, record: record, positions: store)
        XCTAssertEqual(zoomed.controller.pdfView.scaleFactor, widestFit * 2, accuracy: 0.001, "a zoomed old position keeps its scale")
        XCTAssertEqual(page(in: zoomed.controller), 2)
    }

    // MARK: Helpers

    private struct Hosted {
        let controller: PDFOverlayPageController
        let session: DocumentSession
        let window: UIWindow
    }

    /// The page PDFKit shows.
    private func page(in controller: PDFOverlayPageController) -> Int? {
        controller.pdfView.currentPage.map { controller.session.pdf.index(for: $0) }
    }

    /// The page's crop box in the PDF view's coordinates.
    private func shown(_ index: Int, in controller: PDFOverlayPageController) -> CGRect {
        guard let page = controller.session.pdf.page(at: index) else { return .null }
        return controller.pdfView.convert(page.bounds(for: .cropBox), from: page)
    }

    private func rotate(_ window: UIWindow, to size: CGSize) {
        window.frame = CGRect(origin: .zero, size: size)
        window.layoutIfNeeded()
        PencilStroke.turn(0.5)
    }

    /// A straight Pencil line across page `index`, where it shows: the width PencilKit drew it, in screen points.
    private func onScreenLineWidth(page index: Int, in hosted: Hosted) throws -> CGFloat {
        let line = try writeLine(page: index, in: hosted)
        let pageSpace = line.canvas.pageSpace
        let sizes = line.stroke.path.map(\.size.width).sorted()
        // PenFeel.pencilKitSize inverted: the line's width in page points.
        let width = 2 * (sizes[sizes.count / 2] - 2)
        return width * pageSpace.convert(pageSpace.bounds, to: hosted.window).width / pageSpace.bounds.width
    }

    /// Writes a straight Pencil line, 150 points long on screen, across page `index`, where it shows. `start` and `end`
    /// are where the Pencil was, in the window.
    private func writeLine(page index: Int, in hosted: Hosted) throws
        -> (canvas: PKCanvasView, stroke: PKStroke, start: CGPoint, end: CGPoint) {
        let controller = hosted.controller, window = hosted.window
        controller.goToPage(index)
        PencilStroke.turn(0.6)
        let deadline = Date().addingTimeInterval(3)
        while controller.canvases[index]?.window == nil, Date() < deadline { PencilStroke.turn(0.05) }
        let canvas = try XCTUnwrap(controller.canvases[index], "page \(index) has its canvas")
        let pageSpace = canvas.pageSpace
        let onScreen = pageSpace.convert(pageSpace.bounds, to: window)
        let visible = onScreen.intersection(window.bounds.insetBy(dx: 40, dy: 150))
        let start = CGPoint(x: visible.minX + 20, y: visible.midY), end = CGPoint(x: start.x + 150, y: start.y)
        let recognizers: [UIGestureRecognizer] = [canvas.pencilCanvas.drawingGestureRecognizer, controller.liveInk]
            + (PDFOverlayPageController.holdRecognizer(on: canvas).map { [$0] } ?? [])
        var stroke = PencilStroke(window: window, view: canvas, recognizers: recognizers, asksDelegates: true)
        stroke.down(at: start)
        stroke.move(to: end, steps: 100)
        stroke.lift()
        settle(controller)
        let drawn = try XCTUnwrap(canvas.drawing.strokes.last, "the line was drawn on page \(index)")
        return (canvas, drawn, start, end)
    }

    /// The box round the near-black pixels `window` shows within `area`, in its points: ink, not the paper's grey rules.
    private static func darkBox(in window: UIWindow, around area: CGRect) -> CGRect? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let picture = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
        let width = Int(area.width * 2), height = Int(area.height * 2)
        var pixels = [UInt8](repeating: 255, count: width * height)
        pixels.withUnsafeMutableBytes { bytes in
            guard let image = picture.cgImage?.cropping(to: CGRect(x: Int(area.minX * 2), y: Int(area.minY * 2), width: width, height: height)),
                  let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        let dark = pixels.indices.filter { pixels[$0] < 100 }
        let xs = dark.map { $0 % width }, ys = dark.map { $0 / width }
        guard let left = xs.min(), let right = xs.max(), let top = ys.min(), let bottom = ys.max() else { return nil }
        return CGRect(x: area.minX + CGFloat(left) / 2, y: area.minY + CGFloat(top) / 2,
                      width: CGFloat(right - left + 1) / 2, height: CGFloat(bottom - top + 1) / 2)
    }

    /// Handwriting-like lines from edge to edge of a page of `size` points, 24 points apart.
    private static func fullOfInk(_ size: CGSize) -> PKDrawing {
        PKDrawing(strokes: stride(from: CGFloat(30), to: size.height - 20, by: 24).map { y in
            let points = stride(from: CGFloat(20), through: size.width - 20, by: 6).enumerated().map { step, x in
                PKStrokePoint(location: CGPoint(x: x, y: y + 7 * sin(x / 5)), timeOffset: Double(step) * 0.008,
                              size: CGSize(width: 3, height: 3), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
            }
            return PKStroke(ink: PKInk(.fountainPen, color: .black), path: PKStrokePath(controlPoints: points, creationDate: Date()))
        })
    }

    private func settle(_ controller: PDFOverlayPageController) {
        let deadline = Date().addingTimeInterval(6)
        PencilStroke.turn(0.1)
        while controller.hasPendingInk || !controller.inkFlights.isEmpty || !controller.livePen.strokes.allSatisfy(\.isLifted)
                || controller.livePen.strokes.contains(where: \.owed), Date() < deadline {
            controller.inkTiming.lastLift = CACurrentMediaTime() - InkLandingTiming.pause
            controller.scheduleInkLanding()
            PencilStroke.turn(0.02)
        }
        PencilStroke.turn(0.3)
    }

    private func defaults() throws -> UserDefaults {
        let suite = "EmberPadTests.WorksheetZoom.\(UUID().uuidString)"
        suites.append(suite)
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private static func firstScrollView(in view: UIView) -> UIScrollView? {
        for subview in view.subviews {
            if let scrollView = subview as? UIScrollView { return scrollView }
            if let nested = firstScrollView(in: subview) { return nested }
        }
        return nil
    }

    /// Synthetic notes pages, ruled: two A4 pages, or one of each of `sizes`.
    private static func notesPDF(_ sizes: [CGSize] = Array(repeating: CGSize(width: 595, height: 842), count: 2)) -> Data {
        UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 595, height: 842)).pdfData { context in
            for size in sizes {
                context.beginPage(withBounds: CGRect(origin: .zero, size: size), pageInfo: [:])
                UIColor(white: 0.85, alpha: 1).setFill()
                for y in stride(from: 90, to: size.height - 60, by: 30) {
                    UIRectFill(CGRect(x: 48, y: y, width: size.width - 96, height: 0.75))
                }
            }
        }
    }

    /// Shows a worksheet of `entries` (over the pages of `data`, or two A4 notes pages) in a window of `size`, as the
    /// editor does.
    private func host(_ entries: [PageEntry], size: CGSize = portrait, record: DocumentRecord? = nil,
                      positions: ReadingPositions? = nil, data: Data? = nil, role: DocumentRole = .student,
                      drawings: [Int: PKDrawing] = [:]) throws -> Hosted {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("worksheet-zoom-\(UUID().uuidString)", isDirectory: true)
        roots.append(root)
        let store = try LibraryStore(root: root)
        let data = data ?? Self.notesPDF()
        let pdf = try XCTUnwrap(PDFDocument(data: data))
        let pageCount = pdf.pageCount
        let manifest = PageManifest(pages: entries)
        try WorksheetPages.apply(manifest, to: pdf)
        let made: DocumentRecord
        if let record {
            made = record
        } else {
            let publication = try Publication(subject: "Synthetic Subject", paperKey: PaperKey(rawValue: "synthetic-worksheet-zoom"),
                                              role: role, title: "Synthetic worksheet zoom")
            let entry = try ManifestEntry(source: SourcePath(classFolder: "Synthetic Subject", relativePath: "worksheet-zoom.pdf"),
                                          sha256: .digest(data), size: Int64(data.count), modifiedAt: Date(timeIntervalSince1970: 0),
                                          publication: publication)
            made = DocumentRecord(source: entry, pageCount: pageCount, importedAt: Date(timeIntervalSince1970: 0))
        }
        let session = DocumentSession(record: made, pdf: pdf, originalURL: root.appendingPathComponent("worksheet-zoom.pdf"),
                                      pages: manifest, drawings: drawings, store: store)
        let tools = ToolState(defaults: try defaults())
        tools.select(.pen)
        let controller = PDFOverlayPageController(session: session, student: StudentDisplayModel(), tools: tools)
        controller.readingPositions = positions
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication })
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = controller
        window.isHidden = false
        windows.append(window)
        let deadline = Date().addingTimeInterval(3)
        while controller.canvases[0]?.window == nil, Date() < deadline { PencilStroke.turn(0.05) }
        PencilStroke.turn(0.5)
        return Hosted(controller: controller, session: session, window: window)
    }
}
