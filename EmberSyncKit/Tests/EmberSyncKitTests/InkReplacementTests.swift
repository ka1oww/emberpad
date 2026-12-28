#if os(macOS)
import Foundation
import Testing
@testable import EmberSyncKit

/// EP245: new bytes for a delivered worksheet with ink replace that one worksheet, once the Mac has confirmed that very
/// ink; nothing is filed beside it. Every name, drawing and PDF is synthetic.
@Suite(.serialized)
struct InkReplacementTests {
    @Test(.timeLimit(.minutes(1))) func newBytesForAnInkedWorksheetReplaceItOnceItsInkIsOnTheMac() async throws {
        let harness = try BackupHarness(); defer { harness.remove() }
        let mac = InkBackupStore(root: harness.macFolder)
        _ = try await harness.sync(try harness.manifest(), receiver: mac)
        let student = try #require(try await harness.store.documents().first { $0.role == .student })
        let ink = Data("synthetic ink".utf8)
        try await harness.store.saveDrawing(ink, documentID: student.id, page: 0, hasInk: true)

        let revised = try harness.manifest(generatedAt: fixtureDate.addingTimeInterval(3_600), revised: [.student])
        _ = try await harness.sync(revised, receiver: mac)

        let students = try await harness.store.documents().filter { $0.role == .student }
        #expect(students.count == 1, "never a second copy beside it")
        let replaced = try #require(students.first { $0.id == student.id })
        #expect(replaced.source.sha256 == revised.files.first { $0.role == .student }?.sha256)
        #expect(replaced.status == .current && !replaced.hasInk && !replaced.isUpdated && replaced.title == student.title)
        #expect(try await harness.store.drawing(documentID: student.id, page: 0) == nil)
        // The ink is on the Mac, byte for byte, with the PDF it was drawn on named.
        let packages = try harness.packagesOnTheMac(mac)
        #expect(packages.map { $0.pages.map(\.drawing) } == [[ink]])
        #expect(packages.first?.pdfSHA256 == student.source.sha256)
        // The old PDF and its ink are also kept aside on the iPad.
        #expect(try harness.keptAside(in: harness.store.root) == [ink])
        #expect(try await harness.store.appliedDelivery()?.manifestGeneratedAt == revised.generatedAt)
        // A further sync has nothing to do.
        let again = try await harness.sync(revised, receiver: mac)
        #expect(again.backup == InkBackupReport())
        #expect(try await harness.store.documents().count == 2)
    }

    // MARK: - No confirmation, no change

    @Test(.timeLimit(.minutes(1))) func nothingChangesWhileTheMacDoesNotTakeTheBackup() async throws {
        let (harness, student, revised) = try await Self.inkedHarness(); defer { harness.remove() }
        let refusing = MemoryPutReceiver()
        refusing.refuseAll = true
        _ = try await harness.sync(revised, receiver: refusing)
        try await Self.expectUntouched(student, in: harness)
        // The disk filling up part-way through is no confirmation either.
        let full = MemoryPutReceiver()
        full.failWritesAfter = 10
        _ = try await harness.sync(revised, receiver: full)
        try await Self.expectUntouched(student, in: harness)
        #expect(try await harness.store.appliedDelivery()?.manifestGeneratedAt == fixtureDate, "so the next sync tries again")
        _ = try await harness.sync(revised, receiver: InkBackupStore(root: harness.macFolder))
        try await Self.expectReplaced(student, with: revised, in: harness)
    }

    /// A Companion from before the backup is never asked, so ink stays; everything else of its library is still filed.
    @Test(.timeLimit(.minutes(1))) func anOlderCompanionLeavesTheInkedWorksheetAsItIs() async throws {
        let (harness, student, _) = try await Self.inkedHarness(); defer { harness.remove() }
        let revised = try harness.manifest(generatedAt: fixtureDate.addingTimeInterval(3_600), extra: true, revised: [.student, .teacher])
        let result = try await harness.sync(revised, receiver: nil, serverVersions: 1...1)
        #expect(result.backup?.skipped == .macTooOld)
        #expect(try await harness.store.document(student.id) == student)
        #expect(try await harness.store.drawing(documentID: student.id, page: 0) == Self.ink)
        let documents = try await harness.store.documents()
        #expect(documents.count == 3 && documents.contains { $0.role == .teacher && $0.source == revised.files.first { $0.role == .teacher } })
        _ = try await harness.sync(revised, receiver: InkBackupStore(root: harness.macFolder))
        try await Self.expectReplaced(student, with: revised, in: harness)
    }

