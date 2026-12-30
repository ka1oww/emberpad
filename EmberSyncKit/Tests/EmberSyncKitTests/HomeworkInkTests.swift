#if os(macOS)
import Foundation
import Testing
@testable import EmberSyncKit

/// EP249: the old ink of one homework worksheet goes for its next lesson, once the Mac has confirmed that very ink. The
/// clock is `fixtureDate`, the morning of the lesson; ink is synthetic and says when it was written. Losing ink is the one
/// thing that must not happen, so each test looks for every stroke: on the page, or on the Mac and kept aside.
@Suite(.serialized)
struct HomeworkInkTests {
    /// Nine the evening before: ink from then on is never cleared.
    static let evening = fixtureDate.addingTimeInterval(-12 * 3_600)
    static let lastWeek = evening.addingTimeInterval(-7 * 86_400)
    static let old = DatedInk.data(lastWeek)

    @Test(.timeLimit(.minutes(1))) func theOldInkGoesOnceTheMacHoldsItAndTheWorksheetStaysTheSame() async throws {
        let harness = try await Self.taught(); defer { harness.remove() }
        let mac = InkBackupStore(root: harness.macFolder)
        let before = try await harness.student()
        _ = try await harness.sync(try harness.homework(), receiver: mac)

        let after = try await harness.student()
        #expect(after.id == before.id && after.source == before.source && after.title == before.title && after.status == .current)
        #expect(!after.hasInk && after.inkPages.isEmpty && after.clearedLessons == [Self.lesson] && after.pairedDocumentID == before.pairedDocumentID)
        #expect(try await harness.ink() == [nil])
        #expect(try await harness.store.documents().count == 2, "never a second copy")
        #expect(try harness.packagesOnTheMac(mac).map { $0.pages.map(\.drawing) } == [[Self.old]])
        #expect(try harness.keptAside(in: harness.store.root) == [Self.old])
        let pdf = try await harness.store.originalURL(documentID: after.id)
        #expect(try ContentHash.digest(Data(contentsOf: pdf)) == before.source.sha256)
        // The next sync finds nothing to do.
        #expect(try await harness.sync(try harness.homework(), receiver: mac).backup == InkBackupReport())
    }

    // MARK: Once, and never new ink

