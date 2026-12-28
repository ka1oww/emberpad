import XCTest
import UIKit
import PencilKit
import PDFKit
import EmberSyncKit
@testable import EmberPad

/// EP-24, iPad side: `SyncClient` against a minimal in-test server built on the EP-21 `WireServerSession` (the
/// real Companion server is covered by `SyncServerTests`). The download is filed through `LibraryController.fileInbox`, the
/// Inbox path, so the ink rules are checked here through sync: an inked worksheet is replaced only once the Mac holds
/// its ink (EP245), open worksheets wait, and nothing is archived from a cut-short sync. `OpenWorksheetUpdateTests` has
/// the open editor. Every PDF and name is synthetic.
@MainActor
final class SyncClientTests: XCTestCase {
    private var base: URL!
    private var store: LibraryStore!
    private var library: LibraryController!
    private var folder: LibrarySyncFolder!
    private var defaults: UserDefaults!
    private var mac: SyntheticMac!
    private let generatedAt = Date(timeIntervalSince1970: 1_793_900_000)

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("EmberPadSyncTests-" + UUID().uuidString)
        store = try LibraryStore(root: base.appendingPathComponent("Library", isDirectory: true))
        folder = LibrarySyncFolder(root: base.appendingPathComponent("Sync", isDirectory: true))
        library = LibraryController(store: store, inbox: base.appendingPathComponent("Inbox", isDirectory: true), syncFolder: folder)
        defaults = UserDefaults(suiteName: "EmberPadSyncTests-" + UUID().uuidString)
        mac = SyntheticMac()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: base)
    }

    private lazy var credential = try! PairingCredential.generate()

    private func client(paired: Bool = true, backup: Bool = false, connect: SyncClient.Connector? = nil) throws -> SyncClient {
        let credential = self.credential
        let mac = self.mac!
        return SyncClient(library: library, folder: folder, credential: { paired ? credential : nil },
                          connect: connect ?? { _ in try await mac.connect() }, defaults: defaults,
                          backupLedger: backup ? base.appendingPathComponent("Backup/ledger.json") : nil)
    }

    /// A real PencilKit drawing with one synthetic stroke, so the flattened copy has ink to draw.
    private func drawing(_ x: CGFloat) -> Data {
        let points = [PKStrokePoint(location: CGPoint(x: x, y: 40), timeOffset: 0, size: CGSize(width: 4, height: 4),
                                    opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2),
                      PKStrokePoint(location: CGPoint(x: x + 60, y: 90), timeOffset: 0.1, size: CGSize(width: 4, height: 4),
                                    opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)]
        let stroke = PKStroke(ink: PKInk(.pen, color: .black), path: PKStrokePath(controlPoints: points, creationDate: Date(timeIntervalSince1970: 0)))
        return PKDrawing(strokes: [stroke]).dataRepresentation()
    }

    private func syncOnce(_ sync: SyncClient) async {
        sync.sync()
        await sync.waitUntilIdle()
    }

    private func current() async throws -> [DocumentRecord] {
        try await store.documents().filter { $0.status == .current && !$0.source.isArchived }
    }

    func testSyncFilesNewPapersAndRecordsTheLastSyncedTime() async throws {
        mac.publish([("sheet-1", 2), ("sheet-2", 1)], generatedAt: generatedAt)
        let sync = try client()
        XCTAssertNil(sync.lastSynced)
        await syncOnce(sync)

        let documents = try await current()
        XCTAssertEqual(Set(documents.map(\.title)), ["Synthetic sheet-1", "Synthetic sheet-2"])
        XCTAssertEqual(documents.first { $0.title == "Synthetic sheet-1" }?.pageCount, 2)
        let last = try XCTUnwrap(sync.lastSynced)
        XCTAssertEqual(defaults.object(forKey: SyncClient.lastSyncedKey) as? Date, last)
        XCTAssertNil(sync.notice)
        XCTAssertEqual(sync.phase, .idle)
        XCTAssertFalse(sync.isSyncing)
        XCTAssertEqual(mac.connections, 1)

        // A later client reads the last-synced time back.
        XCTAssertEqual(try client().lastSynced, last)
    }

    // MARK: EP245, an updated worksheet with ink

    /// Synced, then written on: the worksheet every test below updates.
    private func syncInkedSheet(_ sync: SyncClient) async throws -> (DocumentRecord, Data) {
        library.quietAfterInk = 0
        mac.publish([("sheet-1", 1), ("sheet-2", 1)], generatedAt: generatedAt)
        await syncOnce(sync)
        let synced = try await current()
        let sheet = try XCTUnwrap(synced.first { $0.title == "Synthetic sheet-1" })
        let ink = drawing(20)
        try await store.saveDrawing(ink, documentID: sheet.id, page: 0, hasInk: true)
        return (try await store.document(sheet.id), ink)
    }

    private func reviseSheet(after minutes: Double = 1) {
        mac.publish([("sheet-1", 3), ("sheet-2", 1)], generatedAt: generatedAt.addingTimeInterval(minutes * 60))
    }

    private func assertUntouched(_ sheet: DocumentRecord, _ ink: Data, _ why: String, line: UInt = #line) async throws {
        let now = try await store.document(sheet.id)
        XCTAssertEqual(now.source.sha256, sheet.source.sha256, why, line: line)
        XCTAssertEqual(now.status, .current, why, line: line)
        let kept = try await store.drawing(documentID: sheet.id, page: 0)
        XCTAssertEqual(kept, ink, why, line: line)
        let all = try await store.documents()
        XCTAssertEqual(all.count, 2, "no second copy: " + why, line: line)
    }

    private func assertReplaced(_ sheet: DocumentRecord, line: UInt = #line) async throws {
        let now = try await store.document(sheet.id)
        XCTAssertEqual(now.pageCount, 3, line: line)
        XCTAssertFalse(now.hasInk, line: line)
        let left = try await store.drawing(documentID: sheet.id, page: 0)
        XCTAssertNil(left, line: line)
        let all = try await store.documents()
        XCTAssertEqual(all.count, 2, "one worksheet, not an Updated copy beside it", line: line)
    }

    func testNewBytesReplaceAnInkedWorksheetInPlaceOnceTheMacHasItsInk() async throws {
        let sync = try client(backup: true)
        let (sheet, ink) = try await syncInkedSheet(sync)
        let firstSynced = sync.lastSynced
        mac.backups = SyntheticBackupFolder()
        reviseSheet()
        await syncOnce(sync)

        try await assertReplaced(sheet)
        let received = try XCTUnwrap(mac.backups?.received)
        XCTAssertEqual(received.map(\.header.kind), [.ink, .flattened])
        XCTAssertEqual(received.map(\.header.documentID), [sheet.id, sheet.id])
        XCTAssertEqual(try InkPackage.decode(received[0].bytes).pages.first?.drawing, ink, "the very ink that was cleared")
        // One sync does it all: it counts as done.
        XCTAssertNil(sync.notice)
        XCTAssertNil(sync.backupNotice)
        XCTAssertNotEqual(sync.lastSynced, firstSynced)
        XCTAssertTrue(library.waitingUpdates.isEmpty)
        XCTAssertEqual(library.documents.first { $0.id == sheet.id }?.pageCount, 3, "the library shows it")

        let filed = try await store.appliedDelivery()?.manifestGeneratedAt
        XCTAssertEqual(filed, generatedAt.addingTimeInterval(60))
    }

    /// A Mac that refuses the backup, one too old to take it, and an iPad with no backup at all: nothing changes, the
    /// other worksheets still file, and the next sync with a Mac that takes it finishes.
    func testAnInkedWorksheetStaysUntilTheMacConfirmsItsInk() async throws {
        let sync = try client(backup: true)
        let (sheet, ink) = try await syncInkedSheet(sync)
        mac.publish([("sheet-1", 3), ("sheet-2", 2)], generatedAt: generatedAt.addingTimeInterval(60))

        await syncOnce(sync)
        try await assertUntouched(sheet, ink, "the Mac refused the backup")
        XCTAssertEqual(sync.notice, SyncClient.waitingNotice(1))
        let other = try await current().first { $0.title == "Synthetic sheet-2" }
        XCTAssertEqual(other?.pageCount, 2, "the other worksheets are filed")

        mac.backups = SyntheticBackupFolder()
        mac.versions = 1...1
        await syncOnce(sync)
        try await assertUntouched(sheet, ink, "an older Companion takes no backup")

        await syncOnce(try client())
        try await assertUntouched(sheet, ink, "no backup is kept")

        mac.versions = WireProtocol.supportedVersions
        await syncOnce(sync)
        try await assertReplaced(sheet)
        XCTAssertNil(sync.notice)
    }

    /// Ink from the last five minutes is still being written, also after a relaunch, so its worksheet waits. The quiet
    /// check comes back to it by itself.
    func testAWorksheetWrittenOnMomentsAgoWaits() async throws {
        let sync = try client(backup: true)
        let (sheet, ink) = try await syncInkedSheet(sync)
        library.quietAfterInk = 300
        mac.backups = SyntheticBackupFolder()
        reviseSheet()
        let checked = await sync.checkForChanges()
        XCTAssertEqual(checked, .synced)
        try await assertUntouched(sheet, ink, "written on moments ago")
        XCTAssertEqual(mac.backups?.received.count, 2, "its ink is backed up all the same")
        XCTAssertEqual(sync.notice, SyncClient.waitingNotice(1))

        // Relaunched: the time comes from the saved ink.
        let relaunched = LibraryController(store: try LibraryStore(root: base.appendingPathComponent("Library", isDirectory: true)),
                                           inbox: base.appendingPathComponent("Inbox", isDirectory: true), syncFolder: folder)
        await relaunched.fileInbox()
        XCTAssertEqual(relaunched.waitingUpdates.map(\.documentID), [sheet.id])
        let requests = await relaunched.inkClearRequests()
        XCTAssertTrue(requests.isEmpty)

        library.quietAfterInk = 0
        let later = await sync.checkForChanges()
        XCTAssertEqual(later, .synced)
        try await assertReplaced(sheet)
        XCTAssertNil(sync.notice)
    }

    func testNoWorksheetIsUpdatedWhilePresentingOrRecording() async throws {
        let sync = try client(backup: true)
        let (sheet, ink) = try await syncInkedSheet(sync)
        mac.backups = SyntheticBackupFolder()
        var inClass = true
        library.holdsUpdates = { inClass }
        reviseSheet()
        await syncOnce(sync)
        try await assertUntouched(sheet, ink, "the class is watching")

        // The class starts after the ink went to the Mac and before the update.
        inClass = false
        let requests = await library.inkClearRequests()
        XCTAssertEqual(requests.map(\.documentID), [sheet.id])
        inClass = true
        let left = await clear(requests)
        XCTAssertEqual(left, [sheet.id])
        try await assertUntouched(sheet, ink, "class started just then")

        inClass = false
        await syncOnce(sync)
        try await assertReplaced(sheet)
    }

    /// Runs `requests` against a Mac that confirms everything; returns the worksheets left for the next sync.
    private func clear(_ requests: [InkClearRequest]) async -> [UUID] {
        let backup = InkBackupQueue(store: store, ledgerURL: base.appendingPathComponent("Backup/by-hand.json"),
                                    serviceID: credential.serviceID, flatten: FlattenedExport.backupRenderer(store: store))
        let queue = ConfirmedInkQueue(store: store, backup: backup, requests: requests)
        while let upload = await queue.next() { await queue.confirmed(upload) }
        return Array(await queue.waiting.keys)
    }

    /// An older version left beside its current worksheet goes to Archived with its ink, once the Mac has that ink.
    func testAnOlderVersionIsArchivedOnceItsInkIsOnTheMac() async throws {
        let sync = try client(backup: true)
        let (sheet, ink) = try await syncInkedSheet(sync)
        // As an earlier version of the app left it: the inked worksheet, and the current one beside it.
        try await store.archive(documentID: sheet.id)
        reviseSheet()
        await syncOnce(sync)
        await library.unarchiveDocument(sheet.id)
        let beside = try await store.document(sheet.id)
        XCTAssertEqual(beside.status, .olderVersion)
        XCTAssertFalse(beside.showsAsArchived)

        await syncOnce(sync)
        let refused = try await store.document(sheet.id)
        XCTAssertFalse(refused.showsAsArchived, "the Mac did not take its ink")

        mac.backups = SyntheticBackupFolder()
        await syncOnce(sync)
        let archived = try await store.document(sheet.id)
        XCTAssertTrue(archived.showsAsArchived)
        let kept = try await store.drawing(documentID: sheet.id, page: 0)
        XCTAssertEqual(kept, ink)
        XCTAssertTrue(library.documents.contains { $0.id == sheet.id && $0.showsAsArchived }, "the library shows it there")
        let sent = mac.backups?.received.count
        await syncOnce(sync)
        XCTAssertEqual(mac.backups?.received.count, sent, "a second sync finds nothing to do")
        let current = try await current().filter { $0.title == "Synthetic sheet-1" }
        XCTAssertEqual(current.count, 1)
    }

    func testAnOpenWorksheetIsNotReplacedWhileItIsOpen() async throws {
        mac.publish([("sheet-1", 1), ("sheet-2", 1)], generatedAt: generatedAt)
        let sync = try client()
        await syncOnce(sync)
        let firstSynced = try XCTUnwrap(sync.lastSynced)
        let synced = try await current()
        let open = try XCTUnwrap(synced.first { $0.title == "Synthetic sheet-1" })
        _ = try await library.open(open.id)

        // The Mac revises the open sheet and drops the other one.
        mac.publish([("sheet-1", 2)], generatedAt: generatedAt.addingTimeInterval(60))
        await syncOnce(sync)
        let stillOpen = try await store.document(open.id)
        XCTAssertEqual(stillOpen.source.sha256, open.source.sha256)
        // Incomplete, so nothing is archived and the sync is not counted as done.
        let kept = try await current()
        XCTAssertTrue(kept.contains { $0.title == "Synthetic sheet-2" })
        XCTAssertEqual(sync.lastSynced, firstSynced)
        XCTAssertNotNil(sync.notice)

        try await library.close(open.id)
        await syncOnce(sync)
        let replaced = try await store.document(open.id)
        XCTAssertEqual(replaced.pageCount, 2)
        let afterClose = try await current()
        XCTAssertFalse(afterClose.contains { $0.title == "Synthetic sheet-2" })
        XCTAssertNotEqual(sync.lastSynced, firstSynced)
        XCTAssertNil(sync.notice)
    }

    func testACutShortSyncFilesWhatArrivedAndArchivesNothing() async throws {
        mac.publish([("sheet-1", 1), ("sheet-2", 1)], generatedAt: generatedAt)
        let sync = try client()
        await syncOnce(sync)

        mac.publish([("sheet-1", 1), ("sheet-3", 1), ("sheet-4", 1)], generatedAt: generatedAt.addingTimeInterval(60))
        mac.withhold("sheet-4")
        await syncOnce(sync)
        var titles = Set(try await current().map(\.title))
        XCTAssertEqual(titles, ["Synthetic sheet-1", "Synthetic sheet-2", "Synthetic sheet-3"])
        XCTAssertNotNil(sync.notice)

        mac.withhold(nil)
        await syncOnce(sync)
        titles = Set(try await current().map(\.title))
        XCTAssertEqual(titles, ["Synthetic sheet-1", "Synthetic sheet-3", "Synthetic sheet-4"])
        XCTAssertNil(sync.notice)
    }

    func testAnUnpairedIPadNeverConnects() async throws {
        mac.publish([("sheet-1", 1)], generatedAt: generatedAt)
        let sync = try client(paired: false)
        await syncOnce(sync)
        XCTAssertEqual(mac.connections, 0)
        XCTAssertNil(sync.lastSynced)
        let documents = try await store.documents()
        XCTAssertTrue(documents.isEmpty)
    }

    func testLeavingTheForegroundCancelsTheSync() async throws {
        let sync = try client(connect: { _ in
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        })
        sync.sync()
        XCTAssertTrue(sync.isSyncing)
        sync.suspend()
        await sync.waitUntilIdle()
        XCTAssertFalse(sync.isSyncing)
        XCTAssertEqual(sync.phase, .idle)
        XCTAssertNil(sync.lastSynced)
        XCTAssertNil(sync.notice)
    }

    func testTheAppDeclaresLocalNetworkUseAndTheSyncService() {
        let usage = Bundle.main.object(forInfoDictionaryKey: "NSLocalNetworkUsageDescription") as? String
        XCTAssertTrue(usage?.contains("Ember Companion") == true)
        let services = Bundle.main.object(forInfoDictionaryKey: "NSBonjourServices") as? [String] ?? []
        XCTAssertTrue(services.contains(PairingTLS.serviceType))
        XCTAssertTrue(services.contains(PeerHello.serviceType))
    }

    // MARK: EP-33 ink backup

    func testChangedInkIsBackedUpToTheMacAfterTheLibraryIsFiled() async throws {
        mac.publish([("sheet-1", 2), ("sheet-2", 1)], generatedAt: generatedAt)
        mac.backups = SyntheticBackupFolder()
        let sync = try client(backup: true)
        await syncOnce(sync)
        // No ink yet, so nothing to send, and the backup is up to date.
        XCTAssertEqual(mac.backups?.received.count, 0)
        XCTAssertNotNil(sync.lastBackedUp)
        let synced = try await current()
        let sheet = try XCTUnwrap(synced.first { $0.title == "Synthetic sheet-1" })
        let ink = drawing(20)
        try await store.saveDrawing(ink, documentID: sheet.id, page: 1, hasInk: true)

        await syncOnce(sync)
        let received = try XCTUnwrap(mac.backups?.received)
        XCTAssertEqual(received.map(\.header.kind), [.ink, .flattened])
        XCTAssertEqual(received.map(\.header.documentID), [sheet.id, sheet.id])
        XCTAssertEqual(received[0].header.subject, "Synthetic Subject")
        let package = try InkPackage.decode(received[0].bytes)
        XCTAssertEqual(package.pages.map(\.page), [1])
        XCTAssertEqual(package.pages.first?.drawing, ink)
        XCTAssertEqual(package.pdfSHA256, sheet.source.sha256)
        let flattened = try XCTUnwrap(PDFDocument(data: received[1].bytes))
        XCTAssertEqual(flattened.pageCount, 2)
        XCTAssertNil(sync.notice)
        XCTAssertNil(sync.backupNotice)
        XCTAssertNotNil(sync.lastSynced)
        // The backup only read the ink.
        let kept = try await store.drawing(documentID: sheet.id, page: 1)
        XCTAssertEqual(kept, ink)

        // Unchanged ink is not sent again; changed ink is.
        await syncOnce(sync)
        XCTAssertEqual(mac.backups?.received.count, 2)
        try await store.saveDrawing(drawing(80), documentID: sheet.id, page: 1, hasInk: true)
        await syncOnce(sync)
        XCTAssertEqual(mac.backups?.received.count, 4)
    }

    func testABackupTheMacCannotTakeNeverFailsTheSyncAndIsRetried() async throws {
        mac.publish([("sheet-1", 1)], generatedAt: generatedAt)
        let sync = try client(backup: true)
        await syncOnce(sync)
        let synced = try await current()
        let sheet = try XCTUnwrap(synced.first)
        try await store.saveDrawing(drawing(30), documentID: sheet.id, page: 0, hasInk: true)
        let backedUpBefore = sync.lastBackedUp

        // This Mac has no backup folder: both copies are refused, and the library sync is still a success.
        mac.publish([("sheet-1", 1), ("sheet-2", 1)], generatedAt: generatedAt.addingTimeInterval(60))
        await syncOnce(sync)
        let titles = Set(try await current().map(\.title))
        XCTAssertEqual(titles, ["Synthetic sheet-1", "Synthetic sheet-2"])
        XCTAssertNil(sync.notice)
        XCTAssertNotNil(sync.lastSynced)
        XCTAssertNotNil(sync.backupNotice)
        XCTAssertEqual(sync.lastBackedUp, backedUpBefore)

        mac.backups = SyntheticBackupFolder()
        await syncOnce(sync)
        XCTAssertEqual(mac.backups?.received.map(\.header.kind), [.ink, .flattened])
        XCTAssertNil(sync.backupNotice)
        XCTAssertNotEqual(sync.lastBackedUp, backedUpBefore)
    }

    func testAnOlderCompanionStillSyncsAndIsAskedToUpdate() async throws {
        mac.publish([("sheet-1", 1)], generatedAt: generatedAt)
        mac.backups = SyntheticBackupFolder()
        mac.versions = 1...1
        let sync = try client(backup: true)
        await syncOnce(sync)
        let synced = try await current()
        let sheet = try XCTUnwrap(synced.first)
        try await store.saveDrawing(drawing(30), documentID: sheet.id, page: 0, hasInk: true)
        mac.publish([("sheet-1", 1), ("sheet-2", 1)], generatedAt: generatedAt.addingTimeInterval(60))
        await syncOnce(sync)
        let count = try await current().count
        XCTAssertEqual(count, 2)
        XCTAssertNil(sync.notice)
        XCTAssertEqual(sync.backupNotice, SyncClient.notice(for: { var r = InkBackupReport(); r.skipped = .macTooOld; return r }(), unrendered: 0))
        XCTAssertEqual(mac.backups?.received.count, 0)
        XCTAssertNil(sync.lastBackedUp)
    }

    func testAMacThatIsNotFoundLeavesANoticeAndChangesNothing() async throws {
        let sync = try client(connect: { _ in throw LibrarySyncConnectError.macNotFound })
        await syncOnce(sync)
        XCTAssertEqual(sync.notice, SyncClient.notice(for: LibrarySyncConnectError.macNotFound))
        XCTAssertNil(sync.lastSynced)
        let documents = try await store.documents()
        XCTAssertTrue(documents.isEmpty)
    }

    /// EP-25 error copy: plain, short. A Mac that refused the connection names pairing again with a new
    /// code, because the usual cause is that the Mac forgot or re-paired this iPad.
    func testErrorCopyIsPlainShortCopy() {
        XCTAssertEqual(SyncClient.notice(for: LibrarySyncConnectError.macNotFound),
                       "Your Mac was not found nearby. Open Ember Companion on the Mac, then try Sync now.")
        XCTAssertEqual(SyncClient.notice(for: NetworkWireTransportError.connectFailed("reset")),
                       "The Mac refused this pairing. If the Companion forgot this iPad, pair again with a new code.")
        XCTAssertEqual(SyncClient.notice(for: NetworkWireTransportError.connectTimedOut),
                       "The Mac did not answer in time. Keep the iPad near the Mac, then try Sync now.")
        let stackError = LibrarySyncError.manifestUnavailable(.notFound)
        XCTAssertEqual(SyncClient.notice(for: stackError), stackError.errorDescription)
    }

    /// The pairing itself failing before sync starts keeps the Keychain error's plain copy.
    func testAPairingStoreErrorKeepsItsPlainCopy() async throws {
        let sync = SyncClient(library: library, folder: folder,
                              credential: { throw PairingError.corruptRecord },
                              connect: { _ in try await self.mac.connect() })
        mac.publish([("sheet-1", 1)], generatedAt: generatedAt)
        await syncOnce(sync)
        XCTAssertEqual(sync.notice, SyncClient.notice(for: PairingError.corruptRecord))
        XCTAssertEqual(sync.phase, .idle)
        let documents = try await store.documents()
        XCTAssertTrue(documents.isEmpty)
    }
}

