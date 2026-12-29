import PencilKit
import XCTest
@testable import EmberPad

/// EP108: PencilKit's own selection stays off on every page. A finger tap on a page with ink brought up PencilKit's
/// "Select All / Insert Space" menu, and a double tap or a press selected ink outside EmberPad's lasso and undo;
/// `FingerOnInkUITests` drives those real touches. These check that the recognisers that did it are still there under
/// PencilKit's names, and stay off whatever the tool and the read-only switch do, so a PencilKit that renames them or
/// turns them back on fails here too.
@MainActor
final class PencilKitSelectionOffTests: XCTestCase {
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

    func testPencilKitsOwnSelectionStaysOffWhateverTheToolAndReadOnly() throws {
        let (controller, tools) = try page()
        check(controller, "as the page opens")
        for tool in [WorksheetTool.lasso, .highlighter, .eraser, .laser, .shape, .pen] {
            tools.select(tool)
            HoldPage.turn(0.1)
            check(controller, "with the \(tool) chosen")
        }
        controller.setReadOnly(true)
        HoldPage.turn(0.1)
        check(controller, "read-only")
        controller.setReadOnly(false)
        HoldPage.turn(0.1)
        check(controller, "writable again")
        // A touch focuses its page first, which settles the input rules again.
        for canvas in controller.canvases.values {
            controller.focus(canvas)
            HoldPage.turn(0.05)
            check(controller, "with page \(controller.canvases.first { $0.value === canvas }?.key ?? -1) focused")
        }
    }

    /// EP253: a page coming on screen makes its spare live pen layer, a PencilKit canvas of its own, a turn of the main
    /// queue later. When the worksheet had already appeared by then, nothing settled the input rules after it, and the
    /// layer's selection recognisers stayed on. Here the rules always settle first, and the layer is made after.
    func testPencilKitsSelectionIsOffOnALayerMadeAfterThePageOpened() throws {
        let (controller, _) = try page()
        let pdfPage = try XCTUnwrap(controller.pdfView.document?.page(at: 0))
        // A canvas lies in its page's ink view, and that in the overlay PDFKit was given.
        let old = try XCTUnwrap(controller.canvases[0]?.superview?.superview as? PageOverlayView)
        let holder = try XCTUnwrap(old.superview)
        // The page leaves the screen and comes back, with a new canvas.
        controller.pdfView(controller.pdfView, willEndDisplayingOverlayView: old, for: pdfPage)
        old.removeFromSuperview()
        let overlay = try XCTUnwrap(controller.pdfView(controller.pdfView, overlayViewFor: pdfPage) as? PageOverlayView)
        overlay.frame = old.frame
        holder.addSubview(overlay)
        let canvas = overlay.inkView.canvas
        // As `viewDidAppear` does.
        controller.focus(canvas)
        XCTAssertEqual(Self.livePenLayers(on: canvas), 0, "the rules settled before the layer was made")
        check(controller, "with the page back on screen")
        HoldPage.turn(0.3)
        XCTAssertEqual(Self.livePenLayers(on: canvas), 1, "the layer is made after")
        check(controller, "with the layer made after the rules settled")
    }

    /// The PencilKit canvases on `canvas` that only show ink, not the capture canvas the Pencil writes on.
    private static func livePenLayers(on canvas: PKCanvasView) -> Int {
        canvas.subviews.filter { $0 is PKCanvasView && !$0.isUserInteractionEnabled }.count
    }

    /// EP117: the Pencil's side of PencilKit's selection (its Pencil long-press, its lasso and the drags on a selection
    /// it made) is off too, with the lasso chosen and after the pages' canvases are redrawn for a zoom or a new page
    /// comes on screen, so a Pencil held still for a straight line can never start PencilKit's selection and take the
    /// next touch from EmberPad's lasso.
    func testPencilKitsPencilSelectionStaysOffAfterZoomAndPageChange() throws {
        let (controller, tools) = try page()
        for name in ["com.apple.PencilKit.pencilLongPress", "com.apple.PencilKit.lasso", "com.apple.PencilKit.knobDrag",
                     "com.apple.PencilKit.knobBrush", "com.apple.PencilKit.noOpTap"] {
            XCTAssertTrue(PDFOverlayPageController.pencilKitSelectionRecognizers.contains(name), "\(name) is turned off")
        }
        tools.select(.lasso)
        HoldPage.turn(0.1)
        check(controller, "with the lasso chosen")
        let fit = controller.pdfView.scaleFactor
        for zoom in [2.0, 1.0] {
            controller.pdfView.scaleFactor = fit * zoom
            controller.updateInkScale()
            HoldPage.turn(0.3)
            check(controller, "after a zoom to \(zoom)x")
        }
        controller.goToPage(1)
        HoldPage.turn(0.5)
        check(controller, "after going to page 2")
        tools.select(.pen)
        HoldPage.turn(0.1)
        check(controller, "with the pen chosen on page 2")
    }

    private func check(_ controller: PDFOverlayPageController, _ when: String, file: StaticString = #filePath,
                       line: UInt = #line) {
        XCTAssertFalse(controller.canvases.isEmpty, file: file, line: line)
        for (index, canvas) in controller.canvases {
            let found = Self.selectionRecognizers(in: canvas)
            XCTAssertEqual(Set(found.compactMap(\.name)), PDFOverlayPageController.pencilKitSelectionRecognizers,
                           "page \(index) \(when): PencilKit's selection recognisers are found by name", file: file, line: line)
            XCTAssertEqual(found.filter(\.isEnabled).compactMap(\.name), [], "page \(index) \(when): all off",
                           file: file, line: line)
        }
    }

    /// PencilKit's own recognisers inside `canvas` that `PDFOverlayPageController` turns off.
    private static func selectionRecognizers(in canvas: PKCanvasView) -> [UIGestureRecognizer] {
        var found: [UIGestureRecognizer] = []
        var views = canvas.subviews
        while let view = views.popLast() {
            found += (view.gestureRecognizers ?? []).filter {
                PDFOverlayPageController.pencilKitSelectionRecognizers.contains($0.name ?? "")
            }
            views += view.subviews
        }
        return found
    }

    /// A worksheet on screen with the pen, its first page holding a few lines of ink.
    private func page() throws -> (PDFOverlayPageController, ToolState) {
        let suiteName = "EmberPadTests.EP108.Selection.\(UUID().uuidString)"
        suiteNames.append(suiteName)
        let tools = ToolState(defaults: UserDefaults(suiteName: suiteName)!)
        tools.select(.pen)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ep108-\(UUID().uuidString)", isDirectory: true)
        roots.append(root)
        let session = try StudentMirrorFixture.session(.student, pages: 2, root: root)
        session.update(PKDrawing(strokes: InkKeepsEveryStrokeTests.handwriting(count: 20)), page: 0)
        let controller = PDFOverlayPageController(session: session, student: StudentDisplayModel(), tools: tools)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication })
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 820, height: 1180)
        window.rootViewController = controller
        window.isHidden = false
        windows.append(window)
        let deadline = Date().addingTimeInterval(3)
        while controller.canvases[0]?.window == nil, Date() < deadline { HoldPage.turn(0.05) }
        HoldPage.turn(0.5)
        return (controller, tools)
    }
}
