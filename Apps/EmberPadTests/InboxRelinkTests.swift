import XCTest
import EmberSyncKit
@testable import EmberPad

/// Synthetic retained Inbox PDFs replay after a manifest has filed their document into a class.
@MainActor
final class InboxRelinkTests: XCTestCase {
    private var root: URL!
    private var inbox: URL!
    private var store: LibraryStore!
    private var library: LibraryController!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("EP201-" + UUID().uuidString)
        inbox = root.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        store = try LibraryStore(root: root.appendingPathComponent("Library"))
        library = LibraryController(store: store, inbox: inbox,
                                    syncFolder: LibrarySyncFolder(root: root.appendingPathComponent("Sync")))
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    func testSyncRelinkAndRepeatedInboxPassesKeepOneDocumentWithItsPagesAndInk() async throws {
        try await assertRelinkAndReplay(route: .sync)
    }

    func testInboxDeliveryRelinkAndRepeatedPassesKeepOneDocumentWithItsPagesAndInk() async throws {
        try await assertRelinkAndReplay(route: .inbox)
    }

    private func assertRelinkAndReplay(route: LibraryDeliveryRoute) async throws {
        let pdf = PDFImportTests.syntheticPDF("Synthetic student", pages: 2)
        let loose = inbox.appendingPathComponent("Worksheet.pdf")
        try pdf.write(to: loose)
        await library.fileInbox()
        let doc = try XCTUnwrap(library.documents.first)
        XCTAssertEqual(doc.source.source.key, "Unfiled/Worksheet.pdf")
        let added = try await store.insertPage(.a3Squared, at: 1, documentID: doc.id)
        let addedID = added.pages[1].id
        try await store.saveDrawing(Data("original ink".utf8), documentID: doc.id, page: 0, hasInk: true)
        try await store.saveDrawing(Data("added ink".utf8), documentID: doc.id, pageID: addedID, hasInk: true)
        let pages = try await store.pageManifest(documentID: doc.id)
        let entry = try deliver(pdf, role: .student, route: route)

        // fileInbox applies the delivery first, then rereads the retained loose PDF in the same pass.
        let outcome = await library.fileInbox()
        XCTAssertEqual(outcome?.report?.relinked, 1)
        XCTAssertEqual(outcome?.route, route)
        await library.fileInbox()

        XCTAssertNil(library.errorMessage)
        XCTAssertEqual(library.documents.count, 1)
        let kept = try await store.document(doc.id)
        XCTAssertEqual(kept.source, entry)
        XCTAssertTrue(kept.hasInk)
        let keptPages = try await store.pageManifest(documentID: doc.id)
        let ink = try await store.drawing(documentID: doc.id, page: 0)
        let addedInk = try await store.drawing(documentID: doc.id, pageID: addedID)
        let original = try await store.originalURL(documentID: doc.id)
        XCTAssertEqual(keptPages, pages)
        XCTAssertEqual(ink, Data("original ink".utf8))
        XCTAssertEqual(addedInk, Data("added ink".utf8))
        XCTAssertEqual(try Data(contentsOf: original), pdf)
        XCTAssertTrue(FileManager.default.fileExists(atPath: loose.path))
    }

    func testNewLoosePDFAfterRelinkStillFilesUnderUnfiled() async throws {
        let pdf = PDFImportTests.syntheticPDF("Synthetic student", pages: 1)
        try pdf.write(to: inbox.appendingPathComponent("Worksheet.pdf"))
        await library.fileInbox()
        _ = try deliver(pdf, role: .student)
        await library.fileInbox()
        try PDFImportTests.syntheticPDF("Synthetic new", pages: 1).write(to: inbox.appendingPathComponent("New.pdf"))
        await library.fileInbox()

        XCTAssertNil(library.errorMessage)
        XCTAssertEqual(library.documents.count, 2)
        XCTAssertEqual(Set(library.documents.map { $0.source.source.key }),
                       ["Synthetic Class/Topic/student.pdf", "Unfiled/New.pdf"])
    }

    func testLooseTeacherCopyStaysStudentAndKeepsItsInkAfterDeliveryAndReplay() async throws {
        let pdf = PDFImportTests.syntheticPDF("Synthetic teacher", pages: 1)
        try pdf.write(to: inbox.appendingPathComponent("Teacher Copy.pdf"))
        await library.fileInbox()
        let doc = try XCTUnwrap(library.documents.first)
        try await store.saveDrawing(Data("loose teacher ink".utf8), documentID: doc.id, page: 0, hasInk: true)
        _ = try deliver(pdf, role: .teacher)
        await library.fileInbox()
        await library.fileInbox()

        XCTAssertNil(library.errorMessage)
        XCTAssertEqual(library.documents.count, 2)
        let kept = try await store.document(doc.id)
        XCTAssertEqual(kept.source.source.key, "Unfiled/Teacher Copy.pdf")
        XCTAssertEqual(kept.role, .student)
        XCTAssertEqual(kept.status, .current)
        let ink = try await store.drawing(documentID: doc.id, page: 0)
        XCTAssertEqual(ink, Data("loose teacher ink".utf8))
        XCTAssertEqual(library.documents.filter { $0.role == .teacher }.count, 1)
    }

    @discardableResult
    private func deliver(_ pdf: Data, role: DocumentRole, route: LibraryDeliveryRoute = .sync) throws -> ManifestEntry {
        let entry = try ManifestEntry(source: SourcePath(classFolder: "Synthetic Class", relativePath: "Topic/\(role.rawValue).pdf"),
                                      sha256: .digest(pdf), size: Int64(pdf.count), modifiedAt: Date(timeIntervalSince1970: 1_793_900_000),
                                      publication: Publication(subject: "Synthetic Subject", paperKey: PaperKey(rawValue: "synthetic/replay"),
                                                               role: role, title: "Synthetic worksheet"))
        let deliveryRoot = route == .sync ? root.appendingPathComponent("Sync") : inbox!
        let delivery = deliveryRoot.appendingPathComponent(LibraryDelivery.folderName)
        let files = delivery.appendingPathComponent(LibraryDelivery.filesFolderName)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try pdf.write(to: files.appendingPathComponent(LibraryDelivery.fileName(for: entry.sha256)))
        let manifest = try Manifest(version: 2, generatedAt: Date(timeIntervalSince1970: 1_793_900_000), files: [entry])
        try ManifestCodec.encode(manifest).write(to: delivery.appendingPathComponent(LibraryDelivery.manifestName))
        return entry
    }
}