    /// Ink written in class is safe from the instruction that cleared the page before it, however often the Mac lists it,
    /// also when the note that it is done was lost.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func inkWrittenInClassIsNeverClearedByTheSameInstruction(noteLost: Bool) async throws {
        let harness = try await Self.taught(); defer { harness.remove() }
        let mac = InkBackupStore(root: harness.macFolder)
        _ = try await harness.sync(try harness.homework(), receiver: mac)
        let inClass = DatedInk.data(fixtureDate)
        try await harness.write(inClass, page: 0, at: fixtureDate)
        if noteLost {
            let file = harness.store.root.appendingPathComponent("\(try await harness.student().id.uuidString)/doc.json")
            var record = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            #expect(record.removeValue(forKey: "clearedLessons") != nil)
            try JSONSerialization.data(withJSONObject: record).write(to: file)
        }
        for minute in 1...3 {
            _ = try await harness.sync(try harness.homework(generatedAt: fixtureDate.addingTimeInterval(Double(minute) * 60)), receiver: mac)
            #expect(try await harness.ink() == [inClass])
        }
        #expect(try await harness.student().clearedLessons == [Self.lesson])
    }

    /// Each page answers for itself: the pages of last week go, a page he prepared after nine keeps everything on it, also
    /// the old strokes, and so does one he only moved old strokes on, which keep the time they were made.
    @Test(.timeLimit(.minutes(1))) func aPageTouchedSinceTheEveningKeepsAllItsInk() async throws {
        let harness = try await Self.taught(pages: 4); defer { harness.remove() }
        let mac = InkBackupStore(root: harness.macFolder)
        let mixed = DatedInk.data(Self.lastWeek, Self.evening)
        try await harness.write(mixed, page: 1, at: Self.evening.addingTimeInterval(60))
        try await harness.write(Self.old, page: 2, at: Self.evening)
        try await harness.write(Self.old, page: 3, at: Self.evening.addingTimeInterval(-1))
        _ = try await harness.sync(try harness.homework(), receiver: mac)
        #expect(try await harness.ink() == [nil, mixed, Self.old, nil])
        let after = try await harness.student()
        #expect(after.hasInk && after.inkPages == [1, 2] && after.clearedLessons == [Self.lesson])
        #expect(try harness.packagesOnTheMac(mac).map { $0.pages.map(\.drawing) } == [[Self.old, mixed, Self.old, Self.old], [mixed, Self.old]],
                "all of it first, then what is left as a version of its own")
        // The page that stayed is not taken later either.
        _ = try await harness.sync(try harness.homework(generatedAt: fixtureDate.addingTimeInterval(60)), receiver: mac)
        #expect(try await harness.ink() == [nil, mixed, Self.old, nil])
    }

    /// Nothing old at all: the instruction is done, and no page is touched.
    @Test(.timeLimit(.minutes(1))) func aWorksheetWithOnlyNewInkIsLeftAsItIs() async throws {
        let harness = try await Self.taught(); defer { harness.remove() }
        let new = DatedInk.data(Self.evening.addingTimeInterval(5))
        try await harness.write(new, page: 0, at: Self.evening.addingTimeInterval(5))
        _ = try await harness.sync(try harness.homework(), receiver: InkBackupStore(root: harness.macFolder))
        #expect(try await harness.ink() == [new])
        let after = try await harness.student()
        #expect(after.clearedLessons == [Self.lesson] && after.inkClearing == nil && after.hasInk)
        #expect(try harness.keptAside(in: harness.store.root).isEmpty)
    }

    // MARK: No confirmation, no clearing

    @Test(.timeLimit(.minutes(1))) func aMacThatDoesNotTakeTheInkClearsNothing() async throws {
        let harness = try await Self.taught(); defer { harness.remove() }
        let before = try await harness.student()
        let refusing = MemoryPutReceiver(), full = MemoryPutReceiver()
        refusing.refuseAll = true
        full.failWritesAfter = 10
        for receiver in [refusing, full] {
            _ = try await harness.sync(try harness.homework(), receiver: receiver)
            #expect(try await harness.student() == before)
            #expect(try await harness.ink() == [Self.old])
        }
        // From before the backup, and from before the homework list.
        for versions in [1...1, 1...7] as [ClosedRange<UInt16>] {
            _ = try await harness.sync(try harness.homework(), receiver: versions.upperBound == 1 ? nil : MemoryPutReceiver(), serverVersions: versions)
            #expect(try await harness.student() == before)
        }
        #expect(try harness.keptAside(in: harness.store.root).isEmpty)
        _ = try await harness.sync(try harness.homework(), receiver: InkBackupStore(root: harness.macFolder))
        #expect(try await harness.ink() == [nil])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func aLostConnectionLeavesTheInk(duringInk: Bool) async throws {
        let harness = try await Self.taught(largeFlattened: !duringInk); defer { harness.remove() }
        let ink = duringInk ? Self.old + syntheticBytes(3_000_000, seed: 5) : Self.old
        try await harness.write(ink, page: 0, at: Self.lastWeek)
        let mac = InkBackupStore(root: harness.macFolder)
        #expect(try await harness.sync(try harness.homework(), receiver: mac, cutClientBytesAfter: 1_500_000).backup?.interrupted == true)
        #expect(try await harness.ink() == [ink])
        #expect(try await harness.student().clearedLessons.isEmpty)
        _ = try await harness.sync(try harness.homework(), receiver: mac)
        #expect(try await harness.ink() == [nil])
        #expect(try harness.packagesOnTheMac(mac).last?.pages.map(\.drawing) == [ink])
    }

    /// A stroke between the backup and the clearing starts it again, and then the page is a new one, so it keeps its ink.
    @Test(.timeLimit(.minutes(1))) func aStrokeAfterTheBackupIsNeverLost() async throws {
        let harness = try await Self.taught(); defer { harness.remove() }
        let mac = InkBackupStore(root: harness.macFolder), late = DatedInk.data(Self.lastWeek, fixtureDate)
        let once = Once()
        _ = try await harness.sync(try harness.homework(), receiver: mac, beforeClearing: { _ in
            if once.first() { try await harness.write(late, page: 0, at: fixtureDate) }
        })
        #expect(once.total == 2)
        #expect(try await harness.ink() == [late])
        #expect(try harness.packagesOnTheMac(mac).map { $0.pages.map(\.drawing) } == [[Self.old], [late]])
    }

    /// Ink whose age cannot be told is not old ink.
    @Test(.timeLimit(.minutes(1))) func inkThatCannotBeReadStopsTheClearing() async throws {
        let harness = try await Self.taught(pages: 2); defer { harness.remove() }
        try await harness.write(Data("no dates in here".utf8), page: 1, at: Self.lastWeek)
        let before = try await harness.student()
        _ = try await harness.sync(try harness.homework(), receiver: InkBackupStore(root: harness.macFolder))
        #expect(try await harness.ink() == [Self.old, Data("no dates in here".utf8)])
        #expect(try await harness.student() == before)
    }

    // MARK: The app stopped in the middle

    /// The library as it is on disk at each step, each opened afresh as the next launch would: the worksheet with all its
    /// ink and no note, or the cleared one with its note and the ink set aside. Never half of it, and the next sync with
    /// the Mac ends in the same place from every one.
    @Test(.timeLimit(.minutes(1))) func theAppStoppedAtAnyStepLosesNothing() async throws {
        let harness = try await Self.taught(pages: 3); defer { harness.remove() }
        let kept = DatedInk.data(fixtureDate)
        try await harness.write(kept, page: 1, at: fixtureDate)
        let id = try await harness.student().id, root = harness.store.root, base = harness.base
        let mac = InkBackupStore(root: harness.macFolder)
        await harness.store.setReplacementStep { step in
            try! FileManager.default.copyItem(at: root, to: base.appendingPathComponent("Stopped \(step)"))
        }
        _ = try await harness.sync(try harness.homework(), receiver: mac)
        #expect(try harness.packagesOnTheMac(mac).first?.pages.map(\.drawing) == [Self.old, kept, Self.old], "on the Mac before the first step")
        var cleared: [Bool] = []
        for step in 0...4 {
            let store = try LibraryStore(root: base.appendingPathComponent("Stopped \(step)"))
            let record = try await store.document(id), ink = try await harness.ink(in: store)
            #expect(try await store.documents().filter { $0.role == .student }.count == 1, "step \(step)")
            if record.clearedLessons.isEmpty {
                #expect(ink == [Self.old, kept, Self.old] && record.inkPages == [0, 1, 2], "step \(step)")
                let hash = try await store.inkSnapshot(documentID: id).hash
                #expect(try await store.clearInk(for: harness.lesson(), ConfirmedInk(documentID: id, inkHash: hash), now: fixtureDate,
                                                 newestStroke: DatedInk.newest))
                #expect(try await harness.ink(in: store) == [nil, kept, nil], "step \(step), again")
            } else {
                #expect(ink == [nil, kept, nil] && record.inkPages == [1], "step \(step)")
                #expect(try harness.keptAside(in: store.root).count == 3, "step \(step)")
            }
            cleared.append(!record.clearedLessons.isEmpty)
        }
        #expect(cleared == [false, false, false, true, true])
    }

    /// The disk is full, or the folder cannot be copied: the worksheet is as it was, and nothing half made is left.
    @Test func aCopyThatCannotBeMadeChangesNothing() async throws {
        let harness = try await Self.taught(); defer { harness.remove() }
        let record = try await harness.student(), store = harness.store
        let confirmed = ConfirmedInk(documentID: record.id, inkHash: try await store.inkSnapshot(documentID: record.id).hash)
        let locked = store.root.appendingPathComponent("\(record.id.uuidString)/unreadable")
        try Data("x".utf8).write(to: locked)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        await #expect(throws: (any Error).self) {
            try await store.clearInk(for: harness.lesson(), confirmed, now: fixtureDate, newestStroke: DatedInk.newest)
        }
        #expect(try await harness.student() == record)
        #expect(try await harness.ink() == [Self.old])
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.root.path).filter { $0.hasPrefix(".staging") || $0 == ".replacement.json" } == [])
    }

    // MARK: Which worksheet

    /// Only the Student copy with that paper and those bytes, and only from the evening until the lesson ends.
    @Test func onlyTheNamedWorksheetInItsTime() async throws {
        let harness = try await Self.taught(extra: true); defer { harness.remove() }
        let store = harness.store, start = fixtureDate.addingTimeInterval(3_600)
        let student = try await harness.student()
        let teacher = try #require(try await store.documents().first { $0.role == .teacher })
        let sameChapter = try #require(try await store.documents().first { $0.role == .student && $0.id != student.id })
        let bytes = Data("sheet".utf8)
        let offer = try ImportOffer(name: "Synthetic Sheet.pdf", folder: "Synthetic Folder", sha256: .digest(bytes), size: 5, modifiedAt: fixtureDate)
        let own = [try await store.createGridNotebook(pdf: Data("grid".utf8)), try await store.importFromMac(offer, data: bytes, pageCount: 1),
                   try await store.importPDF(data: bytes, source: SourcePath(classFolder: "Synthetic Class", relativePath: "own.pdf"), pageCount: 1)]
        for record in [teacher, sameChapter] + own { try await store.saveDrawing(Self.old, documentID: record.id, page: 0, hasInk: true) }
        let lesson = try harness.lesson()
        for record in try await store.documents() {
            #expect(lesson.mayClearInk(of: record, at: fixtureDate) == (record.id == student.id), "\(record.title) \(record.role)")
            guard record.id != student.id else { continue }
            let confirmed = ConfirmedInk(documentID: record.id, inkHash: try await store.inkSnapshot(documentID: record.id).hash)
            await #expect(throws: LibraryError.invalidDocument) {
                try await store.clearInk(for: lesson, confirmed, now: fixtureDate, newestStroke: DatedInk.newest)
            }
        }
        #expect(!(try harness.lesson(bytes: .digest(Data("another version".utf8))).mayClearInk(of: student, at: fixtureDate)))
        #expect(!lesson.mayClearInk(of: student, at: Self.evening.addingTimeInterval(-1)))
        #expect(lesson.mayClearInk(of: student, at: Self.evening))
        #expect(lesson.mayClearInk(of: student, at: start.addingTimeInterval(1_800)), "met only when the lesson is on")
        #expect(!lesson.mayClearInk(of: student, at: start.addingTimeInterval(7_200)), "over")
        // Open, or with another confirmation: no.
        let hash = try await store.inkSnapshot(documentID: student.id).hash
        await #expect(throws: LibraryError.inkChangedSinceBackup) {
            try await store.clearInk(for: lesson, ConfirmedInk(documentID: student.id, inkHash: .digest(Self.old)), now: fixtureDate, newestStroke: DatedInk.newest)
        }
        try await store.pinDocument(student.id)
        await #expect(throws: LibraryError.documentInUse) {
            try await store.clearInk(for: lesson, ConfirmedInk(documentID: student.id, inkHash: hash), now: fixtureDate, newestStroke: DatedInk.newest)
        }
        #expect(try await harness.ink() == [Self.old])
    }

    // MARK: Pages he added, moved or turned

    @Test(.timeLimit(.minutes(1))) func pagesAddedMovedAndTurnedStayWhereTheyAreWithoutTheirInk() async throws {
        let harness = try await Self.taught(pages: 2); defer { harness.remove() }
        let store = harness.store, id = try await harness.student().id
        let added = try await store.insertPage(.a4Squared, at: 1, documentID: id).pages[1].id
        try await store.duplicatePage("pdf-0", documentID: id)
        try await store.rotatePage("pdf-1", quarterTurns: 1, documentID: id)
        try await store.movePage("pdf-1", to: 0, documentID: id)
        try await store.setBookmark(true, pageID: "pdf-0", documentID: id)
        let notes = DatedInk.data(Self.lastWeek, Self.lastWeek.addingTimeInterval(9))
        try await store.saveDrawing(notes, documentID: id, pageID: added, hasInk: true)
        try harness.age(to: Self.lastWeek)
        var layout = try await store.pageManifest(documentID: id)
        #expect(layout.pages.count == 4 && layout.pages.allSatisfy(\.hasInk))

        let mac = InkBackupStore(root: harness.macFolder)
        _ = try await harness.sync(try harness.homework(), receiver: mac)
        let package = try #require(try harness.packagesOnTheMac(mac).first)
        #expect(package.layout == layout.pages && package.pages.count == 4 && package.pages.map(\.drawing).contains(notes),
                "the page he added is on the Mac with its writing, and where it was")
        for index in layout.pages.indices { layout.pages[index].hasInk = false }
        #expect(try await store.pageManifest(documentID: id) == layout)
        #expect(try await harness.ink() == [nil, nil, nil, nil])
        // Work of his still, so an update of the worksheet goes through the Mac first.
        #expect(try await harness.student().hasInk)
    }

    // MARK: An editor from before

    /// The same bytes, but not the same worksheet any more: an editor that opened it before cannot save its old ink back,
    /// and one opened after can write.
    @Test func anEditorFromBeforeCannotSaveItsInkBack() async throws {
        let harness = try await Self.taught(); defer { harness.remove() }
        let store = harness.store, before = try await harness.student()
        try await store.pinDocument(before.id)
        let confirmed = ConfirmedInk(documentID: before.id, inkHash: try await store.inkSnapshot(documentID: before.id).hash)
        #expect(try await store.clearInk(for: harness.lesson(), confirmed, isOpen: true, now: fixtureDate, newestStroke: DatedInk.newest))
        func save(_ ink: Data, from opened: DocumentRecord) async throws {
            try await store.saveDrawing(ink, documentID: opened.id, pageID: "pdf-0", hasInk: true, pdf: opened.source.sha256, inkClearing: opened.inkClearing)
        }
        await #expect(throws: LibraryError.worksheetReplaced) { try await save(Self.old, from: before) }
        #expect(try await harness.ink() == [nil])
        let new = DatedInk.data(fixtureDate)
        try await save(new, from: try await harness.student())
        #expect(try await harness.ink() == [new])
    }

    /// New bytes for the worksheet keep the note, and the ink of the version before it cannot come back either.
    @Test func anUpdateOfTheWorksheetKeepsTheNote() async throws {
        let harness = try await Self.taught(); defer { harness.remove() }
        let mac = InkBackupStore(root: harness.macFolder)
        _ = try await harness.sync(try harness.homework(), receiver: mac)
        _ = try await harness.sync(try harness.manifest(generatedAt: fixtureDate.addingTimeInterval(60), revised: [.student]), receiver: mac)
        let updated = try await harness.student()
        #expect(updated.clearedLessons == [Self.lesson] && updated.inkClearing == nil)
    }

    /// Every other worksheet's `doc.json` keeps the bytes it had.
    @Test func theNoteIsWrittenOnlyWhereThereIsOne() async throws {
        let harness = try await Self.taught(); defer { harness.remove() }
        let record = try await harness.student()
        let text = String(decoding: try ManifestCodec.encoder().encode(record), as: UTF8.self)
        #expect(!text.contains("clearedLessons") && !text.contains("inkClearing"))
    }

    // MARK: Helpers

    static let lesson = "2026-11-02-1600-a"

    /// A synced library whose worksheet has last week's ink on each of its `pages`.
    static func taught(pages: Int = 1, extra: Bool = false, largeFlattened: Bool = false) async throws -> BackupHarness {
        let harness = try BackupHarness(largeFlattened: largeFlattened, pageCount: pages)
        _ = try await harness.sync(try harness.manifest(extra: extra), receiver: InkBackupStore(root: harness.macFolder))
        for page in 0..<pages { try await harness.write(old, page: page, at: lastWeek) }
        return harness
    }
}