/// The Mac side for these tests: serves a synthetic library over an in-memory transport with the EP-21 server session.
final class SyntheticMac: @unchecked Sendable {
    private let lock = NSLock()
    private var manifest: Manifest?
    private var files: [ContentHash: Data] = [:]
    private var withheld: ContentHash?
    private var byName: [String: ContentHash] = [:]
    private var built: [String: Data] = [:]
    private var connectionCount = 0
    private var backupFolder: SyntheticBackupFolder?
    private var versionRange = WireProtocol.supportedVersions

    private var manifestCount = 0
    private var digestCount = 0

    var connections: Int { lock.withLock { connectionCount } }
    /// MANIFEST frames sent, by every connection so far (EP91: a quiet check must send none).
    var manifestsServed: Int { lock.withLock { manifestCount } }
    /// DIGEST frames sent, by every connection so far.
    var digestsServed: Int { lock.withLock { digestCount } }
    /// Where this Mac keeps PUT backups; nil plays a Companion with no backup folder (every PUT is refused).
    var backups: SyntheticBackupFolder? {
        get { lock.withLock { backupFolder } }
        set { lock.withLock { backupFolder = newValue } }
    }
    /// Protocol versions this Mac speaks; `1...1` plays a Companion from before the backup.
    var versions: ClosedRange<UInt16> {
        get { lock.withLock { versionRange } }
        set { lock.withLock { versionRange = newValue } }
    }

