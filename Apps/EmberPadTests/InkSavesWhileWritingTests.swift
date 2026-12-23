import EmberSyncKit
import PDFKit
import PencilKit
import XCTest
@testable import EmberPad

/// EP239: ink written without a pause is saved while the writing goes on, 5 seconds after the first unsaved stroke.
/// Before it, a save came only after a second's pause, so ink written without one was lost if the app died. Every test
/// reads the ink file itself back from disk. `InkSurvivesAKillUITests` ends the real app in the middle of the writing.
@MainActor
final class InkSavesWhileWritingTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ep239-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    // MARK: Unbroken writing

    /// Strokes written on the real page with a stand-in Pencil, never pausing. The pause is set to a minute, so only the
    /// deadline can save. Synchronous, so the run loop's turns run the saves as they do in the app.
    func testUnbrokenWritingOnThePageReachesTheDiskWhileItGoesOn() throws {
        let made = try SavedWorksheet.make(in: root, pdf: StudentMirrorFixture.worksheetPDF(pages: 1, role: .student), pages: 1)
        made.session.saveTiming = InkSaveTiming(pause: .seconds(60), deadline: .seconds(1))
        let page = try StressPage(session: made.session, root: root)
        defer { page.close() }
        var saves: [InkSave] = []
        made.session.inkDidSave = { saves.append($0) }

        var lifts: [CFTimeInterval] = []
        var onDisk = 0
        let began = CACurrentMediaTime()
        func countDue(at now: CFTimeInterval) -> Int { lifts.filter { now - $0 > 1 + 2 }.count }
        // Seven seconds, or on a loaded simulator as long as it takes for enough strokes to be due.
        while CACurrentMediaTime() - began < 7 || (countDue(at: CACurrentMediaTime()) < 8 && CACurrentMediaTime() - began < 30) {
            let n = lifts.count
            let samples = StressInk.samples(StressInk.squiggle(at: CGPoint(x: 50 + CGFloat(n % 12) * 42, y: 130 + CGFloat(n / 12) * 40), seed: n),
                                            speed: 640, seed: UInt64(n))
            var pencil = StressPencil(page: page, pageIndex: 0)
            pencil.down(at: samples[0])
            for sample in samples.dropFirst() { pencil.move(to: sample) }
            pencil.lift()
            lifts.append(CACurrentMediaTime())
            StressPage.pump(0.04)
            let now = try made.strokesOnDisk("pdf-0")
            XCTAssertGreaterThanOrEqual(now, onDisk, "the ink on disk never steps back (stroke \(n + 1))")
            onDisk = now
        }
        // Still writing: nothing has settled. PencilKit takes a moment to hand a stroke over and the save itself takes
        // time, so a stroke is due a margin after the deadline.
        let ended = CACurrentMediaTime()
        let due = countDue(at: ended)
        XCTAssertGreaterThanOrEqual(due, 8, "the writing went on long enough to judge")
        XCTAssertGreaterThanOrEqual(onDisk, due, "\(due) of \(lifts.count) strokes were older than the deadline; \(onDisk) are on disk")
        XCTAssertTrue(saves.allSatisfy(\.byDeadline), "only the deadline saved: the writing never paused")
        XCTAssertLessThanOrEqual(Double(saves.count), ended - began + 1, "at most one save per deadline")
    }

    /// The save starts at the deadline, counted from the first unsaved stroke, not from the latest one. What reaches the
    /// disk cannot show this: a late save writes the ink of the time it was late as well.
    func testTheSaveStartsAtTheDeadlineAfterTheFirstUnsavedStroke() async throws {
        let made = try SavedWorksheet.make(in: root, pdf: StudentMirrorFixture.worksheetPDF(pages: 1, role: .student), pages: 1)
        let deadline = 2.0
        made.session.saveTiming = InkSaveTiming(pause: .seconds(60), deadline: .seconds(deadline))
        var saves: [InkSave] = []
        made.session.inkDidSave = { saves.append($0) }
        let first = CACurrentMediaTime()
        var strokes = 0
        while saves.isEmpty, CACurrentMediaTime() - first < 10 {
            strokes += 1
            made.session.update(Self.ink(strokes), page: 0)
            try await Task.sleep(for: .milliseconds(50))
        }
        let save = try XCTUnwrap(saves.first, "the writing was saved as it went on")
        XCTAssertTrue(save.byDeadline)
        XCTAssertGreaterThanOrEqual(save.began - first, deadline, "not before the deadline")
        XCTAssertLessThan(save.began - first, deadline + 1.5, "and not long after it")
    }

    /// Strokes arrive faster than a save takes, on a page heavy enough that each save meets several. One save per
    /// deadline, never back to back, and the file never steps back.
    func testSavesAndStrokesThatOverlapNeverStepBackOrRunBackToBack() async throws {
        let made = try SavedWorksheet.make(in: root, pdf: StudentMirrorFixture.worksheetPDF(pages: 1, role: .student), pages: 1)
        let deadline = 0.25
        made.session.saveTiming = InkSaveTiming(pause: .seconds(60), deadline: .seconds(deadline))
        var saves: [InkSave] = []
        made.session.inkDidSave = { saves.append($0) }
        var strokes = InkKeepsEveryStrokeTests.handwriting(count: 1500)
        var onDisk = 0
        var duringASave = 0
        let began = CACurrentMediaTime()
        // Three seconds, or on a loaded simulator as long as it takes for enough saves to judge.
        while CACurrentMediaTime() - began < 3 || (saves.count <= 3 && CACurrentMediaTime() - began < 30) {
            strokes.append(InkKeepsEveryStrokeTests.liveStroke(y: 100, at: strokes.count))
            made.session.update(PKDrawing(strokes: strokes), page: 0)
            try await Task.sleep(for: .milliseconds(8))
            let count = saves.count
            if count > duringASave {
                duringASave = count
                let now = try made.strokesOnDisk("pdf-0")
                XCTAssertGreaterThanOrEqual(now, onDisk, "the ink on disk never steps back (save \(count))")
                onDisk = now
            }
        }
        let elapsed = CACurrentMediaTime() - began
        XCTAssertGreaterThan(saves.count, 3, "the writing was saved as it went on")
        XCTAssertLessThanOrEqual(Double(saves.count), elapsed / deadline, "at most one save per deadline")
        for (a, b) in zip(saves, saves.dropFirst()) {
            XCTAssertGreaterThanOrEqual(b.began - a.began, deadline * 0.9, "a save never follows the last back to back")
        }
        try await made.session.flush()
        XCTAssertEqual(try made.strokesOnDisk("pdf-0"), strokes.count, "a full flush leaves nothing behind")
        XCTAssertFalse(made.session.hasUnsavedInk)
    }

    /// The save after a pause stays as it was, and takes the deadline's place: nothing is written twice.
    func testThePauseStillSavesAndCancelsTheDeadline() async throws {
        let made = try SavedWorksheet.make(in: root, pdf: StudentMirrorFixture.worksheetPDF(pages: 1, role: .student), pages: 1)
        XCTAssertEqual(made.session.saveTiming.pause, .seconds(1))
        XCTAssertEqual(made.session.saveTiming.deadline, .seconds(5))
        made.session.saveTiming = InkSaveTiming(pause: .milliseconds(200), deadline: .milliseconds(900))
        var saves: [InkSave] = []
        made.session.inkDidSave = { saves.append($0) }
        made.session.update(Self.ink(3), page: 0)
        try await wait { !saves.isEmpty }
        // Past the deadline: it saves nothing more.
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(saves.map(\.byDeadline), [false], "saved once, by the pause")
        XCTAssertEqual(try made.strokesOnDisk("pdf-0"), 3)
    }

    // MARK: A retired session

    /// A session a page edit replaced writes nothing more: not from its deadline, and not from a save already encoding.
    func testARetiredSessionWritesNothing() async throws {
        let made = try SavedWorksheet.make(in: root, pdf: StudentMirrorFixture.worksheetPDF(pages: 1, role: .student), pages: 1)
        made.session.saveTiming = InkSaveTiming(pause: .seconds(60), deadline: .milliseconds(200))
        // About 100 ms to encode, so it is retired part-way through.
        made.session.update(PKDrawing(strokes: InkKeepsEveryStrokeTests.handwriting(count: 6000)), page: 0)
        let save = Task { try await made.session.flush() }
        try await Task.sleep(for: .milliseconds(5))
        made.session.retire()
        try await save.value
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(try made.fileOnDisk("pdf-0"), "a save caught by the page edit does not reach the disk after it")
    }

    func testAnOldDeadlineNeverWritesOverNewInkAfterAPageIsAdded() async throws {
        try await assertAnOldDeadlineNeverWritesOverNewInk(after: .insert(.a3Squared, at: 0), pages: 4)
    }

    func testAnOldDeadlineNeverWritesOverNewInkAfterAPageIsMoved() async throws {
        try await assertAnOldDeadlineNeverWritesOverNewInk(after: .move("pdf-1", to: 0), pages: 3)
    }

    func testAnOldDeadlineNeverWritesOverNewInkAfterAPageIsTurned() async throws {
        try await assertAnOldDeadlineNeverWritesOverNewInk(after: .rotate("pdf-1", clockwise: true), pages: 3)
    }

    /// A stroke lands on the old session while the page edit is being stored, which starts its deadline; then new ink
    /// is written and saved on the same page of the new session, and the old deadline's time comes and goes.
    private func assertAnOldDeadlineNeverWritesOverNewInk(after edit: LibraryController.PageEdit, pages: Int,
                                                          file: StaticString = #filePath, line: UInt = #line) async throws {
        let made = try SavedWorksheet.make(in: root, pdf: StudentMirrorFixture.worksheetPDF(pages: 3, role: .student), pages: 3)
        let library = LibraryController(store: made.store, inbox: root.appendingPathComponent("Inbox"))
        await library.refresh()
        let old = try await library.open(made.record.id)
        old.saveTiming = InkSaveTiming(pause: .seconds(60), deadline: .milliseconds(700))
        old.update(Self.ink(1), page: 1)
        try await old.flush()
        XCTAssertEqual(try made.strokesOnDisk("pdf-1"), 1, file: file, line: line)

        let editing = Task { try await library.editPages(made.record.id, edit) }
        await Task.yield()
        XCTAssertFalse(old.isRetired, "the edit is still being stored", file: file, line: line)
        old.update(Self.ink(2), page: 1)
        XCTAssertTrue(old.hasUnsavedInk, "the old session's deadline is running", file: file, line: line)
        let new = try await editing.value
        XCTAssertTrue(old.isRetired, file: file, line: line)
        XCTAssertEqual(new.pages.count, pages, file: file, line: line)

        let index = try XCTUnwrap(new.pages.index(of: "pdf-1"), file: file, line: line)
        new.update(Self.ink(5), page: index)
        try await new.flush()
        let written = try XCTUnwrap(made.fileOnDisk("pdf-1"), file: file, line: line)
        XCTAssertEqual(try PKDrawing(data: written).strokes.count, 5, file: file, line: line)
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(try made.fileOnDisk("pdf-1"), written, "the new ink is still what the disk holds", file: file, line: line)
    }

    // MARK: A failed save

    /// A deadline save that fails keeps the page unsaved and says so; the next stroke starts another, which saves it all.
    func testAFailedDeadlineSaveKeepsThePageUnsavedAndTheNextStrokeTriesAgain() async throws {
        let made = try SavedWorksheet.make(in: root, pdf: StudentMirrorFixture.worksheetPDF(pages: 1, role: .student), pages: 1)
        made.session.saveTiming = InkSaveTiming(pause: .seconds(60), deadline: .milliseconds(200))
        // A folder where the ink file goes: the library refuses to write there.
        let blocked = made.inkURL("pdf-0")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        made.session.update(Self.ink(2), page: 0)
        try await wait { made.session.saveError != nil }
        XCTAssertNotNil(made.session.saveError, "the failure shows")
        XCTAssertTrue(made.session.hasUnsavedInk, "the page stays unsaved")

        try FileManager.default.removeItem(at: blocked)
        made.session.update(Self.ink(3), page: 0)
        try await wait { !made.session.hasUnsavedInk && made.session.saveError == nil }
        XCTAssertEqual(try made.strokesOnDisk("pdf-0"), 3)
        XCTAssertNil(made.session.saveError)
        XCTAssertFalse(made.session.hasUnsavedInk)
    }

    /// Waits for a save to end, however long a loaded simulator takes over it, up to ten seconds.
    private func wait(until done: () -> Bool) async throws {
        let began = CACurrentMediaTime()
        while !done(), CACurrentMediaTime() - began < 10 { try await Task.sleep(for: .milliseconds(20)) }
    }

    private static func ink(_ count: Int) -> PKDrawing {
        PKDrawing(strokes: (0..<count).map { InkKeepsEveryStrokeTests.liveStroke(y: 100 + CGFloat($0) * 40, at: $0) })
    }
}

