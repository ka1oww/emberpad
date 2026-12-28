import SwiftUI
import XCTest
import UIKit
import PDFKit
import PencilKit
import EmberSyncKit
@testable import EmberPad

/// EP245: a sync brings new bytes for the worksheet that is open in the real editor. Its ink goes to the Mac, and then
/// the new pages take its place on the canvas; if anything is in the way, the worksheet and its ink stay as they are
/// and writing goes on. The Mac is the in-test `SyntheticMac`; every PDF and name is synthetic.
@MainActor
final class OpenWorksheetUpdateTests: XCTestCase {
    private var root: URL!
    private var store: LibraryStore!
    private var library: LibraryController!
    private var mac: SyntheticMac!
    private var sync: SyncClient!
    private var presentation: PresentationState!
    private var chrome: PageChromeState!
    private var hostWindow: UIWindow?
    private let generatedAt = Date(timeIntervalSince1970: 1_793_900_000)

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ep245-\(UUID().uuidString)", isDirectory: true)
        UserDefaults.standard.removeObject(forKey: ReadingPositions.defaultsKey)
        mac = SyntheticMac()
        mac.backups = SyntheticBackupFolder()
        try relaunch()
    }

    override func tearDown() async throws {
        await closeEditor()
        hostWindow?.isHidden = true
        hostWindow = nil
        UserDefaults.standard.removeObject(forKey: LastWorksheet.defaultsKey)
        UserDefaults.standard.removeObject(forKey: ReadingPositions.defaultsKey)
        try? FileManager.default.removeItem(at: root)
    }

    private lazy var credential = try! PairingCredential.generate()

    /// The app as it starts, on the library already on disk.
    private func relaunch() throws {
        store = try LibraryStore(root: root.appendingPathComponent("Library", isDirectory: true))
        let folder = LibrarySyncFolder(root: root.appendingPathComponent("Sync", isDirectory: true))
        library = LibraryController(store: store, inbox: root.appendingPathComponent("Inbox", isDirectory: true), syncFolder: folder,
                                    homeworkMarks: HomeworkMarks(url: root.appendingPathComponent("Homework/kept.json")))
        library.quietAfterInk = 0
        let mac = self.mac!, credential = self.credential
        sync = SyncClient(library: library, folder: folder, credential: { credential }, connect: { _ in try await mac.connect() },
                          defaults: UserDefaults(suiteName: "ep245-\(UUID().uuidString)")!,
                          backupLedger: root.appendingPathComponent("Backup/ledger.json"))
    }

    private func syncOnce() async {
        sync.sync()
        await sync.waitUntilIdle()
    }

    /// Worksheet and Teacher copy synced, with `ink` on the worksheet's second page and on the Teacher copy's first.
    private func syncPair() async throws -> (student: UUID, teacher: UUID) {
        mac.publish([("sheet", 3)], teachers: ["sheet"], generatedAt: generatedAt)
        await syncOnce()
        let documents = try await store.documents()
        let student = try XCTUnwrap(documents.first { $0.role == .student }).id
        let teacher = try XCTUnwrap(documents.first { $0.role == .teacher }).id
        try await store.saveDrawing(Self.ink(at: 60).dataRepresentation(), documentID: student, page: 1, hasInk: true)
        try await store.saveDrawing(Self.ink(at: 90).dataRepresentation(), documentID: teacher, page: 0, hasInk: true)
        return (student, teacher)
    }

    private func revise() {
        mac.publish([("sheet", 5)], teachers: ["sheet"], generatedAt: generatedAt.addingTimeInterval(60))
    }

    func testBothOpenCopiesAreUpdatedInTheEditorAndTakeInkAgain() async throws {
        let ids = try await syncPair()
        let flip = try await openEditor(ids.student)
        try await show(page: 1)
        let before = try XCTUnwrap(flip.studentSession)
        XCTAssertTrue(before.hasAnyInk)

        revise()
        await syncOnce()

        XCTAssertNil(sync.notice)
        let documents = try await store.documents()
        XCTAssertEqual(documents.count, 2, "no copy beside either")
        let session = try XCTUnwrap(flip.studentSession)
        XCTAssertFalse(session === before)
        XCTAssertTrue(before.isRetired)
        XCTAssertEqual(session.pdf.pageCount, 5)
        XCTAssertFalse(session.hasAnyInk)
        XCTAssertTrue(library.liveSession(for: ids.student) === session, "saves and export reach the session shown")
        XCTAssertEqual(flip.teacherSession?.pdf.pageCount, 6)
        XCTAssertEqual(flip.teacherSession?.hasAnyInk, false)
        await pause(0.5)
        XCTAssertEqual(chrome.currentPage, 1, "still on the page it was on")
        let packages = try XCTUnwrap(mac.backups?.received).filter { $0.header.kind == .ink }.map(\.bytes).map(InkPackage.decode)
        XCTAssertEqual(Set(packages.map(\.pdfSHA256)).count, 2, "both copies' ink is on the Mac")

        // Writing goes on, on the new pages.
        let renderer = try XCTUnwrap(flip.studentRenderer as? PDFOverlayPageController)
        XCTAssertTrue(renderer.pdfView.isUserInteractionEnabled)
        XCTAssertEqual((flip.teacherRenderer as? PDFOverlayPageController)?.pdfView.isUserInteractionEnabled, true)
        session.update(Self.ink(at: 200), page: 4)
        try await library.flush()
        let saved = try await store.drawing(documentID: ids.student, page: 4)
        XCTAssertEqual(try PKDrawing(data: XCTUnwrap(saved)).strokes.count, 1)
        // The old session can no longer reach the file.
        before.update(Self.ink(at: 10), page: 0)
        try await before.flush()
        let stale = try await store.drawing(documentID: ids.student, page: 0)
        XCTAssertNil(stale)
        flip.flip()
        await pause(0.4)
        XCTAssertEqual(flip.shown, .teacher, "the Teacher button still turns the page over")
    }

    func testAnUpdateWhileTheTeacherCopyIsShownTurnsBackToTheWorksheet() async throws {
        let ids = try await syncPair()
        let flip = try await openEditor(ids.student)
        flip.flip()
        await pause(0.4)
        XCTAssertEqual(flip.shown, .teacher)
        revise()
        await syncOnce()
        XCTAssertEqual(flip.shown, .student)
        XCTAssertEqual(flip.studentSession?.pdf.pageCount, 5)
        XCTAssertEqual(flip.teacherSession?.pdf.pageCount, 6)
        XCTAssertNil(sync.notice)
    }

    /// The Pencil on the glass, and a Mac that does not take the ink: the open worksheet stays as it is, still taking
    /// ink, and the next sync updates it.
    func testTheOpenWorksheetStaysWhileThePencilIsDownOrTheMacRefuses() async throws {
        let ids = try await syncPair()
        let flip = try await openEditor(ids.student)
        let session = try XCTUnwrap(flip.studentSession)
        let renderer = try XCTUnwrap(flip.studentRenderer as? PDFOverlayPageController)
        revise()

        let touch = PencilTouchStub(window: try XCTUnwrap(hostWindow), view: renderer.pdfView, at: CGPoint(x: 200, y: 300))
        renderer.pencilTouch = touch
        await syncOnce()
        try await assertUntouched(flip, session, ids)
        touch.stubPhase = .ended
        renderer.pencilTouch = nil

        let backups = mac.backups
        mac.backups = nil
        await syncOnce()
        try await assertUntouched(flip, session, ids)
        XCTAssertEqual(sync.notice, SyncClient.waitingNotice(2))

        mac.backups = backups
        await syncOnce()
        XCTAssertEqual(flip.studentSession?.pdf.pageCount, 5)
        XCTAssertNil(sync.notice)
    }

    /// Writing on the worksheet also holds back an update of the Teacher copy under it, and the other way round.
    func testWritingOnOneCopyHoldsBackBoth() async throws {
        let ids = try await syncPair()
        let flip = try await openEditor(ids.student)
        library.quietAfterInk = 300
        revise()
        // The new pages arrive; nothing may change yet.
        library.holdsUpdates = { true }
        await syncOnce()
        library.holdsUpdates = { false }
        for copy in [ClassCopy.student, .teacher] {
            try ageSavedInk()
            let ready = await library.inkClearRequests()
            XCTAssertEqual(Set(ready.map(\.documentID)), [ids.student, ids.teacher])
            let session = try XCTUnwrap(copy == .student ? flip.studentSession : flip.teacherSession)
            session.update(Self.ink(at: 150), page: 2)
            await syncOnce()
            XCTAssertEqual(flip.studentSession?.pdf.pageCount, 3, "\(copy) was just written on")
            XCTAssertEqual(flip.teacherSession?.pdf.pageCount, 4, "\(copy) was just written on")
            XCTAssertEqual(library.waitingUpdates.count, 2)
        }
        try ageSavedInk()
        await syncOnce()
        XCTAssertEqual(flip.studentSession?.pdf.pageCount, 5)
        XCTAssertEqual(flip.teacherSession?.pdf.pageCount, 6)
    }

    /// Makes every saved page of ink look ten minutes old.
    private func ageSavedInk() throws {
        let files = FileManager.default.enumerator(at: root.appendingPathComponent("Library"), includingPropertiesForKeys: nil)
        var aged = 0
        for case let file as URL in try XCTUnwrap(files) where file.pathExtension == "drawing" {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -600)], ofItemAtPath: file.path)
            aged += 1
        }
        XCTAssertGreaterThanOrEqual(aged, 2)
    }

    /// A stroke written after the Mac took the ink and before the update: that worksheet keeps every stroke.
    func testInkWrittenAfterTheBackupIsNeverCleared() async throws {
        let ids = try await syncPair()
        let flip = try await openEditor(ids.student)
        let session = try XCTUnwrap(flip.studentSession)
        library.holdsUpdates = { true }
        revise()
        await syncOnce()
        library.holdsUpdates = { false }

        for savedFirst in [false, true] {
            // As every sync does before it backs up.
            try await library.flush()
            let requests = await library.inkClearRequests().filter { $0.documentID == ids.student }
            XCTAssertEqual(requests.count, 1)
            let backup = InkBackupQueue(store: store, ledgerURL: root.appendingPathComponent("by-hand-\(savedFirst).json"),
                                        serviceID: credential.serviceID, flatten: FlattenedExport.backupRenderer(store: store))
            let queue = ConfirmedInkQueue(store: store, backup: backup, requests: requests)
            var strokes = 0
            while let upload = await queue.next() {
                // Every backup is followed by one more stroke, saved or not, before the Mac's answer.
                strokes += 1
                session.update(Self.ink(at: 100 + CGFloat(strokes) * 7), page: savedFirst ? 2 : 0)
                if savedFirst { try await library.flush() }
                await queue.confirmed(upload)
            }
            let cleared = await queue.cleared
            XCTAssertTrue(cleared.isEmpty)
            XCTAssertTrue(flip.studentSession === session)
            XCTAssertFalse(session.isRetired)
            let renderer = try XCTUnwrap(flip.studentRenderer as? PDFOverlayPageController)
            XCTAssertTrue(renderer.pdfView.isUserInteractionEnabled, "writing goes on")
        }
        try await library.flush()
        for page in [0, 1, 2] {
            let kept = try await store.drawing(documentID: ids.student, page: page)
            XCTAssertNotNil(kept, "page \(page) keeps its ink")
        }
        let record = try await store.document(ids.student)
        XCTAssertEqual(record.pageCount, 3)
    }

    /// The iPad starts again on the worksheet it was left on, and the launch sync brings its update.
    func testAWorksheetReopenedAtLaunchIsUpdatedByTheLaunchSync() async throws {
        let ids = try await syncPair()
        _ = try await openEditor(ids.student)
        revise()
        // The app is stopped with the worksheet open; nothing closes it.
        hostWindow?.rootViewController = nil
        await pause(0.4)
        try relaunch()
        // The launch sync runs while the worksheet opens: whichever comes first, one sync more at most finishes it.
        sync.sync()
        let flip = try await openEditor(ids.student)
        await sync.waitUntilIdle()
        if sync.notice != nil { await syncOnce() }
        XCTAssertNil(sync.notice)
        XCTAssertEqual(flip.studentSession?.pdf.pageCount, 5)
        XCTAssertEqual(flip.teacherSession?.pdf.pageCount, 6)
        XCTAssertEqual(flip.studentSession?.isRetired, false)
        let count = try await store.documents().count
        XCTAssertEqual(count, 2)
    }

    /// EP248: homework marks go with the bytes they were made for. The old pages keep theirs for as long as they are
    /// shown, also when the new version's have come already; the new pages show their own from the start, or none.
    func testHomeworkMarksChangeWithTheOpenWorksheetsUpdate() async throws {
        let old = CGRect(x: 40, y: 100, width: 12, height: 12), new = CGRect(x: 120, y: 200, width: 12, height: 12)
        func publish(pages: Int, after seconds: TimeInterval, marks: [(page: Int, label: CGRect)]) {
            mac.publish([("sheet", pages)], teachers: ["sheet"], generatedAt: generatedAt.addingTimeInterval(seconds)) { entry in
                guard entry.role == .student, let paper = entry.paperKey, !marks.isEmpty else { return nil }
                return try! HomeworkInstruction(
                    id: "2027-01-15-1600-a", paperKey: paper, sha256: entry.sha256, lessonStart: self.generatedAt,
                    lessonEnd: self.generatedAt.addingTimeInterval(3_600), clearInkBefore: self.generatedAt,
                    marks: marks.enumerated().map { number, mark in
                        try HomeworkMark(question: "\(number + 1)", page: mark.page, top: mark.label.minY,
                                         label: HomeworkLabel(left: mark.label.minX, top: mark.label.minY, right: mark.label.maxX, bottom: mark.label.maxY))
                    })
            }
        }
        let ids = try await syncPair()
        publish(pages: 3, after: 1, marks: [(1, old)])
        await syncOnce()
        let flip = try await openEditor(ids.student)
        try await show(page: 1)
        try await assertMarks(flip, [1: old], "before the update")

        // The new version and its marks are on the iPad, and the update has to wait.
        library.holdsUpdates = { true }
        publish(pages: 5, after: 60, marks: [(1, new), (4, new)])
        await syncOnce()
        XCTAssertEqual(library.waitingUpdates.count, 2)
        XCTAssertEqual(flip.studentSession?.pdf.pageCount, 3)
        try await assertMarks(flip, [1: old], "while the update waits")

        library.holdsUpdates = { false }
        await syncOnce()
        XCTAssertEqual(flip.studentSession?.pdf.pageCount, 5)
        try await assertMarks(flip, [1: new, 4: new], "updated")

        // The next version has no homework yet, and the Mac lists none for the one before it either.
        publish(pages: 4, after: 120, marks: [])
        await syncOnce()
        XCTAssertEqual(flip.studentSession?.pdf.pageCount, 4)
        try await assertMarks(flip, [:], "updated without homework")
        publish(pages: 4, after: 180, marks: [(1, new)])
        await syncOnce()
        try await assertMarks(flip, [1: new], "its homework came later")

        await closeEditor()
        try relaunch()
        try await assertMarks(openEditor(ids.student), [1: new], "after a relaunch")
    }

    // MARK: - Helpers

    /// The worksheet's session, the page's own view and what the class gets all show `labels` marked, by page, and nothing else.
    private func assertMarks(_ flip: CopyFlip, _ labels: [Int: CGRect], _ label: String, line: UInt = #line) async throws {
        await pause(0.5)
        let session = try XCTUnwrap(flip.studentSession, line: line), page = chrome.currentPage
        XCTAssertEqual(session.homeworkMarks.keys.sorted(), labels.keys.sorted(), label, line: line)
        for (page, box) in labels {
            let marks = session.homeworkMarks[page] ?? []
            XCTAssertEqual(marks.count, 1, label, line: line)
            XCTAssertTrue(marks.first.map { $0.contains(box) && box.insetBy(dx: -6, dy: -6).contains($0) } == true, "\(label): \(marks)", line: line)
        }
        let renderer = try XCTUnwrap(flip.studentRenderer as? PDFOverlayPageController, line: line)
        let overlay = try XCTUnwrap(renderer.canvases[page]?.superview?.superview as? PageOverlayView, line: line)
        XCTAssertEqual(overlay.marksView?.boxes ?? [], session.homeworkMarks[page] ?? [], "\(label), on the page", line: line)
        let snapshot = try XCTUnwrap(presentation.student.snapshot, line: line)
        XCTAssertEqual(snapshot.pageIndex, page, label, line: line)
        XCTAssertEqual(snapshot.homeworkMarks, session.homeworkMarks[page] ?? [], "\(label), for the class", line: line)
        XCTAssertEqual(flip.teacherSession?.homeworkMarks, [:], "\(label), the Teacher copy", line: line)
    }

    private func assertUntouched(_ flip: CopyFlip, _ session: DocumentSession, _ ids: (student: UUID, teacher: UUID),
                                 line: UInt = #line) async throws {
        XCTAssertTrue(flip.studentSession === session, line: line)
        XCTAssertFalse(session.isRetired, line: line)
        XCTAssertEqual((flip.studentRenderer as? PDFOverlayPageController)?.pdfView.isUserInteractionEnabled, true, line: line)
        let record = try await store.document(ids.student)
        XCTAssertEqual(record.pageCount, 3, line: line)
        let ink = try await store.drawing(documentID: ids.student, page: 1)
        XCTAssertNotNil(ink, line: line)
        let count = try await store.documents().count
        XCTAssertEqual(count, 2, line: line)
    }

    private static func ink(at x: CGFloat) -> PKDrawing {
        let points = [CGPoint(x: x, y: 40), CGPoint(x: x + 60, y: 90)].enumerated().map { index, place in
            PKStrokePoint(location: place, timeOffset: Double(index) * 0.1, size: CGSize(width: 4, height: 4), opacity: 1,
                          force: 1, azimuth: 0, altitude: .pi / 2)
        }
        return PKDrawing(strokes: [PKStroke(ink: PKInk(.pen, color: .black),
                                            path: PKStrokePath(controlPoints: points, creationDate: Date(timeIntervalSince1970: 0)))])
    }

    private func openEditor(_ id: UUID) async throws -> CopyFlip {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication })
        let window = hostWindow ?? UIWindow(windowScene: scene)
        window.isHidden = false
        window.makeKeyAndVisible()
        hostWindow = window
        chrome = PageChromeState()
        presentation = PresentationState()
        presentation.mainSceneActive = true
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            EditorScreen(documentID: id, library: library, presentation: presentation, chrome: chrome)
        })
        var flip: CopyFlip?
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            flip = TeacherCopyFlipTests.flipController(in: window)?.owner
            if flip?.hasTeacherCopy == true, presentation.lessonInk.openWorksheet?.teacherID != nil { break }
            await pause(0.05)
        }
        await pause(0.6)
        return try XCTUnwrap(flip)
    }

    private func closeEditor() async {
        hostWindow?.rootViewController = nil
        await pause(0.4)
    }

    private func show(page: Int) async throws {
        let deadline = Date().addingTimeInterval(20)
        while chrome.currentPage != page && Date() < deadline {
            chrome.jumpToPage?(page)
            await pause(0.3)
        }
        XCTAssertEqual(chrome.currentPage, page)
    }

    private func pause(_ seconds: TimeInterval) async { try? await Task.sleep(for: .seconds(seconds)) }
}