    /// Publishes papers by name with a page count; the same name and page count always gives the same bytes.
    /// `teachers` are the papers that have a paired Teacher copy too, one page longer. `homework` is made from each
    /// paper's entry, as the Mac makes it from its Homework folder (EP248).
    func publish(_ papers: [(name: String, pages: Int)], teachers: Set<String> = [], generatedAt: Date,
                 homework: ((ManifestEntry) -> HomeworkInstruction?)? = nil) {
        let copies = papers.map { (name: $0.name, file: $0.name, pages: $0.pages, role: DocumentRole.student) }
            + papers.filter { teachers.contains($0.name) }.map {
                (name: $0.name, file: $0.name + " answers", pages: $0.pages + 1, role: DocumentRole.teacher)
            }
        let built = lock.withLock {
            copies.map { paper in
                let key = "\(paper.file)/\(paper.pages)"
                if self.built[key] == nil { self.built[key] = Self.pdf(named: paper.file, pages: paper.pages) }
                return (paper, self.built[key]!)
            }
        }
        let entries = built.map { paper, data in
            try! ManifestEntry(source: SourcePath(classFolder: "Synthetic Class", relativePath: "Topic/\(paper.file).pdf"),
                               sha256: .digest(data), size: Int64(data.count), modifiedAt: generatedAt,
                               publication: Publication(subject: "Synthetic Subject", paperKey: PaperKey(rawValue: "synthetic/\(paper.name)"),
                                                        role: paper.role, title: "Synthetic \(paper.file)"))
        }
        lock.withLock {
            manifest = try! Manifest(version: 2, generatedAt: generatedAt, files: entries)
            if let homework { manifest = try! manifest!.with(homework: entries.compactMap(homework)) }
            for (paper, data) in built {
                files[.digest(data)] = data
                byName[paper.file] = .digest(data)
            }
        }
    }