/// A synthetic worksheet filed in a library of its own, so its session's saves reach the disk. (The session of
/// `StudentMirrorFixture` is of a worksheet no library holds: every save of its ink fails.)
@MainActor
struct SavedWorksheet {
    let store: LibraryStore
    let record: DocumentRecord
    let session: DocumentSession
    let library: URL

    /// Synchronous, for tests that turn the run loop themselves: the library's work runs off the main thread.
    static func make(in root: URL, pdf data: Data, pages: Int) throws -> SavedWorksheet {
        let library = root.appendingPathComponent("Library", isDirectory: true)
        let store = try LibraryStore(root: library)
        let source = try SourcePath(classFolder: "Synthetic Class", relativePath: "synthetic-writing.pdf")
        let done = DispatchSemaphore(value: 0)
        let made = Box()
        Task.detached {
            defer { done.signal() }
            made.result = await Result { () async throws -> (DocumentRecord, URL) in
                let record = try await store.importPDF(data: data, source: source, pageCount: pages)
                return (record, try await store.originalURL(documentID: record.id))
            }
        }
        done.wait()
        let (record, url) = try XCTUnwrap(made.result).get()
        let session = DocumentSession(record: record, pdf: try XCTUnwrap(PDFDocument(data: data)), originalURL: url,
                                      drawings: [:], store: store)
        return SavedWorksheet(store: store, record: record, session: session, library: library)
    }

    func inkURL(_ pageID: String) -> URL {
        library.appendingPathComponent(record.id.uuidString).appendingPathComponent("ink/\(pageID).drawing")
    }

    /// Page `pageID`'s ink file as it is on disk now, or nil when there is none.
    func fileOnDisk(_ pageID: String) throws -> Data? {
        let url = inkURL(pageID)
        return FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
    }

    func strokesOnDisk(_ pageID: String) throws -> Int {
        try fileOnDisk(pageID).map { try PKDrawing(data: $0).strokes.count } ?? 0
    }

    private final class Box: @unchecked Sendable { var result: Result<(DocumentRecord, URL), Error>? }
}

private extension Result where Failure == Error {
    init(_ body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
