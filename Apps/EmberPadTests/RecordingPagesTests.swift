import XCTest
import PDFKit
import PencilKit
import UIKit
import EmberSyncKit
@testable import EmberPad

/// EP195: Recording Pages, the worksheet for the talk-over videos. New › Recording Pages makes one A3 blank page filed
/// under Recording Pages; its editor marks the recording column over the worksheet on the iPad, exactly where the
/// lesson recording's column is (`RecordingColumn`), and the class view, which is what Present on Mac and the
/// recording draw, shows the page and its ink with no trace of the guide. A grid notebook shows no guide. Every PDF and
/// stroke is synthetic.
@MainActor
final class RecordingPagesTests: XCTestCase {
    private var base: URL!
    private var library: LibraryController!
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var hostWindow: UIWindow?
    /// An iPad Air's worksheet view in landscape, under the header (see `RecordingColumnTests.airView`).
    private let viewSize = CGSize(width: 1_180, height: 732)
    private let recorded = CGRect(origin: .zero, size: RecordingColumn.recordedFrame)

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("EP195-" + UUID().uuidString, isDirectory: true)
        let store = try LibraryStore(root: base.appendingPathComponent("Library", isDirectory: true))
        library = LibraryController(store: store, inbox: base.appendingPathComponent("Inbox", isDirectory: true))
        suiteName = "EmberPadTests.RecordingPages.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        hostWindow?.isHidden = true
        hostWindow = nil
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: base)
    }

    func testFourFingerFocusActionDoesNothingOnARecordingPagesWorksheet() async throws {
        let created = await library.newRecordingPages()
        let id = try XCTUnwrap(created)
        let session = try await library.open(id)
        let focus = WorksheetFocusMode()
        let controller = PDFOverlayPageController(session: session, student: StudentDisplayModel(),
                                                   tools: ToolState(defaults: defaults), focusMode: focus)
        _ = try host(controller)
        XCTAssertFalse(focus.available)
        let before = controller.pdfView.bounds
        controller.focusTapped()
        XCTAssertFalse(focus.active)
        XCTAssertEqual(controller.pdfView.bounds, before, "the recording frame stays put")
        try await library.close(id)
    }

    func testNewRecordingPagesIsOneA3BlankWhitePageFiledUnderRecordingPages() async throws {
        let created = await library.newRecordingPages()
        let id = try XCTUnwrap(created)
        let record = try XCTUnwrap(library.documents.first { $0.id == id })
        XCTAssertTrue(record.isRecordingPages)
        XCTAssertTrue(record.isGridNotebook, "it stays on the iPad as a grid notebook does")
        XCTAssertEqual(record.title, "Recording Pages")
        XCTAssertEqual(record.subject, "Recording Pages")
        let session = try await library.open(id)
        XCTAssertEqual(session.pdf.pageCount, 1)
        let page = try XCTUnwrap(session.pdf.page(at: 0))
        XCTAssertEqual(page.bounds(for: .cropBox).size, CGSize(width: 842, height: 1_191))
        // Blank white paper: the recording holds nothing but the ink.
        let image = page.thumbnail(of: CGSize(width: 210, height: 298), for: .cropBox)
        XCTAssertEqual(try darkestChannel(in: image), 255, accuracy: 1)
        try await library.close(id)
    }

    func testTheGuideMarksTheRecordedColumnOnTheIPadAndNeverReachesTheClassView() async throws {
        let created = await library.newRecordingPages()
        let id = try XCTUnwrap(created)
        let session = try await library.open(id)
        let student = StudentDisplayModel()
        let controller = PDFOverlayPageController(session: session, student: student, tools: ToolState(defaults: defaults))
        let window = try host(controller)

        // The guide covers the PDF view, takes no touches but on its handles (EP214) and is not part of any page.
        let guide = try XCTUnwrap(controller.recordingColumnGuide)
        XCTAssertEqual(guide.frame, controller.pdfView.frame)
        XCTAssertEqual(controller.pdfView.bounds.size, viewSize)
        let marked = try XCTUnwrap(guide.column)
        let middle = CGPoint(x: marked.midX, y: marked.midY)
        XCTAssertNil(guide.hitTest(middle, with: nil), "the Pencil and fingers reach the page through the column")
        XCTAssertFalse(guide.isDescendant(of: controller.pdfView), "never drawn on a page")
        // The column starts on the paper: the A3 page's edges as the PDF view lays it out at the notes fit.
        let page = try XCTUnwrap(session.pdf.page(at: 0))
        let fit = try XCTUnwrap(controller.notesFit)
        let laidOut = controller.pdfView.convert(page.bounds(for: controller.pdfView.displayBox), from: page)
        let paper = try XCTUnwrap(guide.paper)
        XCTAssertEqual(paper, RecordingColumn.paperEdges(viewWidth: viewSize.width, pageWidth: page.displayedSize.width, scale: fit))
        XCTAssertEqual(paper.lowerBound, laidOut.minX, accuracy: 0.5, "the paper's left edge as the PDF view shows it")
        XCTAssertEqual(paper.upperBound, laidOut.maxX, accuracy: 0.5, "the paper's right edge as the PDF view shows it")
        let column = try XCTUnwrap(guide.column)
        XCTAssertEqual(column, RecordingColumn.viewColumn(viewSize: viewSize, paper: paper))
        XCTAssertGreaterThanOrEqual(column.minX, laidOut.minX - 0.5, "the column starts on the paper")

        // Ink written in the middle of the column on the iPad's screen, placed on the page as the PDF view shows it now.
        let recordedColumn = try XCTUnwrap(RecordingColumn.recordedColumn(viewSize: viewSize, paper: paper))
        let centre = CGPoint(x: recordedColumn.midX, y: recordedColumn.midY)
        let pageHeight = page.bounds(for: .cropBox).height
        func pagePoint(recorded point: CGPoint) -> CGPoint {
            let onScreen = RecordingColumn.toView(CGRect(origin: point, size: .zero), viewSize: viewSize).origin
            let onPage = controller.pdfView.convert(onScreen, to: page)
            return CGPoint(x: onPage.x, y: pageHeight - onPage.y) // Ink space has its origin at the page's top left.
        }
        session.update(stroke(from: pagePoint(recorded: CGPoint(x: centre.x - 60, y: centre.y)),
                              to: pagePoint(recorded: CGPoint(x: centre.x + 60, y: centre.y))), page: 0)
        spin(0.3)
        let inked = try XCTUnwrap(student.snapshot)
        XCTAssertFalse(inked.drawing.strokes.isEmpty)

        // The class view frames the worksheet view exactly as the column assumes: aspect-fitted into 1920 by 1080.
        let framed = try XCTUnwrap(inked.framed(.presenterPage))
        let picture = MirrorGeometry.aspectFit(framed.visibleRect.size, in: recorded, margin: framed.margin)
        let expected = RecordingColumn.picture(viewSize: viewSize)
        XCTAssertEqual(picture.minX, expected.minX, accuracy: 0.5)
        XCTAssertEqual(picture.width, expected.width, accuracy: 0.5)
        XCTAssertEqual(picture.height, expected.height, accuracy: 0.5)

        // What the class sees, as Present on Mac and the lesson recording draw it: the ink, and white paper where the
        // guide's outline and wash are on the iPad.
        let classView = StudentPageDrawingView(frame: recorded)
        classView.update(inked, framing: .presenterPage)
        classView.layoutIfNeeded()
        let classImage = UIGraphicsImageRenderer(bounds: recorded, format: Self.format)
            .image { context in classView.layer.render(in: context.cgContext) }
        if let dir = ProcessInfo.processInfo.environment["EP195_SHOTS_DIR"] {
            try classImage.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("class-view.png"))
        }
        XCTAssertLessThan(try pixel(classImage, at: centre).max, 80, "the ink is drawn")
        let outlineSamples = stride(from: recordedColumn.minX + 200, to: recordedColumn.maxX - 50, by: 97).flatMap { x in
            [CGPoint(x: x, y: recordedColumn.minY + 1.5), CGPoint(x: x, y: recordedColumn.maxY - 1.5)]
        } + stride(from: recordedColumn.minY + 20, to: recordedColumn.maxY - 20, by: 83).map {
            CGPoint(x: recordedColumn.maxX - 1.5, y: $0)
        }
        let washSamples = [CGPoint(x: recordedColumn.maxX + 200, y: centre.y), CGPoint(x: centre.x, y: recordedColumn.minY - 40),
                           CGPoint(x: centre.x, y: recordedColumn.maxY + 40)]
        for point in outlineSamples + washSamples {
            XCTAssertGreaterThanOrEqual(try pixel(classImage, at: point).min, 250, "white paper at \(point) in the class view")
        }
        // The whole column is paper in the recording, its left edge too: none of it lies on the canvas beside the page.
        let leftEdge = stride(from: recordedColumn.minY + 1.5, to: recordedColumn.maxY - 1, by: 85).map {
            CGPoint(x: recordedColumn.minX + 1.5, y: $0)
        } + [CGPoint(x: recordedColumn.minX + 1.5, y: recordedColumn.maxY - 1.5)]
        for point in leftEdge {
            XCTAssertGreaterThanOrEqual(try pixel(classImage, at: point).min, 250, "the column's left edge at \(point) is on the paper")
        }

        // On the iPad itself the outline and the wash are there.
        let ipad = UIGraphicsImageRenderer(bounds: window.bounds, format: Self.format)
            .image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        if let dir = ProcessInfo.processInfo.environment["EP195_SHOTS_DIR"] {
            try ipad.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("ipad.png"))
        }
        let outlinePoint = CGPoint(x: column.midX, y: column.minY + 1)
        let outline = try pixel(ipad, at: outlinePoint)
        XCTAssertGreaterThan(Int(outline.b) - Int(outline.r), 60, "the blue outline at \(outlinePoint): \(outline)")
        let washPoint = CGPoint(x: column.maxX + 100, y: column.midY)
        XCTAssertLessThan(try pixel(ipad, at: washPoint).max, 248, "the wash over the paper outside the column")
        let inside = try pixel(ipad, at: CGPoint(x: column.midX, y: column.minY + 40))
        XCTAssertGreaterThanOrEqual(inside.min, 250, "the column itself is clear paper")

        // A scroll leaves the guide where it is on the screen.
        let scroll = try XCTUnwrap(Self.views(in: controller.pdfView).compactMap { $0 as? UIScrollView }.first)
        scroll.contentOffset.y += 300
        controller.view.layoutIfNeeded()
        XCTAssertEqual(guide.frame, controller.pdfView.frame)
        XCTAssertEqual(guide.column, column)
        try await library.close(id)
    }

    func testAGridNotebookShowsNoGuide() async throws {
        let created = await library.newGridNotebook()
        let id = try XCTUnwrap(created)
        let session = try await library.open(id)
        let controller = PDFOverlayPageController(session: session, student: StudentDisplayModel(), tools: ToolState(defaults: defaults))
        controller.loadViewIfNeeded()
        XCTAssertNil(controller.recordingColumnGuide)
        XCTAssertFalse(Self.views(in: controller.view).contains { $0 is RecordingColumnGuide })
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
        // The worksheet fits its notes to the view on its first layouts; the class view follows within a frame or two.
        spin(1)
        return window
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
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

    private struct RGB: CustomStringConvertible {
        let r: UInt8, g: UInt8, b: UInt8
        var min: UInt8 { Swift.min(r, g, b) }
        var max: UInt8 { Swift.max(r, g, b) }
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

    /// The darkest colour channel of any pixel of `image`.
    private func darkestChannel(in image: UIImage) throws -> Double {
        let cg = try XCTUnwrap(image.cgImage)
        let width = cg.width, height = cg.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        var darkest: UInt8 = 255
        for index in 0..<(width * height) { darkest = min(darkest, bytes[index * 4], bytes[index * 4 + 1], bytes[index * 4 + 2]) }
        return Double(darkest)
    }
}