    /// Serves not-found for this paper's bytes, as if the connection dropped before them.
    func withhold(_ name: String?) { lock.withLock { withheld = name.flatMap { byName[$0] } } }

    func connect() async throws -> any WireTransport {
        let (provider, receiver, versions) = lock.withLock {
            connectionCount += 1
            return (Provider(manifestValue: manifest, files: files.filter { $0.key != withheld }), backupFolder, versionRange)
        }
        let (client, server) = InMemoryWireTransport.pair()
        Task {
            await Self.serve(server, provider: provider, putReceiver: receiver, versions: versions) { [weak self] frames in
                self?.count(frames)
            }
        }
        return client
    }

    private func count(_ frames: [WireMessage]) {
        lock.withLock {
            for frame in frames {
                if case .manifest = frame { manifestCount += 1 }
                if case .digest = frame { digestCount += 1 }
            }
        }
    }

    struct Provider: WireContentProvider {
        let manifestValue: Manifest?
        let files: [ContentHash: Data]
        struct Unavailable: Error {}
        func manifest() throws -> Manifest {
            guard let manifestValue else { throw Unavailable() }
            return manifestValue
        }
        func file(for hash: ContentHash) throws -> (any WireFile)? { files[hash].map(WireDataFile.init) }
    }

    /// The EP-21 server driver: answer each frame, then send DATA while any transfer has credit.
    static func serve(_ transport: any WireTransport, provider: Provider, putReceiver: (any WirePutReceiver)? = nil,
                      versions: ClosedRange<UInt16> = WireProtocol.supportedVersions,
                      sent: @escaping @Sendable ([WireMessage]) -> Void = { _ in }) async {
        var session = WireServerSession(provider: provider, putReceiver: putReceiver, versions: versions, now: .now)
        do {
            connection: while let bytes = try await transport.receive() {
                var input = bytes
                repeat {
                    let out = session.receive(input, now: .now)
                    input = Data()
                    if !out.outbound.isEmpty {
                        sent(out.outbound)
                        try await transport.send(out.bytes)
                    }
                    if out.closeTransport { break connection }
                    while session.hasPendingData { try await transport.send(session.pull(now: .now, maxFrames: 4).bytes) }
                } while session.hasPendingInput
            }
        } catch {}
        await transport.close()
    }

