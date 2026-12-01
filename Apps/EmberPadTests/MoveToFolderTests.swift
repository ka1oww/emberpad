import XCTest
import PDFKit
import PencilKit
import EmberSyncKit
@testable import EmberPad

@MainActor
final class MoveToFolderTests: XCTestCase {
    func testMoveSurvivesRelaunchSyncDeliveryAndRetainedInboxWithEditableInk() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("EP202-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = root.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let data = PDFImportTests.syntheticPDF("Paper 3", pages: 2)
        try data.write(to: inbox.appendingPathComponent("Paper 3.pdf"))
        let store = try LibraryStore(root: root.appendingPathComponent("Library"))
        let sync = LibrarySyncFolder(root: root.appendingPathComponent("Sync"))
        let library = LibraryController(store: store, inbox: inbox, syncFolder: sync)
        await library.fileInbox()
        let loose = try XCTUnwrap(library.documents.first)
        let ink = PKDrawing(strokes: [PKStroke(ink: PKInk(.pen, color: .black), path: PKStrokePath(controlPoints: [
            PKStrokePoint(location: CGPoint(x: 20, y: 30), timeOffset: 0, size: CGSize(width: 3, height: 3), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2),
            PKStrokePoint(location: CGPoint(x: 60, y: 70), timeOffset: 0.1, size: CGSize(width: 3, height: 3), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        ], creationDate: Date()))]).dataRepresentation()
        try await store.saveDrawing(ink, documentID: loose.id, page: 1, hasInk: true)

        let targetData = PDFImportTests.syntheticPDF("Target", pages: 1)
        let publication = try Publication(subject: "Chemistry", paperKey: PaperKey(rawValue: "target"), role: .student, title: "Target")
        let target = try ManifestEntry(source: SourcePath(classFolder: "Chemistry", relativePath: "ADDITIONAL QUESTIONS/CONCEPT REVIEW/Target.pdf"),
                                       sha256: .digest(targetData), size: Int64(targetData.count), modifiedAt: Date(), publication: publication)
        _ = try await store.importPDF(data: targetData, entry: target, pageCount: 1)
        await library.refresh()
        let destination = try XCTUnwrap(library.moveDestinations.first { $0.path == ["ADDITIONAL QUESTIONS", "CONCEPT REVIEW"] })
        let completed = await library.moveDocument(loose.id, to: destination)
        XCTAssertTrue(completed)
        let pages = try await store.pageManifest(documentID: loose.id)

        // A new controller/store is a relaunch. Sync applies a fresh, unrelated Mac manifest before replaying Inbox.
        let reopened = try LibraryStore(root: root.appendingPathComponent("Library"))
        let relaunched = LibraryController(store: reopened, inbox: inbox, syncFolder: sync)
        let delivery = sync.root.appendingPathComponent(LibraryDelivery.folderName)
        try FileManager.default.createDirectory(at: delivery.appendingPathComponent("files"), withIntermediateDirectories: true)
        try targetData.write(to: delivery.appendingPathComponent("files/" + LibraryDelivery.fileName(for: target.sha256)))
        let manifest = try Manifest(version: 2, generatedAt: Date(), files: [target])
        try ManifestCodec.encode(manifest).write(to: delivery.appendingPathComponent("manifest.json"))
        let outcome = await relaunched.fileInbox(waitIfBusy: true)
        XCTAssertEqual(outcome?.route, .sync)
        XCTAssertEqual(outcome?.report?.unchanged, 1)
        XCTAssertNil(relaunched.errorMessage)
        XCTAssertEqual(relaunched.documents.count, 2)
        let moved = try XCTUnwrap(relaunched.documents.first { $0.id == loose.id })
        XCTAssertEqual(moved.source.source.key, "Chemistry/ADDITIONAL QUESTIONS/CONCEPT REVIEW/Paper 3.pdf")
        XCTAssertEqual(moved.role, loose.role)
        XCTAssertEqual(moved.pairedDocumentID, loose.pairedDocumentID)
        let savedInk = try await reopened.drawing(documentID: loose.id, page: 1)
        XCTAssertEqual(try PKDrawing(data: XCTUnwrap(savedInk)).strokes.count, 1)
        XCTAssertEqual(savedInk, ink)
        let savedPages = try await reopened.pageManifest(documentID: loose.id)
        XCTAssertEqual(savedPages, pages)
        let originalURL = try await reopened.originalURL(documentID: loose.id)
        XCTAssertEqual(try Data(contentsOf: originalURL), data)
    }
}