    /// The link drops in the middle of the ink, and then in the middle of the annotated PDF after it.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func aLostConnectionLeavesTheOldWorksheetWithItsInk(duringInk: Bool) async throws {
        let ink = duringInk ? syntheticBytes(3_000_000, seed: 5) : Self.ink
        let (harness, student, revised) = try await Self.inkedHarness(ink: ink, largeFlattened: !duringInk); defer { harness.remove() }
        let mac = InkBackupStore(root: harness.macFolder)
        let cut = try await harness.sync(revised, receiver: mac, cutClientBytesAfter: 1_500_000)
        #expect(cut.backup?.interrupted == true)
        try await Self.expectUntouched(student, ink: ink, in: harness)
        #expect(try harness.packagesOnTheMac(mac).count == (duringInk ? 0 : 1))
        _ = try await harness.sync(revised, receiver: mac)
        try await Self.expectReplaced(student, with: revised, in: harness)
        #expect(try harness.packagesOnTheMac(mac).last?.pages.map(\.drawing) == [ink])
    }

    /// The iPad remembers that this ink was backed up, but the Mac's copy is gone or damaged: the ledger is not enough.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func aCopyTheMacLostIsSentAgainBeforeAnythingIsCleared(deleted: Bool) async throws {
        let (harness, student, revised) = try await Self.inkedHarness(); defer { harness.remove() }
        let mac = InkBackupStore(root: harness.macFolder)
        _ = try await harness.sync(try harness.manifest(), receiver: mac)
        #expect(try harness.packagesOnTheMac(mac).count == 1)
        let entry = try #require(try mac.index(subject: "Synthetic Subject", paper: "Unit 1 - Paper 2").first { $0.kind == .ink })
        let copy = harness.macFolder.appendingPathComponent("Synthetic Subject/Unit 1 - Paper 2/\(entry.file)")
        try FileManager.default.removeItem(at: copy)
        if !deleted { try Data("cut short".utf8).write(to: copy) }
        _ = try await harness.sync(revised, receiver: mac)
        try await Self.expectReplaced(student, with: revised, in: harness)
        let newest = try #require(try mac.index(subject: "Synthetic Subject", paper: "Unit 1 - Paper 2").last { $0.kind == .ink })
        let bytes = try Data(contentsOf: harness.macFolder.appendingPathComponent("Synthetic Subject/Unit 1 - Paper 2/\(newest.file)"))
        #expect(try mac.index(subject: "Synthetic Subject", paper: "Unit 1 - Paper 2").filter { $0.kind == .ink }.count == 2, "received again")
        #expect(try InkPackage.decode(bytes).pages.map(\.drawing) == [Self.ink])
    }

    // MARK: - Ink written after the backup

    @Test(.timeLimit(.minutes(1))) func inkWrittenAfterTheBackupIsBackedUpToo() async throws {
        let (harness, student, revised) = try await Self.inkedHarness(); defer { harness.remove() }
        let mac = InkBackupStore(root: harness.macFolder)
        let late = Data("synthetic ink, one more stroke".utf8)
        let store = harness.store
        let once = Once()
        _ = try await harness.sync(revised, receiver: mac, beforeClearing: { id in
            if once.first() { try await store.saveDrawing(late, documentID: id, page: 0, hasInk: true) }
        })
        try await Self.expectReplaced(student, with: revised, in: harness)
        #expect(try harness.packagesOnTheMac(mac).map { $0.pages.map(\.drawing) } == [[Self.ink], [late]])
        #expect(try harness.keptAside(in: store.root) == [late])
    }

    @Test(.timeLimit(.minutes(1))) func aWorksheetThatIsStillBeingWrittenOnIsLeftAlone() async throws {
        let (harness, student, revised) = try await Self.inkedHarness(); defer { harness.remove() }
        let store = harness.store
        let strokes = Once()
        _ = try await harness.sync(revised, receiver: InkBackupStore(root: harness.macFolder), beforeClearing: { id in
            try await store.saveDrawing(Data("stroke \(strokes.count())".utf8), documentID: id, page: 0, hasInk: true)
        })
        #expect(strokes.total == ConfirmedInkQueue.attempts)
        try await Self.expectUntouched(student, ink: Data("stroke \(strokes.total)".utf8), in: harness)
    }

    @Test func aConfirmationIsOnlyGoodForThatInkOfThatWorksheetAsDelivered() async throws {
        let (harness, student, revised) = try await Self.inkedHarness(); defer { harness.remove() }
        let store = harness.store
        let entry = try #require(revised.files.first { $0.role == .student })
        let data = Data("\(BackupHarness.paper) student revised".utf8)
        let hash = try await store.inkSnapshot(documentID: student.id).hash
        for wrong in [ConfirmedInk(documentID: UUID(), inkHash: hash), ConfirmedInk(documentID: student.id, inkHash: .digest(data))] {
            await #expect(throws: LibraryError.inkChangedSinceBackup) {
                try await store.replaceDocument(student.id, data: data, entry: entry, pageCount: 1, confirmed: wrong)
            }
        }
        // Open: only a caller that has stopped its ink may.
        let right = ConfirmedInk(documentID: student.id, inkHash: hash)
        try await store.pinDocument(student.id)
        await #expect(throws: LibraryError.documentInUse) {
            try await store.replaceDocument(student.id, data: data, entry: entry, pageCount: 1, confirmed: right)
        }
        try await Self.expectUntouched(student, in: harness)
        try await store.replaceDocument(student.id, data: data, entry: entry, pageCount: 1, confirmed: right, isOpen: true)
        // An editor that still holds the old pages cannot put its ink on the new PDF.
        await #expect(throws: LibraryError.worksheetReplaced) {
            try await store.saveDrawing(Self.ink, documentID: student.id, pageID: "pdf-0", hasInk: true, pdf: student.source.sha256)
        }
        #expect(try await store.document(student.id).hasInk == false)
        #expect(try await store.drawing(documentID: student.id, page: 0) == nil)
        try await store.saveDrawing(Self.ink, documentID: student.id, pageID: "pdf-0", hasInk: true, pdf: entry.sha256)
        #expect(try await store.document(student.id).hasInk)
    }

    // MARK: - The app stopped in the middle

    /// The library as it is on disk at each step of the change, each opened afresh as the next launch would: the old
    /// worksheet with its ink, or the new one with the ink set aside and on the Mac. Never neither, and never two.
    @Test(.timeLimit(.minutes(1))) func theAppStoppedAtAnyStepLosesNothing() async throws {
        let (harness, student, revised) = try await Self.inkedHarness(); defer { harness.remove() }
        let mac = InkBackupStore(root: harness.macFolder)
        let root = harness.store.root
        let base = harness.base
        await harness.store.setReplacementStep { step in
            try! FileManager.default.copyItem(at: root, to: base.appendingPathComponent("Stopped \(step)"))
        }
        _ = try await harness.sync(revised, receiver: mac)
        #expect(try harness.packagesOnTheMac(mac).map { $0.pages.map(\.drawing) } == [[Self.ink]])
        var replaced: [Bool] = []
        for step in 0...4 {
            let stopped = base.appendingPathComponent("Stopped \(step)")
            let store = try LibraryStore(root: stopped)
            let students = try await store.documents().filter { $0.role == .student }
            #expect(students.map(\.id) == [student.id], "step \(step)")
            let ink = try await store.drawing(documentID: student.id, page: 0)
            if students.first?.source.sha256 == student.source.sha256 {
                #expect(ink == Self.ink && students.first?.hasInk == true, "step \(step)")
                replaced.append(false)
            } else {
                #expect(ink == nil && students.first?.hasInk == false, "step \(step)")
                #expect(try harness.keptAside(in: stopped) == [Self.ink], "step \(step)")
                replaced.append(true)
            }
        }
        #expect(replaced == [false, false, false, true, true])
    }

    // MARK: - What counts as work, and what is not a delivery

    @Test(.timeLimit(.minutes(1))) func aTeacherCopyWithInkAndAWorksheetWithOnlyAddedPagesAreBackedUpFirst() async throws {
        let harness = try BackupHarness(); defer { harness.remove() }
        let mac = InkBackupStore(root: harness.macFolder)
        _ = try await harness.sync(try harness.manifest(), receiver: mac)
        let documents = try await harness.store.documents()
        let teacher = try #require(documents.first { $0.role == .teacher })
        let student = try #require(documents.first { $0.role == .student })
        try await harness.store.saveDrawing(Self.ink, documentID: teacher.id, page: 0, hasInk: true)
        let pages = try await harness.store.insertPage(.a4Squared, at: 1, documentID: student.id)

        let revised = try harness.manifest(generatedAt: fixtureDate.addingTimeInterval(3_600), revised: [.student, .teacher])
        let refusing = MemoryPutReceiver()
        refusing.refuseAll = true
        _ = try await harness.sync(revised, receiver: refusing)
        #expect(try await harness.store.pageManifest(documentID: student.id) == pages)
        #expect(try await harness.store.drawing(documentID: teacher.id, page: 0) == Self.ink)

        _ = try await harness.sync(revised, receiver: mac)
        let after = try await harness.store.documents()
        #expect(Set(after.map(\.id)) == [student.id, teacher.id] && after.allSatisfy { !$0.hasInk && $0.status == .current })
        #expect(Set(after.map(\.source.sha256)) == Set(revised.files.map(\.sha256)))
        let packages = try harness.packagesOnTheMac(mac)
        #expect(packages.first { $0.documentID == teacher.id }?.pages.map(\.drawing) == [Self.ink])
        #expect(packages.first { $0.documentID == student.id }?.layout == pages.pages)
    }

    @Test(.timeLimit(.minutes(1))) func notebooksAndImportsAreNeverClearedReplacedOrArchived() async throws {
        let harness = try BackupHarness(); defer { harness.remove() }
        let mac = InkBackupStore(root: harness.macFolder)
        let store = harness.store
        _ = try await harness.sync(try harness.manifest(), receiver: mac)
        let offer = try ImportOffer(name: "Synthetic Sheet.pdf", folder: "Synthetic Folder", sha256: .digest(Data("sheet".utf8)), size: 5,
                                    modifiedAt: fixtureDate)
        let source = try SourcePath(classFolder: "Synthetic Class", relativePath: "own.pdf")
        let own = [try await store.createGridNotebook(pdf: Data("grid".utf8)), try await store.importFromMac(offer, data: Data("sheet".utf8), pageCount: 1),
                   try await store.importPDF(data: Data("own".utf8), source: source, pageCount: 1)]
        for record in own { try await store.saveDrawing(Self.ink, documentID: record.id, page: 0, hasInk: true) }
        // The teacher's own import, brought in again after a change, still keeps the inked one beside it.
        _ = try await store.importPDF(data: Data("own, changed".utf8), source: source, pageCount: 1)
        let before = try await store.documents().filter { $0.paperKey == nil }
        #expect(before.count == 4)

        _ = try await harness.sync(try harness.manifest(generatedAt: fixtureDate.addingTimeInterval(3_600), revised: [.student]), receiver: mac)
        #expect(try await store.documents().filter { $0.paperKey == nil } == before)
        for record in own { #expect(try await store.drawing(documentID: record.id, page: 0) == Self.ink) }
        // Not even with a confirmation in hand.
        let mine = ConfirmedInk(documentID: own[2].id, inkHash: try await store.inkSnapshot(documentID: own[2].id).hash)
        let entry = try publishedEntry("paper-9", .student)
        await #expect(throws: (any Error).self) {
            try await store.replaceDocument(own[2].id, data: Data("paper-9 student".utf8), entry: entry, pageCount: 1, confirmed: mine)
        }
    }

    // MARK: - Older versions that are already there

    @Test(.timeLimit(.minutes(1))) func olderVersionsGoToArchivedOnceTheirInkIsOnTheMac() async throws {
        let (harness, student, revised) = try await Self.inkedHarness(); defer { harness.remove() }
        let mac = InkBackupStore(root: harness.macFolder)
        let store = harness.store
        let entry = try #require(revised.files.first { $0.role == .student })
        // What the iPad did before EP245: the new bytes beside the inked worksheet.
        let updated = try await store.addVersion(olderDocumentID: student.id, data: Data("\(BackupHarness.paper) student revised".utf8),
                                                 entry: entry, pageCount: 1, now: fixtureDate)
        try await store.saveDrawing(Data("ink on the new one".utf8), documentID: updated.id, page: 0, hasInk: true)

        // Not backed up, or open: it stays where it is.
        let refusing = MemoryPutReceiver()
        refusing.refuseAll = true
        _ = try await harness.sync(revised, receiver: refusing)
        #expect(try await store.document(student.id).status == .olderVersion)
        _ = try await harness.sync(revised, receiver: nil, serverVersions: 1...1)
        #expect(try await store.document(student.id).status == .olderVersion)
        try await store.pinDocument(student.id)
        _ = try await harness.sync(revised, receiver: mac)
        #expect(try await store.document(student.id).status == .olderVersion)
        await store.unpinDocument(student.id)

        _ = try await harness.sync(revised, receiver: mac)
        let archived = try await store.document(student.id)
        #expect(archived.status == .archived && archived.hasInk && archived.source == student.source)
        #expect(try await store.drawing(documentID: student.id, page: 0) == Self.ink)
        #expect(try harness.packagesOnTheMac(mac).contains { $0.documentID == student.id && $0.pages.map(\.drawing) == [Self.ink] })
        // The one in use is not touched.
        let current = try await store.document(updated.id)
        #expect(current.status == .current && current.hasInk)
        #expect(try await store.drawing(documentID: updated.id, page: 0) == Data("ink on the new one".utf8))

        // Again: nothing is found and nothing is sent.
        #expect(try await store.olderVersionsToArchive().isEmpty)
        let before = try await store.documents()
        #expect(try await harness.sync(revised, receiver: mac).backup == InkBackupReport())
        #expect(try await store.documents() == before)
    }

    // MARK: - Helpers

    static let ink = Data("synthetic ink".utf8)

    /// A synced library whose Student copy has `ink`, that copy, and a manifest with new bytes for it.
    static func inkedHarness(ink: Data = ink, largeFlattened: Bool = false) async throws -> (BackupHarness, DocumentRecord, Manifest) {
        let harness = try BackupHarness(largeFlattened: largeFlattened)
        _ = try await harness.sync(try harness.manifest(), receiver: InkBackupStore(root: harness.macFolder))
        let id = try #require(try await harness.store.documents().first { $0.role == .student }).id
        try await harness.store.saveDrawing(ink, documentID: id, page: 0, hasInk: true)
        return (harness, try await harness.store.document(id),
                try harness.manifest(generatedAt: fixtureDate.addingTimeInterval(3_600), revised: [.student]))
    }

    static func expectUntouched(_ student: DocumentRecord, ink: Data = ink, in harness: BackupHarness,
                                sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let students = try await harness.store.documents().filter { $0.role == .student }
        #expect(students == [student], sourceLocation: sourceLocation)
        #expect(try await harness.store.drawing(documentID: student.id, page: 0) == ink, sourceLocation: sourceLocation)
        #expect(try harness.keptAside(in: harness.store.root).isEmpty, sourceLocation: sourceLocation)
    }

    static func expectReplaced(_ student: DocumentRecord, with manifest: Manifest, in harness: BackupHarness,
                               sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let new = try await harness.store.document(student.id)
        #expect(new.source == manifest.files.first { $0.role == .student }, sourceLocation: sourceLocation)
        #expect(new.status == .current && !new.hasInk, sourceLocation: sourceLocation)
        #expect(try await harness.store.documents().filter { $0.paperKey == student.paperKey && $0.role == .student }.count == 1,
                sourceLocation: sourceLocation)
        #expect(try await harness.store.appliedDelivery()?.manifestGeneratedAt == manifest.generatedAt, sourceLocation: sourceLocation)
    }
}

/// Counts calls across tasks.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    var total: Int { lock.withLock { calls } }
    @discardableResult func count() -> Int { lock.withLock { calls += 1; return calls } }
    func first() -> Bool { count() == 1 }
}

extension BackupHarness {
    /// Every drawing in the versions a replacement set aside.
    func keptAside(in root: URL) throws -> [Data] {
        let previous = root.appendingPathComponent(".Previous")
        guard FileManager.default.fileExists(atPath: previous.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: previous, includingPropertiesForKeys: nil).flatMap { version in
            let ink = version.appendingPathComponent("ink")
            return try ((try? FileManager.default.contentsOfDirectory(atPath: ink.path)) ?? []).map { try Data(contentsOf: ink.appendingPathComponent($0)) }
        }
    }

    func packagesOnTheMac(_ mac: InkBackupStore) throws -> [InkPackage] {
        try mac.index(subject: "Synthetic Subject", paper: "Unit 1 - Paper 2").filter { $0.kind == .ink }.map {
            try InkPackage.decode(Data(contentsOf: macFolder.appendingPathComponent("Synthetic Subject/Unit 1 - Paper 2/\($0.file)")))
        }
    }
}
#endif