    /// A synthetic worksheet PDF: each page carries only the paper's name and page number.
    static func pdf(named name: String, pages: Int) -> Data {
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 200, height: 280))
        return renderer.pdfData { context in
            for page in 1...pages {
                context.beginPage()
                ("Synthetic \(name) page \(page)" as NSString).draw(at: CGPoint(x: 20, y: 20), withAttributes: [.font: UIFont.systemFont(ofSize: 12)])
            }
        }
    }
}

/// The Mac's backup folder for these tests, in memory: every PUT it stores, in order.
final class SyntheticBackupFolder: WirePutReceiver, @unchecked Sendable {
    struct Received { let header: InkBackupHeader; let bytes: Data }
    private let lock = NSLock()
    private var items: [Received] = []

    var received: [Received] { lock.withLock { items } }

    func begin(metadata: Data, size: UInt64, hash: ContentHash) throws -> (any WirePutSink)? {
        guard let header = try? InkBackupHeader.decode(metadata) else { throw WirePutRefusal.rejected }
        return Sink(folder: self, header: header)
    }

    fileprivate func keep(_ item: Received) { lock.withLock { items.append(item) } }

    private final class Sink: WirePutSink, @unchecked Sendable {
        let folder: SyntheticBackupFolder
        let header: InkBackupHeader
        var bytes = Data()
        init(folder: SyntheticBackupFolder, header: InkBackupHeader) {
            self.folder = folder
            self.header = header
        }
        func write(_ chunk: Data) throws { bytes += chunk }
        func commit() throws -> Bool {
            folder.keep(Received(header: header, bytes: bytes))
            return true
        }
        func abort() {}
    }
}
