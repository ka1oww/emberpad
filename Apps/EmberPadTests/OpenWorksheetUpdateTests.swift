import SwiftUI
import XCTest
import UIKit
import PDFKit
import PencilKit
import EmberSyncKit
@testable import EmberPad

/// EP245: a sync brings new bytes for the worksheet that is open in the real editor. Its ink goes to the Mac, and then
/// the new pages take its place on the canvas; if anything is in the way, the worksheet and its ink stay as they are
/// and writing goes on. EP249: the same way, its old ink goes for the next lesson. The Mac is the in-test `SyntheticMac`; every PDF and name is synthetic.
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

    // MARK: - Old ink cleared for the next lesson (EP249)

    /// The worksheet is left open after class. The next sync clears it where it is: the same worksheet on the same page,
    /// with only the homework marked; the Teacher copy, the undo of the open page and the editor's own saves bring nothing
    /// back; and what is written then stays, whatever the Mac says again.
    func testTheOldInkOfTheOpenWorksheetGoesForTheNextLesson() async throws {
        let ids = try await syncPair()
        let flip = try await openEditor(ids.student)
        try await show(page: 1)
        let before = try XCTUnwrap(flip.studentSession)
        // Strokes of last week on the open page, with their undo steps.
        let old = try XCTUnwrap(flip.studentRenderer as? PDFOverlayPageController)
        old.clearInk(onPage: 1)
        await pause(0.6)
        let undo = try XCTUnwrap(old.canvases[1]?.undoManager)
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        await pause(0.3)
        XCTAssertTrue(before.hasAnyInk)
        XCTAssertTrue(undo.canRedo)
        try await library.flush()
        try ageSavedInk()

        publishHomework(after: 60)
        await syncOnce()
        XCTAssertNil(sync.notice)
        let session = try XCTUnwrap(flip.studentSession)
        XCTAssertFalse(session === before)
        XCTAssertTrue(before.isRetired)
        XCTAssertFalse(session.hasAnyInk)
        XCTAssertTrue(library.liveSession(for: ids.student) === session)
        XCTAssertEqual(session.homeworkMarks.keys.sorted(), [1])
        XCTAssertEqual(flip.teacherSession?.hasAnyInk, true, "the Teacher copy keeps its ink")
        let documents = try await store.documents()
        XCTAssertEqual(Set(documents.map(\.id)), [ids.student, ids.teacher], "never a second copy")
        XCTAssertEqual(documents.first { $0.id == ids.student }?.hasInk, false)
        await pause(0.5)
        XCTAssertEqual(chrome.currentPage, 1, "still on the page it was on")
        let packages = try XCTUnwrap(mac.backups?.received).filter { $0.header.kind == .ink && $0.header.documentID == ids.student }
        XCTAssertEqual(try packages.map { try InkPackage.decode($0.bytes).pages.map(\.page) }, [[1]], "all of it is on the Mac")

        // Nothing brings it back: not undo or redo, not the pages that went, not their saves.
        let renderer = try XCTUnwrap(flip.studentRenderer as? PDFOverlayPageController)
        XCTAssertFalse(renderer === old)
        XCTAssertFalse(undo.canUndo || undo.canRedo)
        let next = try XCTUnwrap(renderer.canvases[1]?.undoManager)
        XCTAssertFalse(next.canUndo || next.canRedo)
        before.update(Self.ink(at: 10), page: 0)
        try await before.flush()
        try await assertSavedInk(ids.student, [0, 0, 0])

        // Class: he writes, and the same instruction comes with every sync.
        XCTAssertTrue(renderer.pdfView.isUserInteractionEnabled)
        session.update(Self.ink(at: 200, made: Date()), page: 1)
        for minute in 2...3 {
            publishHomework(after: TimeInterval(minute) * 60)
            await syncOnce()
        }
        XCTAssertTrue(flip.studentSession === session)
        try await assertSavedInk(ids.student, [0, 1, 0])
        await closeEditor()
        try relaunch()
        await syncOnce()
        try await assertSavedInk(ids.student, [0, 1, 0])
    }

    /// Presenting, recording, the Pencil on the glass, ink of the last five minutes, a Mac that does not take the backup:
    /// each leaves the open worksheet as it is, and the line under Mac sync says that it waits. Once nothing is in the way
    /// the quiet check clears it, with nothing new on the Mac and the worksheet still open.
    func testOldInkWaitsWhileTheWorksheetIsInUse() async throws {
        let ids = try await syncPair()
        let flip = try await openEditor(ids.student)
        let session = try XCTUnwrap(flip.studentSession)
        let renderer = try XCTUnwrap(flip.studentRenderer as? PDFOverlayPageController)
        try ageSavedInk()
        publishHomework(after: 60)
        func waits(_ why: String, looksAgain: Bool = true, line: UInt = #line) async throws {
            await syncOnce()
            try await assertUntouched(flip, session, ids, line: line)
            XCTAssertEqual(sync.notice, SyncClient.oldInkNotice(1), why, line: line)
            XCTAssertEqual(session.homeworkMarks.keys.sorted(), [1], "\(why): the homework is marked all the same", line: line)
            XCTAssertEqual(library.inkClearWaitsForWriting, looksAgain, why, line: line)
            let check = await sync.checkForChanges()
            XCTAssertEqual(check, .unchanged, why, line: line)
            try await assertUntouched(flip, session, ids, line: line)
        }

        library.holdsUpdates = { true }
        try await waits("presenting or recording")
        XCTAssertFalse(library.inkClearIsLookedAtAgain, "not asked for while the class watches")
        library.holdsUpdates = { false }

        let touch = PencilTouchStub(window: try XCTUnwrap(hostWindow), view: renderer.pdfView, at: CGPoint(x: 200, y: 300))
        renderer.pencilTouch = touch
        try await waits("the Pencil is down")
        touch.stubPhase = .ended
        renderer.pencilTouch = nil

        library.quietAfterInk = 300
        try age(ids.teacher, by: 60)
        try await waits("the other copy was written on a minute ago")
        try ageSavedInk()

        let backups = mac.backups
        mac.backups = nil
        try await waits("the Mac took no backup", looksAgain: false)
        mac.backups = backups

        library.holdsUpdates = { true }
        try await waits("presenting again")
        library.holdsUpdates = { false }
        XCTAssertTrue(library.inkClearIsLookedAtAgain)
        let check = await sync.checkForChanges()
        XCTAssertEqual(check, .synced)
        XCTAssertNil(sync.notice)
        XCTAssertEqual(flip.studentSession?.hasAnyInk, false)
        try await assertSavedInk(ids.student, [0, 0, 0])
        XCTAssertFalse(library.inkClearWaitsForWriting && library.inkClearIsLookedAtAgain && flip.studentSession === session)
    }

    /// Class or a recording begins while the sync runs: before the backup, once the Mac has it, or while the last strokes
    /// land. Each leaves the open worksheet with its ink, and writing goes on.
    func testClassStartingAtAnyMomentOfTheSyncStopsTheClearing() async throws {
        let ids = try await syncPair()
        let flip = try await openEditor(ids.student)
        let session = try XCTUnwrap(flip.studentSession)
        try ageSavedInk()
        publishHomework(after: 60)
        for moment in 1...3 {
            var asked = 0
            library.holdsUpdates = {
                asked += 1
                return asked >= moment
            }
            await syncOnce()
            XCTAssertEqual(asked, moment, "the clearing stopped the first time class was on")
            try await assertUntouched(flip, session, ids)
            XCTAssertEqual(sync.notice, SyncClient.oldInkNotice(1), "moment \(moment)")
            XCTAssertEqual((flip.studentRenderer as? PDFOverlayPageController)?.pdfView.isUserInteractionEnabled, true)
        }
        library.holdsUpdates = { false }
        await syncOnce()
        XCTAssertNil(sync.notice)
        try await assertSavedInk(ids.student, [0, 0, 0])
    }

    /// Each page answers for itself. One with a stroke made since the evening keeps all its ink, one he only changed since
    /// then too, and the rest are cleared. With nothing old left, the open worksheet is not even opened afresh.
    func testAPagePreparedSinceTheEveningKeepsItsInk() async throws {
        let ids = try await syncPair()
        let flip = try await openEditor(ids.student)
        let session = try XCTUnwrap(flip.studentSession)
        try write(PKDrawing(strokes: Self.ink(at: 80).strokes + Self.ink(at: 120, made: Date()).strokes), page: 0, in: flip)
        try write(Self.ink(at: 80), page: 2, in: flip)
        XCTAssertTrue(session.hasAnyInk)
        try await library.flush()
        try ageSavedInk()
        publishHomework(after: 60, before: Date(timeIntervalSinceNow: -300))
        await syncOnce()
        try await assertSavedInk(ids.student, [2, 0, 0])
        XCTAssertEqual(flip.studentSession?.drawing(on: 0).strokes.count, 2)

        // The next lesson: the only ink left is younger than its evening.
        let kept = try XCTUnwrap(flip.studentSession)
        publishHomework(after: 120, id: "2027-01-16-1600-a", before: Date(timeIntervalSinceNow: -300))
        await syncOnce()
        XCTAssertTrue(flip.studentSession === kept)
        XCTAssertFalse(kept.isRetired)
        XCTAssertEqual((flip.studentRenderer as? PDFOverlayPageController)?.pdfView.isUserInteractionEnabled, true, "writing goes on")
        XCTAssertNil(sync.notice)
        try write(Self.ink(at: 30, made: Date()), page: 1, in: flip)
        try await library.flush()
        try await assertSavedInk(ids.student, [2, 1, 0])
        let record = try await store.document(ids.student)
        XCTAssertEqual(record.clearedLessons, ["2027-01-15-1600-a", "2027-01-16-1600-a"])
    }

    /// What the Mac holds is compared with the page stroke by stroke before anything goes: every stroke once, none twice.
    /// Saved ink that is not what the page shows, here with a stroke in it twice and then with one missing, clears nothing.
    func testTheBackedUpInkIsThePagesInkStrokeByStroke() async throws {
        let ids = try await syncPair()
        let flip = try await openEditor(ids.student)
        let session = try XCTUnwrap(flip.studentSession)
        let strokes = (0..<12).flatMap { Self.ink(at: 20 + CGFloat($0) * 9, made: Date(timeIntervalSince1970: 1_000 + Double($0))).strokes }
        try write(PKDrawing(strokes: strokes), page: 0, in: flip)
        let shown = session.drawing(on: 0).strokes
        XCTAssertEqual(shown.count, 12)
        publishHomework(after: 60)
        for wrong in [shown + [shown[5]], Array(shown.dropLast())] {
            session.update(PKDrawing(strokes: wrong), page: 0)
            try await library.flush()
            try ageSavedInk()
            await syncOnce()
            XCTAssertTrue(flip.studentSession === session)
            XCTAssertEqual(sync.notice, SyncClient.oldInkNotice(1))
            try await assertSavedInk(ids.student, [wrong.count, 1, 0])
            XCTAssertEqual(flip.studentRenderer?.savesInkAsShown, false)
        }
        session.update(PKDrawing(strokes: shown), page: 0)
        try await library.flush()
        try ageSavedInk()
        await syncOnce()
        XCTAssertNil(sync.notice)
        try await assertSavedInk(ids.student, [0, 0, 0])
        let last = try XCTUnwrap(mac.backups?.received.last { $0.header.kind == .ink && $0.header.documentID == ids.student })
        let page = try XCTUnwrap(try InkPackage.decode(last.bytes).pages.first { $0.page == 0 })
        let backedUp = try PKDrawing(data: page.drawing).strokes
        XCTAssertEqual(backedUp.count, shown.count)
        for (mine, his) in zip(backedUp, shown) {
            XCTAssertEqual(mine.path.creationDate.timeIntervalSince(his.path.creationDate), 0, accuracy: 0.001)
            XCTAssertEqual(mine.path.map(\.location), his.path.map(\.location))
        }
        XCTAssertEqual(Set(backedUp.map(\.path.creationDate)).count, shown.count, "none twice")
    }

    /// Saved ink that is not what the page shows does not mend itself, so the quiet check does not try again each minute,
    /// which would stop the pen each time. The next ordinary sync looks again, and the pen is not stopped for that either.
    func testInkThatIsNotAsShownWaitsForTheNextSyncAndLeavesThePenAlone() async throws {
        let ids = try await syncPair()
        let flip = try await openEditor(ids.student)
        let session = try XCTUnwrap(flip.studentSession)
        try write(Self.ink(at: 20), page: 0, in: flip)
        let shown = session.drawing(on: 0).strokes
        XCTAssertEqual(shown.count, 1)
        try await library.flush()
        try ageSavedInk()
        publishHomework(after: 60)
        let pdfView = try XCTUnwrap(flip.studentRenderer as? PDFOverlayPageController).pdfView
        var stops = 0
        let watch = pdfView.observe(\.isUserInteractionEnabled, options: .new) { _, change in
            if change.newValue == false { stops += 1 }
        }
        defer { watch.invalidate() }
        func staysUntilTheNextSync(stopped: Int, _ when: String, line: UInt = #line) async throws {
            await syncOnce()
            for _ in 0..<3 {
                let check = await sync.checkForChanges()
                XCTAssertEqual(check, .unchanged, when, line: line)
            }
            XCTAssertEqual(stops, stopped, "how often the pen was stopped, \(when)", line: line)
            XCTAssertFalse(library.inkClearIsLookedAtAgain, when, line: line)
            XCTAssertEqual(sync.notice, SyncClient.oldInkNotice(1), when, line: line)
            XCTAssertTrue(flip.studentSession === session, when, line: line)
            XCTAssertTrue(pdfView.isUserInteractionEnabled, when, line: line)
            let record = try await store.document(ids.student)
            XCTAssertEqual(record.clearedLessons, [], when, line: line)
        }

        // It shows only once the last strokes have landed: the pen is stopped that one time.
        var asked = 0
        library.holdsUpdates = {
            asked += 1
            if asked == 3 { session.update(PKDrawing(strokes: shown + shown), page: 0) }
            return false
        }
        try await staysUntilTheNextSync(stopped: 1, "found with the pen stopped")
        library.holdsUpdates = { false }
        try await library.flush()
        try ageSavedInk()
        stops = 0
        try await staysUntilTheNextSync(stopped: 0, "found before")
        try await assertSavedInk(ids.student, [2, 1, 0])

        session.update(PKDrawing(strokes: shown), page: 0)
        try await library.flush()
        try ageSavedInk()
        await syncOnce()
        XCTAssertNil(sync.notice)
        try await assertSavedInk(ids.student, [0, 0, 0])
    }

    /// The iPad was asleep all night with the worksheet open, and starts again in the morning.
    func testAWorksheetReopenedAtLaunchIsClearedByTheLaunchSync() async throws {
        let ids = try await syncPair()
        _ = try await openEditor(ids.student)
        try ageSavedInk()
        publishHomework(after: 60)
        hostWindow?.rootViewController = nil
        await pause(0.4)
        try relaunch()
        sync.sync()
        let flip = try await openEditor(ids.student)
        await sync.waitUntilIdle()
        if sync.notice != nil { await syncOnce() }
        XCTAssertNil(sync.notice)
        XCTAssertEqual(flip.studentSession?.hasAnyInk, false)
        XCTAssertEqual(flip.studentSession?.isRetired, false)
        XCTAssertEqual(flip.studentSession?.homeworkMarks.keys.sorted(), [1])
        try await assertSavedInk(ids.student, [0, 0, 0])
    }

    /// Closed again before the sync, with its pages perhaps still in memory: opened again, it shows no old ink.
    func testAClosedWorksheetIsClearedAndOpensWithoutItsOldInk() async throws {
        let ids = try await syncPair()
        let closed = try await library.open(ids.student)
        try await library.close(ids.student)
        try ageSavedInk()
        publishHomework(after: 60)
        await syncOnce()
        XCTAssertTrue(closed.isRetired)
        closed.update(Self.ink(at: 10), page: 0)
        try await closed.flush()
        let opened = try await library.open(ids.student)
        XCTAssertFalse(opened === closed)
        XCTAssertFalse(opened.hasAnyInk)
        try await assertSavedInk(ids.student, [0, 0, 0])
        try await library.close(ids.student)
    }

    /// The homework was taken back on the Mac, its lesson is over, or it is for tomorrow's evening: the ink stays. The
    /// switch that hides the marks is only about the marks.
    func testOnlyAnInstructionTheMacStillListsForNowClears() async throws {
        let ids = try await syncPair()
        try ageSavedInk()
        let hour: TimeInterval = 3_600
        library.holdsUpdates = { true }
        publishHomework(after: 60)
        await syncOnce()
        library.holdsUpdates = { false }
        mac.publish([("sheet", 3)], teachers: ["sheet"], generatedAt: generatedAt.addingTimeInterval(120))
        await syncOnce()
        XCTAssertNil(sync.notice)
        try await assertSavedInk(ids.student, [0, 1, 0])
        publishHomework(after: 180, start: Date(timeIntervalSinceNow: -3 * hour))
        await syncOnce()
        try await assertSavedInk(ids.student, [0, 1, 0])
        publishHomework(after: 240, start: Date(timeIntervalSinceNow: 30 * hour), before: Date(timeIntervalSinceNow: hour))
        await syncOnce()
        XCTAssertNil(sync.notice)
        try await assertSavedInk(ids.student, [0, 1, 0])

        library.homeworkMarks.isHidden = true
        defer { library.homeworkMarks.isHidden = false }
        publishHomework(after: 300)
        await syncOnce()
        try await assertSavedInk(ids.student, [0, 0, 0])
    }

    /// PencilKit keeps the time of each stroke through a save, a turn of the page and an erase beside it.
    func testAStrokesTimeSurvivesASaveAndATurn() throws {
        let evening = Date(timeIntervalSince1970: 1_800_000_000)
        let drawing = PKDrawing(strokes: Self.ink(at: 20).strokes + Self.ink(at: 60, made: evening).strokes)
        for shown in [drawing, drawing.transformed(using: CGAffineTransform(rotationAngle: .pi / 2))] {
            let newest = try XCTUnwrap(LibraryController.newestStroke(shown.dataRepresentation()))
            XCTAssertEqual(newest.timeIntervalSince(evening), 0, accuracy: 0.01)
        }
        XCTAssertNil(try LibraryController.newestStroke(PKDrawing().dataRepresentation()))
        XCTAssertThrowsError(try LibraryController.newestStroke(Data("no drawing".utf8)))
    }

    /// The same worksheet, with question 1 on its second page as homework for a lesson that starts in an hour unless
    /// `start` says otherwise. Ink from before `before`, by default five minutes ago, may go.
    private func publishHomework(after seconds: TimeInterval, id: String = "2027-01-15-1600-a", start: Date = Date(timeIntervalSinceNow: 3_600),
                                 before: Date = Date(timeIntervalSinceNow: -300)) {
        mac.publish([("sheet", 3)], teachers: ["sheet"], generatedAt: generatedAt.addingTimeInterval(seconds)) { entry in
            guard entry.role == .student, let paper = entry.paperKey else { return nil }
            return try! HomeworkInstruction(
                id: id, paperKey: paper, sha256: entry.sha256, lessonStart: start, lessonEnd: start.addingTimeInterval(7_200),
                clearInkBefore: min(before, start),
                marks: [HomeworkMark(question: "1", page: 1, top: 100, label: HomeworkLabel(left: 40, top: 100, right: 52, bottom: 112))])
        }
    }

    /// Puts `drawing` on page `page` of the open worksheet, through its canvas when it has one.
    private func write(_ drawing: PKDrawing, page: Int, in flip: CopyFlip) throws {
        let renderer = try XCTUnwrap(flip.studentRenderer as? PDFOverlayPageController)
        if let canvas = renderer.canvases[page] { canvas.drawing = drawing } else { flip.studentSession?.update(drawing, page: page) }
    }

    /// Makes the saved ink of document `id` look `seconds` old.
    private func age(_ id: UUID, by seconds: TimeInterval) throws {
        let ink = root.appendingPathComponent("Library/\(id.uuidString)/ink")
        for file in try FileManager.default.contentsOfDirectory(at: ink, includingPropertiesForKeys: nil) {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -seconds)], ofItemAtPath: file.path)
        }
    }

    /// How many strokes each page has on disk.
    private func assertSavedInk(_ id: UUID, _ strokes: [Int], line: UInt = #line) async throws {
        var saved: [Int] = []
        for page in strokes.indices {
            let ink = try await store.drawing(documentID: id, page: page)
            saved.append(try ink.map { try PKDrawing(data: $0).strokes.count } ?? 0)
        }
        XCTAssertEqual(saved, strokes, line: line)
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

    private static func ink(at x: CGFloat, made: Date = Date(timeIntervalSince1970: 0)) -> PKDrawing {
        let points = [CGPoint(x: x, y: 40), CGPoint(x: x + 60, y: 90)].enumerated().map { index, place in
            PKStrokePoint(location: place, timeOffset: Double(index) * 0.1, size: CGSize(width: 4, height: 4), opacity: 1,
                          force: 1, azimuth: 0, altitude: .pi / 2)
        }
        return PKDrawing(strokes: [PKStroke(ink: PKInk(.pen, color: .black),
                                            path: PKStrokePath(controlPoints: points, creationDate: made))])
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
