import XCTest
import PDFKit
import PencilKit
import UIKit
import EmberSyncKit
@testable import EmberPad

/// EP209: More's TikTok outline. Switched on, every worksheet shows Recording Pages' recording column guide
/// (`RecordingColumnGuide`, EP195), from the same `RecordingColumn` geometry, so writing inside it survives the TikTok
/// portrait crop. It is on the iPad only: the class view (what Present on Mac, the projector and the lesson recording
/// draw), the flattened export and the saved ink are the same with it on as with it off. The switch is kept across
/// launches. Every PDF and stroke is synthetic.
@MainActor
final class RecordingOutlineTests: XCTestCase {
    private var base: URL!
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var hostWindow: UIWindow?
    /// An iPad Air's worksheet view in landscape, under the header, as in `RecordingPagesTests`.
    private let viewSize = CGSize(width: 1_180, height: 732)
    private let recorded = CGRect(origin: .zero, size: RecordingColumn.recordedFrame)

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("EP209-" + UUID().uuidString, isDirectory: true)
        suiteName = "EmberPadTests.RecordingOutline.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        hostWindow?.isHidden = true
        hostWindow = nil
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: base)
    }

    func testTheSwitchShowsAndHidesTheOutlineOverAnOrdinaryWorksheetPage() async throws {
        let (library, id) = try await makeWorksheetLibrary()
        let session = try await library.open(id)
        let outline = RecordingOutlineSetting(defaults: defaults)
        XCTAssertFalse(outline.isOn, "off until it is switched on")
        let controller = PDFOverlayPageController(session: session, student: StudentDisplayModel(),
                                                  tools: ToolState(defaults: defaults), recordingOutline: outline)
        let window = try host(controller)
        XCTAssertNil(controller.recordingColumnGuide, "an ordinary worksheet shows no column while it is off")
        let before = try snapshot(window)

        outline.isOn = true
        controller.view.layoutIfNeeded()
        let guide = try XCTUnwrap(controller.recordingColumnGuide)
        XCTAssertFalse(guide.isHidden)
        XCTAssertEqual(guide.frame, controller.pdfView.frame, "it covers the worksheet view, which the recording frames")
        // EP214: only its two handles take a touch; everywhere else, the column itself included, the Pencil and fingers
        // reach the page through it.
        XCTAssertNil(guide.hitTest(guide.convert(CGPoint(x: (guide.column?.midX ?? 0), y: (guide.column?.midY ?? 0)), to: guide),
                                   with: nil), "the Pencil and fingers reach the page through it")
        XCTAssertFalse(guide.isDescendant(of: controller.pdfView), "never drawn on a page")
        XCTAssertEqual(controller.view.subviews.firstIndex(of: guide), controller.view.subviews.firstIndex(of: controller.pdfView).map { $0 + 1 },
                       "just above the pages")
        // The same column as Recording Pages', on this worksheet's paper at its notes fit.
        let page = try XCTUnwrap(session.pdf.page(at: 0))
        let fit = try XCTUnwrap(controller.notesFit)
        let paper = try XCTUnwrap(guide.paper)
        XCTAssertEqual(paper, RecordingColumn.paperEdges(viewWidth: viewSize.width, pageWidth: page.displayedSize.width, scale: fit))
        let column = try XCTUnwrap(guide.column)
        XCTAssertEqual(column, RecordingColumn.viewColumn(viewSize: viewSize, paper: paper))
        XCTAssertEqual(column, controller.recordingViewColumn)

        // On the iPad the blue outline and the wash are there; the column itself is the page as it was.
        let shown = try snapshot(window)
        let outlinePoint = CGPoint(x: column.midX, y: column.minY + 1)
        let blue = try pixel(shown, at: outlinePoint)
        XCTAssertGreaterThan(Int(blue.b) - Int(blue.r), 60, "the blue outline at \(outlinePoint): \(blue)")
        XCTAssertEqual(try pixel(before, at: CGPoint(x: column.midX, y: column.midY)),
                       try pixel(shown, at: CGPoint(x: column.midX, y: column.midY)), "nothing over the column itself")
        if let dir = ProcessInfo.processInfo.environment["EP209_SHOTS_DIR"] {
            try shown.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("worksheet-outline-on.png"))
        }

        // A scroll and a zoom leave it where it is on the screen, as the column stays in the recording.
        let scroll = try XCTUnwrap(Self.views(in: controller.pdfView).compactMap { $0 as? UIScrollView }.first)
        scroll.contentOffset.y += 300
        controller.pdfView.scaleFactor *= 1.4
        controller.view.layoutIfNeeded()
        XCTAssertEqual(guide.frame, controller.pdfView.frame)
        XCTAssertEqual(guide.column, column)

        outline.isOn = false
        controller.view.layoutIfNeeded()
        XCTAssertTrue(guide.isHidden, "switched off, it goes")
        let hidden = try snapshot(window)
        let after = try pixel(hidden, at: outlinePoint)
        XCTAssertLessThan(Int(after.b) - Int(after.r), 20, "no outline at \(outlinePoint): \(after)")
        try await library.close(id)
    }

    func testOverAGridNotebookItIsTheRecordingPagesGuideAndRecordingPagesKeepTheirsWithItOff() async throws {
        let library = try makeEmptyLibrary()
        let newNotebook = await library.newGridNotebook()
        let notebookID = try XCTUnwrap(newNotebook)
        let newRecording = await library.newRecordingPages()
        let recordingID = try XCTUnwrap(newRecording)

        // Recording Pages, the switch off: its own guide.
        let off = RecordingOutlineSetting(defaults: defaults)
        let recordingSession = try await library.open(recordingID)
        let recordingController = PDFOverlayPageController(session: recordingSession, student: StudentDisplayModel(),
                                                           tools: ToolState(defaults: defaults), recordingOutline: off)
        _ = try host(recordingController)
        let recordingGuide = try XCTUnwrap(recordingController.recordingColumnGuide)
        XCTAssertFalse(recordingGuide.isHidden, "Recording Pages shows its column whether the switch is on or off")
        let recordingColumn = try XCTUnwrap(recordingGuide.column)
        let recordingPaper = try XCTUnwrap(recordingGuide.paper)
        hostWindow?.isHidden = true
        try await library.close(recordingID)

        // A grid notebook, its paper as wide as Recording Pages' (A3), with the switch on: the very same column.
        let on = RecordingOutlineSetting(defaults: defaults)
        on.isOn = true
        let notebookSession = try await library.open(notebookID)
        let notebookController = PDFOverlayPageController(session: notebookSession, student: StudentDisplayModel(),
                                                          tools: ToolState(defaults: defaults), recordingOutline: on)
        _ = try host(notebookController)
        let notebookGuide = try XCTUnwrap(notebookController.recordingColumnGuide, "shown from the start with the switch on")
        XCTAssertFalse(notebookGuide.isHidden)
        XCTAssertEqual(notebookGuide.paper, recordingPaper)
        XCTAssertEqual(notebookGuide.column, recordingColumn)
        XCTAssertEqual(notebookGuide.frame, recordingGuide.frame)
        try await library.close(notebookID)
    }

    func testTheSwitchIsKeptAcrossLaunchesAndEveryOpenWorksheetFollowsIt() async throws {
        let first = RecordingOutlineSetting(defaults: defaults)
        first.isOn = true
        XCTAssertTrue(RecordingOutlineSetting(defaults: defaults).isOn, "a later launch finds it on")
        first.isOn = false
        XCTAssertFalse(RecordingOutlineSetting(defaults: defaults).isOn, "and off once switched off")

        // Two worksheets open at once (a Student copy and the copy under it, or two tabs) both follow the one switch.
        let (library, id) = try await makeWorksheetLibrary()
        let session = try await library.open(id)
        let a = PDFOverlayPageController(session: session, student: StudentDisplayModel(), tools: ToolState(defaults: defaults),
                                         recordingOutline: first)
        let b = PDFOverlayPageController(session: session, student: StudentDisplayModel(), tools: ToolState(defaults: defaults),
                                         recordingOutline: first)
        a.loadViewIfNeeded(); b.loadViewIfNeeded()
        first.isOn = true
        XCTAssertEqual(a.recordingColumnGuide?.isHidden, false)
        XCTAssertEqual(b.recordingColumnGuide?.isHidden, false)
        first.isOn = false
        XCTAssertEqual(a.recordingColumnGuide?.isHidden, true)
        XCTAssertEqual(b.recordingColumnGuide?.isHidden, true)
        try await library.close(id)
    }

    func testTheOutlineNeverReachesTheClassViewTheExportOrTheInk() async throws {
        let (library, id) = try await makeWorksheetLibrary()
        let session = try await library.open(id)
        let student = StudentDisplayModel()
        let outline = RecordingOutlineSetting(defaults: defaults)
        let controller = PDFOverlayPageController(session: session, student: student, tools: ToolState(defaults: defaults),
                                                  recordingOutline: outline)
        let window = try host(controller)

        // Ink across where the outline's top edge will be, on the page as the PDF view shows it now.
        let column = try XCTUnwrap(controller.recordingViewColumn)
        let page = try XCTUnwrap(session.pdf.page(at: 0))
        let pageHeight = page.bounds(for: .cropBox).height
        func pagePoint(_ onScreen: CGPoint) -> CGPoint {
            let onPage = controller.pdfView.convert(onScreen, to: page)
            return CGPoint(x: onPage.x, y: pageHeight - onPage.y)
        }
        session.update(stroke(from: pagePoint(CGPoint(x: column.midX - 80, y: column.minY + 30)),
                              to: pagePoint(CGPoint(x: column.midX + 80, y: column.minY - 30))), page: 0)
        spin(0.3)
        let offSnapshot = try XCTUnwrap(student.snapshot)
        XCTAssertFalse(offSnapshot.drawing.strokes.isEmpty)
        let offClass = try classView(offSnapshot)
        let offInk = session.drawings[0]?.dataRepresentation()
        let offExport = try await exportedPage(library, id)

        outline.isOn = true
        controller.view.layoutIfNeeded()
        spin(0.3)
        XCTAssertEqual(controller.recordingColumnGuide?.isHidden, false)
        let onSnapshot = try XCTUnwrap(student.snapshot)
        XCTAssertEqual(onSnapshot.drawing.dataRepresentation(), offSnapshot.drawing.dataRepresentation(), "the class view's ink is unchanged")
        XCTAssertEqual(onSnapshot.visibleRect, offSnapshot.visibleRect, "and so is what it frames")
        let onClass = try classView(onSnapshot)
        XCTAssertEqual(try pixels(onClass), try pixels(offClass),
                       "Present on Mac, the projector and the lesson recording draw the same picture with it on")
        // Where the outline is on the iPad, the class view has the paper.
        let recordedColumn = RecordingColumn.toRecorded(column, viewSize: viewSize)
        XCTAssertGreaterThanOrEqual(try pixel(onClass, at: CGPoint(x: recordedColumn.minX + 300, y: recordedColumn.maxY - 1.5)).min, 200,
                                    "no outline in the class view")
        XCTAssertEqual(session.drawings[0]?.dataRepresentation(), offInk, "the saved and synced ink is unchanged")
        XCTAssertEqual(session.pdf.pageCount, 2, "no page is added or changed")
        let onExport = try await exportedPage(library, id)
        XCTAssertEqual(try pixels(onExport), try pixels(offExport), "the flattened PDF is the same with it on")
        if let dir = ProcessInfo.processInfo.environment["EP209_SHOTS_DIR"] {
            try onClass.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("class-view-outline-on.png"))
            let ipad = try snapshot(window)
            try ipad.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("ipad-outline-on.png"))
        }
        try await library.close(id)
    }

    /// EP214: the box is moved by its grip, by a finger, so the writing goes where it is instead of the page being
    /// zoomed and scrolled into it. It only moves: it has no handle to size it and is always the TikTok outline's own
    /// size. Moving it draws nothing, selects nothing and scrolls nothing; the Pencil still reaches the page inside it;
    /// it stays on the paper and in the page crop; and it is kept on this iPad, for every worksheet, until a double tap
    /// on the grip puts it back.
    func testTheBoxMovesByItsGripAtItsOwnSizeAndIsKeptOnThisIPad() async throws {
        let (library, id) = try await makeWorksheetLibrary()
        let session = try await library.open(id)
        let outline = RecordingOutlineSetting(defaults: defaults)
        XCTAssertNil(outline.placement, "where it always was until it is moved")
        outline.isOn = true
        let controller = PDFOverlayPageController(session: session, student: StudentDisplayModel(),
                                                  tools: ToolState(defaults: defaults), recordingOutline: outline)
        _ = try host(controller)
        let guide = try XCTUnwrap(controller.recordingColumnGuide)
        let start = try XCTUnwrap(guide.column)
        let ink = session.drawings[0]?.dataRepresentation()
        let scroll = try XCTUnwrap(Self.views(in: controller.pdfView).compactMap { $0 as? UIScrollView }.first)
        let offset = scroll.contentOffset, zoom = controller.pdfView.scaleFactor

        // The grip is there, outside the column, and a finger on it reaches it and not the page. Nothing sizes the box.
        let grip = guide.moveHandle
        XCTAssertFalse(grip.isHidden)
        XCTAssertEqual(grip.accessibilityIdentifier, RecordingColumnGuide.moveIdentifier)
        XCTAssertEqual(guide.subviews, [grip], "the grip is its one handle")
        XCTAssertTrue(controller.view.hitTest(controller.view.convert(grip.center, from: guide), with: nil)?.isDescendant(of: grip) == true)
        XCTAssertFalse(start.insetBy(dx: 8, dy: 8).intersects(grip.frame), "the grip is not over the writing")
        XCTAssertEqual(grip.frame.minX, start.minX, accuracy: 0.5, "at the top left, clear of the tool palette in the middle")
        XCTAssertLessThanOrEqual(grip.frame.maxY, start.minY)
        for corner in [CGPoint(x: start.maxX - 4, y: start.maxY - 4), CGPoint(x: start.maxX + 16, y: start.maxY + 16)] {
            XCTAssertNil(guide.hitTest(corner, with: nil), "no corner to size it at \(corner)")
        }
        let inside = controller.view.hitTest(controller.view.convert(CGPoint(x: start.midX, y: start.midY), from: guide), with: nil)
        XCTAssertTrue(inside?.isDescendant(of: controller.pdfView) == true, "the Pencil writes inside the column")

        // Moved by the grip: the same size, where the finger took it.
        guide.move(.began, by: .zero)
        guide.move(.changed, by: CGPoint(x: 150, y: 40))
        guide.move(.ended, by: CGPoint(x: 150, y: 40))
        let moved = try XCTUnwrap(guide.column)
        XCTAssertEqual(moved.minX, start.minX + 150, accuracy: 0.5)
        XCTAssertEqual(moved.minY, start.minY + 40, accuracy: 0.5)
        XCTAssertEqual(moved.width, start.width, accuracy: 0.001, "the TikTok outline's own size")
        XCTAssertEqual(moved.height, start.height, accuracy: 0.001)
        XCTAssertEqual(controller.recordingViewColumn, moved, "Teach (Recording) places its question where the box is")

        // Nothing on the page changed and the page did not move.
        XCTAssertEqual(session.drawings[0]?.dataRepresentation(), ink, "no ink drawn")
        XCTAssertNil(controller.inkSelection.selection, "nothing selected")
        XCTAssertEqual(scroll.contentOffset, offset, "not scrolled")
        XCTAssertEqual(controller.pdfView.scaleFactor, zoom, "not zoomed")

        // Pulled far past the edge, it stops on the paper and in the crop, still its own size.
        guide.move(.began, by: .zero)
        guide.move(.ended, by: CGPoint(x: 5_000, y: 5_000))
        let pinned = try XCTUnwrap(guide.column)
        let area = try XCTUnwrap(RecordingColumn.area(viewSize: viewSize, paper: guide.paper))
        XCTAssertTrue(RecordingColumn.toView(area, viewSize: viewSize).insetBy(dx: -0.5, dy: -0.5).contains(pinned))
        XCTAssertEqual(pinned.size.width, start.size.width, accuracy: 0.001)
        guide.move(.began, by: .zero)
        guide.move(.ended, by: CGPoint(x: -120, y: -60))
        let kept = try XCTUnwrap(guide.column)

        // Kept on this iPad: a later launch, and any other worksheet open now, find it where it was left.
        let placement = try XCTUnwrap(outline.placement)
        XCTAssertEqual(RecordingOutlineSetting(defaults: defaults).placement, placement, "a later launch finds it there")
        let other = PDFOverlayPageController(session: session, student: StudentDisplayModel(),
                                             tools: ToolState(defaults: defaults), recordingOutline: outline)
        other.loadViewIfNeeded()
        XCTAssertEqual(other.recordingColumnGuide?.placement, placement, "every open worksheet follows it")

        // A double tap on the grip puts it back where it always was.
        guide.resetPlacement()
        controller.view.layoutIfNeeded()
        XCTAssertNil(outline.placement)
        XCTAssertNil(RecordingOutlineSetting(defaults: defaults).placement)
        XCTAssertEqual(guide.column, start)
        XCTAssertNotEqual(kept, start)
        XCTAssertEqual(grip.gestureRecognizers?.contains { ($0 as? UITapGestureRecognizer)?.numberOfTapsRequired == 2 }, true)
        try await library.close(id)
    }

    /// EP214: the build first put on the iPad kept a size with the box's place. The box keeps that place and is still
    /// its own size: an old size never makes it smaller.
    func testASizeKeptByAnEarlierBuildNeverShrinksTheBox() async throws {
        let (library, id) = try await makeWorksheetLibrary()
        let session = try await library.open(id)
        let fresh = RecordingOutlineSetting(defaults: defaults)
        fresh.isOn = true
        let plain = PDFOverlayPageController(session: session, student: StudentDisplayModel(),
                                             tools: ToolState(defaults: defaults), recordingOutline: fresh)
        _ = try host(plain)
        let start = try XCTUnwrap(plain.recordingColumnGuide?.column)
        let recordedStart = RecordingColumn.toRecorded(start, viewSize: viewSize)
        hostWindow?.isHidden = true

        let centre = CGPoint(x: recordedStart.midX + 200, y: recordedStart.midY - 20)
        defaults.set(Data(#"{"centre":[\#(centre.x),\#(centre.y)],"width":300}"#.utf8), forKey: RecordingOutlineSetting.placementKey)
        let outline = RecordingOutlineSetting(defaults: defaults)
        XCTAssertEqual(outline.placement, RecordingColumnPlacement(centre: centre), "its place is read")
        let controller = PDFOverlayPageController(session: session, student: StudentDisplayModel(),
                                                  tools: ToolState(defaults: defaults), recordingOutline: outline)
        _ = try host(controller)
        let column = try XCTUnwrap(controller.recordingColumnGuide?.column)
        XCTAssertEqual(column.width, start.width, accuracy: 0.001, "its own size, not the size kept before")
        XCTAssertEqual(column.height, start.height, accuracy: 0.001)
        XCTAssertEqual(column.midX, start.midX + 200 * viewSize.height / RecordingColumn.recordedFrame.height, accuracy: 0.5)
        try await library.close(id)
    }

    // MARK: - Helpers

    private static let format: UIGraphicsImageRendererFormat = {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return format
    }()

    private static func views(in view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views(in: $0) } }

    private func makeEmptyLibrary() throws -> LibraryController {
        let store = try LibraryStore(root: base.appendingPathComponent("Library", isDirectory: true))
        return LibraryController(store: store, inbox: base.appendingPathComponent("Inbox", isDirectory: true))
    }

    /// An ordinary two-page A4 Student worksheet, as `TeachRecordingTests` makes one.
    private func makeWorksheetLibrary() async throws -> (LibraryController, UUID) {
        let store = try LibraryStore(root: base.appendingPathComponent("Library", isDirectory: true))
        let data = PageNavigationScreenshotTests.worksheet(title: "Synthetic Worksheet", pages: 2)
        let publication = try Publication(subject: "Synthetic Subject", classTag: nil, paperKey: PaperKey(rawValue: "synthetic-paper"),
                                          role: .student, title: "Synthetic Worksheet")
        let entry = try ManifestEntry(source: SourcePath(classFolder: "Synthetic Subject", relativePath: "student.pdf"),
                                      sha256: ContentHash.digest(data), size: Int64(data.count), modifiedAt: Date(),
                                      publication: publication)
        let record = try await store.importPDF(data: data, entry: entry, pageCount: 2)
        let library = LibraryController(store: store, inbox: base.appendingPathComponent("Inbox", isDirectory: true))
        await library.refresh()
        return (library, record.id)
    }

    private func host(_ controller: UIViewController) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication })
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: viewSize)
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = controller
        window.isHidden = false
        hostWindow = window
        controller.view.layoutIfNeeded()
        spin(1)
        return window
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func snapshot(_ window: UIWindow) throws -> UIImage {
        UIGraphicsImageRenderer(bounds: window.bounds, format: Self.format)
            .image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
    }

    /// The class view, as Present on Mac, the projector and the lesson recording draw it, in the recording's pixels.
    private func classView(_ snapshot: StudentPageSnapshot) throws -> UIImage {
        let view = StudentPageDrawingView(frame: recorded)
        view.update(snapshot, framing: .presenterPage)
        view.layoutIfNeeded()
        return UIGraphicsImageRenderer(bounds: recorded, format: Self.format)
            .image { context in view.layer.render(in: context.cgContext) }
    }

    /// The first page of the worksheet's flattened export, with its ink.
    private func exportedPage(_ library: LibraryController, _ id: UUID) async throws -> UIImage {
        let url = try await library.exportFlattenedPDF(id)
        defer { FlattenedExport.discard(url) }
        let pdf = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(pdf.page(at: 0))
        return page.thumbnail(of: CGSize(width: 595, height: 842), for: .cropBox)
    }

    private func stroke(from start: CGPoint, to end: CGPoint) -> PKDrawing {
        let points = (0...10).map { i -> PKStrokePoint in
            let t = CGFloat(i) / 10
            return PKStrokePoint(location: CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t),
                                 timeOffset: Double(i) * 0.01, size: CGSize(width: 8, height: 8), opacity: 1, force: 1,
                                 azimuth: 0, altitude: .pi / 2)
        }
        return PKDrawing(strokes: [PKStroke(ink: PKInk(.pen, color: .black), path: PKStrokePath(controlPoints: points, creationDate: Date()))])
    }

    private struct RGB: Equatable, CustomStringConvertible {
        let r: UInt8, g: UInt8, b: UInt8
        var min: UInt8 { Swift.min(r, g, b) }
        var description: String { "(\(r), \(g), \(b))" }
    }

    /// The colour of `image` at `point`, in its points (scale 1, so pixels).
    private func pixel(_ image: UIImage, at point: CGPoint) throws -> RGB {
        let cg = try XCTUnwrap(image.cgImage)
        var bytes = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(cg, in: CGRect(x: -floor(point.x), y: floor(point.y) - CGFloat(cg.height) + 1,
                                    width: CGFloat(cg.width), height: CGFloat(cg.height)))
        return RGB(r: bytes[0], g: bytes[1], b: bytes[2])
    }

    /// Every pixel of `image`, as sRGB bytes.
    private func pixels(_ image: UIImage) throws -> [UInt8] {
        let cg = try XCTUnwrap(image.cgImage)
        var bytes = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        let context = try XCTUnwrap(CGContext(data: &bytes, width: cg.width, height: cg.height, bitsPerComponent: 8,
                                              bytesPerRow: cg.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        return bytes
    }
}