/// Synthetic ink that says when each of its strokes was made.
enum DatedInk {
    struct Unreadable: Error {}

    static func data(_ strokes: Date...) -> Data {
        Data(strokes.map { "stroke at \(Int($0.timeIntervalSince1970))\n" }.joined().utf8)
    }

    static func newest(_ ink: Data) throws -> Date? {
        let strokes = String(decoding: ink.prefix(200), as: UTF8.self).split(separator: "\n").filter { $0.hasPrefix("stroke at ") }
        guard !strokes.isEmpty else { throw Unreadable() }
        return strokes.compactMap { TimeInterval($0.dropFirst(10)) }.map(Date.init(timeIntervalSince1970:)).max()
    }
}

private extension BackupHarness {
    func student() async throws -> DocumentRecord {
        try #require(try await store.documents().first { $0.role == .student && $0.paperKey?.rawValue == Self.paper })
    }

    /// Saves `ink` on the worksheet as if it was saved at `date`.
    func write(_ ink: Data, page: Int, at date: Date) async throws {
        let id = try await student().id
        try await store.saveDrawing(ink, documentID: id, page: page, hasInk: true)
        let name = try await store.pageManifest(documentID: id).pages[page].id
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: store.root.appendingPathComponent("\(id.uuidString)/ink/\(name).drawing").path)
    }

    /// Makes every saved page of ink as old as `date`.
    func age(to date: Date) throws {
        for case let file as URL in try #require(FileManager.default.enumerator(at: store.root, includingPropertiesForKeys: nil)) where file.pathExtension == "drawing" {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }
    }

    /// The worksheet's ink, page by page.
    func ink(in other: LibraryStore? = nil) async throws -> [Data?] {
        let store = other ?? self.store, id = try await student().id
        var ink: [Data?] = []
        for page in 0..<(try await store.pageManifest(documentID: id).count) { ink.append(try await store.drawing(documentID: id, page: page)) }
        return ink
    }

    /// A lesson an hour from now, whose worksheet may be cleared of ink from before last evening.
    func lesson(bytes: ContentHash? = nil) throws -> HomeworkInstruction {
        try HomeworkInstruction(id: HomeworkInkTests.lesson, paperKey: PaperKey(rawValue: Self.paper), sha256: bytes ?? .digest(Data("\(Self.paper) student".utf8)),
                                lessonStart: fixtureDate.addingTimeInterval(3_600), lessonEnd: fixtureDate.addingTimeInterval(3 * 3_600),
                                clearInkBefore: HomeworkInkTests.evening,
                                marks: [HomeworkMark(question: "1", page: 0, top: 10, label: HomeworkLabel(left: 10, top: 10, right: 20, bottom: 20))])
    }

    func homework(generatedAt: Date = fixtureDate) throws -> Manifest {
        try manifest(generatedAt: generatedAt).with(homework: [lesson()])
    }
}
#endif
