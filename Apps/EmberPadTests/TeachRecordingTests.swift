import SwiftUI
import XCTest
import UIKit
import PDFKit
import PencilKit
import EmberSyncKit
@testable import EmberPad

/// EP196 acceptance: the lasso's Teach (Recording). Beside Teach, it puts the lassoed question on a new Recording Pages
/// page (A3 blank, as New › Recording Pages makes) straight after the page in view, at the top of the recording column
/// as the iPad shows it and as wide as the column, and lands on that page with the question's top at the column's top
/// and the column's guide showing. Plain Teach is unchanged. Every worksheet and stroke here is synthetic.
@MainActor
final class TeachRecordingTests: XCTestCase {
    private var root: URL!
    private var hostWindow: UIWindow?
    private var savedTools: Data?
    /// An iPad Air's worksheet view in landscape, as `RecordingPagesTests` hosts it.
    private let viewSize = CGSize(width: 1_180, height: 732)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ep196-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        savedTools = UserDefaults.standard.data(forKey: ToolState.defaultsKey)
        UserDefaults.standard.removeObject(forKey: ToolState.defaultsKey)
    }

    override func tearDownWithError() throws {
        hostWindow?.rootViewController = nil
        hostWindow?.isHidden = true
        hostWindow = nil
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        UserDefaults.standard.removeObject(forKey: LastWorksheet.defaultsKey)
        if let savedTools { UserDefaults.standard.set(savedTools, forKey: ToolState.defaultsKey) }
        else { UserDefaults.standard.removeObject(forKey: ToolState.defaultsKey) }
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - The request

    func testTeachRecordingAsksForARecordingPageWithTheQuestionAtTheColumnsTopAndAsWideAsIt() throws {
        let session = try StudentMirrorFixture.session(.student, pages: 2, root: root)
        let controller = PDFOverlayPageController(session: session, student: StudentDisplayModel(),
                                                  tools: ToolState(defaults: try Self.defaults()))
        try host(controller, size: viewSize)
        var requests: [TeachRequest] = []
        controller.onTeach = { requests.append($0) }
        XCTAssertNil(controller.recordingColumnGuide, "an ordinary worksheet shows no column")

        let selection = controller.inkSelection
        XCTAssertTrue(selection.select(page: 0, lasso: Self.questionLoop))
        let actions = try XCTUnwrap(selection.overlay.menuActions?())
        XCTAssertEqual(actions.map(\.title), ["Teach", "Teach (Recording)"])
        try XCTUnwrap(actions.first { $0.title == "Teach (Recording)" }).perform()
        XCTAssertNil(selection.selection, "it closes the selection, as Teach does")

        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue(request.recording)
        XCTAssertEqual(request.sourcePage, 0)
        XCTAssertEqual(request.index, 1, "straight after the page the lasso was on")
        XCTAssertEqual(request.template, RecordingPages.template, "Recording Pages' own paper")
        XCTAssertNil(request.ink)

        // The column on the new page, as the PDF view will lay it out at the notes fit, from the screen's column.
        let fit = try XCTUnwrap(controller.notesFit)
        let a3 = RecordingPages.template.pageSize
        let screenColumn = try XCTUnwrap(RecordingColumn.viewColumn(
            viewSize: viewSize, paper: RecordingColumn.paperEdges(viewWidth: viewSize.width,
                                                                   pageWidth: StudentMirrorFixture.pageSize.width, scale: fit)))
        let column = try XCTUnwrap(controller.recordingColumn(onNewPageOf: RecordingPages.template))
        XCTAssertEqual(column.minX, (screenColumn.minX - (viewSize.width - a3.width * fit) / 2) / fit, accuracy: 0.01)
        XCTAssertEqual(column.width, screenColumn.width / fit, accuracy: 0.01)
        XCTAssertEqual(column.minY, TeachPage.origin(on: RecordingPages.template).y, accuracy: 0.01)
        let placed = request.excerpt.placedBounds
        XCTAssertEqual(placed.minX, column.minX, accuracy: 0.01, "on the column's left edge")
        XCTAssertEqual(placed.minY, column.minY, accuracy: 0.01, "at its top")
        XCTAssertEqual(placed.width, column.width, accuracy: 0.01, "as wide as the column")
        XCTAssertEqual(placed.width / placed.height, 380 / 32, accuracy: 0.01, "in proportion")
        XCTAssertGreaterThan(column.height - placed.height, column.height / 2, "most of the column is left to write in")
    }

    func testAQuestionTallerThanTheColumnInProportionFitsItsHeight() throws {
        let column = CGRect(x: 14.5, y: 28.6, width: 467, height: 397)
        let place = TeachPage.placement(of: CGRect(x: 40, y: 90, width: 200, height: 600), filling: column)
        let box = CGRect(x: 40, y: 90, width: 200, height: 600).applying(place)
        XCTAssertEqual(box.minX, column.minX, accuracy: 0.001)
        XCTAssertEqual(box.minY, column.minY, accuracy: 0.001)
        XCTAssertEqual(box.height, column.height, accuracy: 0.001)
        XCTAssertLessThan(box.width, column.width, "never wider than the column")
        // A small question is scaled up to the column's width.
        let small = CGRect(x: 0, y: 0, width: 100, height: 20).applying(TeachPage.placement(of: CGRect(x: 0, y: 0, width: 100, height: 20),
                                                                                           filling: column))
        XCTAssertEqual(small.width, column.width, accuracy: 0.001)
    }

    func testPlainTeachIsUnchanged() throws {
        let session = try StudentMirrorFixture.session(.student, pages: 2, root: root)
        let controller = PDFOverlayPageController(session: session, student: StudentDisplayModel(),
                                                  tools: ToolState(defaults: try Self.defaults()))
        try host(controller, size: viewSize)
        var requests: [TeachRequest] = []
        controller.onTeach = { requests.append($0) }
        XCTAssertTrue(controller.inkSelection.select(page: 0, lasso: Self.questionLoop))
        try XCTUnwrap(controller.inkSelection.overlay.menuActions?().first { $0.title == "Teach" }).perform()
        let request = try XCTUnwrap(requests.first)
        XCTAssertFalse(request.recording)
        XCTAssertEqual(request.template, .a3Squared)
        let origin = TeachPage.origin(on: .a3Squared)
        XCTAssertEqual(request.excerpt.placedBounds.minX, origin.x, accuracy: 0.01, "top left, as before")
        XCTAssertEqual(request.excerpt.placedBounds.minY, origin.y, accuracy: 0.01)
        XCTAssertEqual(request.excerpt.placedBounds.width, 380, accuracy: 0.01, "at its own size")
        let pdfPage = try XCTUnwrap(session.pdf.page(at: 0))
        let made = try XCTUnwrap(TeachPage.excerpt(lasso: Self.questionLoop, entry: try XCTUnwrap(session.page(at: 0)), page: pdfPage))
        XCTAssertEqual(request.excerpt, made.excerpt, "the same excerpt Teach made before Teach (Recording)")
        XCTAssertFalse(PageEntry(id: "t", pdfPage: nil, template: request.template, hasInk: false, excerpt: request.excerpt).isRecordingPage)
    }

    // MARK: - In the editor

    func testTeachRecordingInTheEditorAddsOneRecordingPageAfterThePageAndLandsInTheColumn() async throws {
        let (library, id) = try await makeLibrary()
        let window = try makeWindow()
        let chrome = PageChromeState()
        let presentation = PresentationState()
        presentation.mainSceneActive = true
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            EditorScreen(documentID: id, library: library, presentation: presentation, chrome: chrome)
        }.tint(Theme.tint).modifier(WorksheetFocusStatusBar()))
        await wait { library.liveSession(for: id) != nil && chrome.jumpToPage != nil }
        let first = try XCTUnwrap(library.liveSession(for: id))
        await wait { Self.renderer(in: window)?.canvases[0] != nil }
        await pause(1.0)
        let renderer = try XCTUnwrap(Self.renderer(in: window))
        XCTAssertNil(renderer.recordingColumnGuide)
        let expectedColumn = try XCTUnwrap(renderer.recordingColumn(onNewPageOf: RecordingPages.template))
        let focus = try XCTUnwrap(renderer.focusMode)
        focus.toggle()
        await pause(0.4)
        XCTAssertTrue(focus.active, "Teach Recording can be chosen from a focused worksheet")

        renderer.tools.select(.lasso)
        await pause(0.3)
        let loop = Self.ellipse(center: CGPoint(x: 230, y: 117), radii: CGSize(width: 200, height: 26))
        XCTAssertTrue(renderer.inkSelection.select(page: 0, lasso: loop))
        let actions = try XCTUnwrap(renderer.inkSelection.overlay.menuActions?())
        XCTAssertEqual(actions.map(\.title), ["Teach", "Teach (Recording)"])
        try XCTUnwrap(actions.first { $0.title == "Teach (Recording)" }).perform()

        await wait { library.liveSession(for: id).map { $0 !== first && $0.pdf.pageCount == 3 } ?? false }
        let edited = try XCTUnwrap(library.liveSession(for: id))
        XCTAssertFalse(focus.active, "recording paper restores the normal frame")
        XCTAssertEqual(edited.pdf.pageCount, 3, "one page added")
        XCTAssertEqual(edited.pages.pages.map(\.pdfPage), [0, nil, 1], "straight after the page the lasso was on")
        let entry = try XCTUnwrap(edited.page(at: 1))
        XCTAssertTrue(entry.isRecordingPage)
        XCTAssertEqual(entry.template, RecordingPages.template)
        let excerpt = try XCTUnwrap(entry.excerpt)
        XCTAssertEqual(excerpt.placedBounds.minX, expectedColumn.minX, accuracy: 0.01)
        XCTAssertEqual(excerpt.placedBounds.minY, expectedColumn.minY, accuracy: 0.01)
        XCTAssertEqual(excerpt.placedBounds.width, expectedColumn.width, accuracy: 0.01)
        let page = try XCTUnwrap(edited.pdf.page(at: 1))
        XCTAssertEqual(page.bounds(for: .cropBox).size, CGSize(width: 842, height: 1_191))

        await wait { chrome.currentPage == 1 }
        XCTAssertEqual(chrome.currentPage, 1, "it turns to the new page")
        await pause(1.0)
        let next = try XCTUnwrap(Self.renderer(in: window))
        XCTAssertEqual(next.tools.current, .pen, "with the pen in hand")
        XCTAssertTrue(next.isAtNotesFit)
        // The column's guide shows over the new page, where the column is.
        let guide = try XCTUnwrap(next.recordingColumnGuide)
        XCTAssertFalse(guide.isHidden, "the guide shows over the Recording page")
        XCTAssertFalse(focus.available)
        next.focusTapped()
        XCTAssertFalse(focus.active, "the four-finger action cannot enter Focus on Teach (Recording)")
        let column = try XCTUnwrap(guide.column)
        XCTAssertEqual(column, next.recordingViewColumn)
        // The question's box on the screen: at the column's top, on its left edge and as wide as it.
        let height = page.bounds(for: next.pdfView.displayBox).height
        let topLeft = next.pdfView.convert(CGPoint(x: excerpt.placedBounds.minX, y: height - excerpt.placedBounds.minY), from: page)
        let topRight = next.pdfView.convert(CGPoint(x: excerpt.placedBounds.maxX, y: height - excerpt.placedBounds.minY), from: page)
        XCTAssertEqual(topLeft.y, column.minY, accuracy: 0.5, "the question's top is at the column's top")
        XCTAssertEqual(topLeft.x, column.minX, accuracy: 0.5, "on the column's left edge")
        XCTAssertEqual(topRight.x, column.maxX, accuracy: 0.5, "as wide as the column")
        // The question shows there on the page: its printed text is drawn inside the column's top.
        let shown = TeachTests.render(page, scale: 1, crop: excerpt.placedBounds)
        XCTAssertGreaterThan(shown.count(in: excerpt.placedBounds, where: { r, g, b in max(r, g, b) < 120 }), 20, "the question shows")

        // Back on the A4 page the guide is gone.
        let deadline = Date().addingTimeInterval(30)
        while chrome.currentPage != 0 && Date() < deadline {
            chrome.jumpToPage?(0)
            await pause(0.5)
        }
        XCTAssertEqual(chrome.currentPage, 0)
        XCTAssertTrue(guide.isHidden, "no column over the worksheet's own page")

        // Undo after it removes the page, as Teach's does.
        XCTAssertEqual(next.pageUndo?.page, 1)
        try await library.close(id)
    }

    func testOnlyAWorksheetWithARecordingPageHasTheGuideAndOnlyOverThatPage() async throws {
        let (library, id) = try await makeLibrary()
        let session = try await library.open(id)
        let pdfPage = try XCTUnwrap(session.pdf.page(at: 0))
        let made = try XCTUnwrap(TeachPage.excerpt(lasso: Self.questionLoop, entry: try XCTUnwrap(session.page(at: 0)), page: pdfPage))
        let plain = TeachRequest(sourcePage: 0, template: TeachPage.paper, excerpt: made.excerpt, ink: nil)
        let taught = try await library.editPages(id, .teach(plain))
        XCTAssertFalse(try XCTUnwrap(taught.page(at: 1)).isRecordingPage, "plain Teach's page is not a Recording page")
        let plainController = PDFOverlayPageController(session: taught, student: StudentDisplayModel(),
                                                       tools: ToolState(defaults: try Self.defaults()))
        plainController.loadViewIfNeeded()
        XCTAssertNil(plainController.recordingColumnGuide, "a worksheet with only plain Teach pages shows no column")

        let recorded = try XCTUnwrap(TeachPage.excerpt(lasso: Self.questionLoop, entry: try XCTUnwrap(taught.page(at: 0)), page: pdfPage,
                                                       on: TeachPage.recordingPaper,
                                                       filling: CGRect(x: 14.5, y: 28.6, width: 467, height: 397)))
        let withRecording = try await library.editPages(id, .teach(TeachRequest(sourcePage: 2, template: TeachPage.recordingPaper,
                                                                                excerpt: recorded.excerpt, ink: nil, recording: true)))
        XCTAssertEqual(withRecording.pages.pages.map(\.isRecordingPage), [false, false, false, true])
        let controller = PDFOverlayPageController(session: withRecording, student: StudentDisplayModel(),
                                                  tools: ToolState(defaults: try Self.defaults()))
        try host(controller, size: viewSize)
        let guide = try XCTUnwrap(controller.recordingColumnGuide)
        XCTAssertTrue(guide.isHidden, "not over the worksheet's own page")
        controller.goToPage(3)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertFalse(guide.isHidden, "over the Recording page")
        controller.goToPage(1)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertTrue(guide.isHidden, "not over plain Teach's page")
        try await library.close(id)
    }

    // MARK: - Helpers

    /// The first question line of `StudentMirrorFixture`'s page, as `TeachTests` lassoes it.
    private static let questionLoop: [CGPoint] = {
        let rect = CGRect(x: 40, y: 92, width: 380, height: 32)
        return [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.maxY),
                CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.minY)]
    }()

    private static func defaults() throws -> UserDefaults {
        try XCTUnwrap(UserDefaults(suiteName: "EmberPadTests.TeachRecording.\(UUID().uuidString)"))
    }

    private static func ellipse(center: CGPoint, radii: CGSize) -> [CGPoint] {
        (0...72).map { index in
            let angle = CGFloat(index) / 72 * 2 * .pi
            return CGPoint(x: center.x + radii.width * cos(angle), y: center.y + radii.height * sin(angle))
        }
    }

    private static func renderer(in window: UIWindow) -> PDFOverlayPageController? {
        views(in: window).lazy.compactMap { $0.next as? PDFOverlayPageController }.first
    }

    private static func views(in view: UIView) -> [UIView] {
        [view] + view.subviews.flatMap { views(in: $0) }
    }

    /// A synthetic student worksheet of two A4 pages, as `TeachScreenshotTests` makes it.
    private func makeLibrary() async throws -> (LibraryController, UUID) {
        let store = try LibraryStore(root: root.appendingPathComponent("Library", isDirectory: true))
        let data = PageNavigationScreenshotTests.worksheet(title: "Synthetic Worksheet", pages: 2)
        let publication = try Publication(subject: "Synthetic Subject", classTag: nil, paperKey: PaperKey(rawValue: "synthetic-paper"),
                                          role: .student, title: "Synthetic Worksheet")
        let entry = try ManifestEntry(source: SourcePath(classFolder: "Synthetic Subject", relativePath: "student.pdf"),
                                      sha256: ContentHash.digest(data), size: Int64(data.count), modifiedAt: Date(),
                                      publication: publication)
        let record = try await store.importPDF(data: data, entry: entry, pageCount: 2)
        let library = LibraryController(store: store, inbox: root.appendingPathComponent("Inbox", isDirectory: true))
        await library.refresh()
        return (library, record.id)
    }

    private func makeWindow() throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication })
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .light
        window.isHidden = false
        window.makeKeyAndVisible()
        hostWindow = window
        return window
    }

    private func host(_ controller: UIViewController, size: CGSize) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication })
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = controller
        window.isHidden = false
        hostWindow = window
        controller.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(1))
    }

    private func wait(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(60)
        while !condition() && Date() < deadline { await pause(0.1) }
    }

    private func pause(_ seconds: TimeInterval) async {
        try? await Task.sleep(for: .seconds(seconds))
    }
}
