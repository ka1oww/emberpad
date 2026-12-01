import Foundation
import Testing
@testable import EmberSyncKit

struct InboxRelinkTests {
    @Test func deliveryRelinkThenInboxReplayKeepsOneDocumentAndItsPagesAndInk() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let storeRoot = root.appendingPathComponent("Library")
        let store = try LibraryStore(root: storeRoot)
        let url = root.appendingPathComponent("Inbox/Worksheet.pdf")
        let proposed = try SourcePath(classFolder: "Unfiled", relativePath: "Worksheet.pdf")
        let source = try await store.source(forInboxURL: url, proposed: proposed)
        let pdf = Data("synthetic student PDF".utf8)
        let doc = try await store.importPDF(data: pdf, source: source, pageCount: 2)
        let pages = try await store.insertPage(.a3Squared, at: 1, documentID: doc.id)
        let addedID = pages.pages[1].id
        try await store.saveDrawing(Data("original ink".utf8), documentID: doc.id, page: 0, hasInk: true)
        try await store.saveDrawing(Data("added ink".utf8), documentID: doc.id, pageID: addedID, hasInk: true)
        let before = try await store.pageManifest(documentID: doc.id)
        let entry = try deliveredEntry(pdf, role: .student)
        let report = try await apply([entry], pdfs: [pdf], store: store, root: root)
        #expect(report.relinked == 1)

        // Reopen the store to prove the receipt survives an app restart.
        let reopened = try LibraryStore(root: storeRoot)
        let replaySource = try await reopened.source(forInboxURL: url, proposed: proposed)
        let replay = try await reopened.importPDF(data: pdf, source: replaySource, pageCount: 2)
        #expect(replay.id == doc.id)
        #expect(replay.source == entry)
        #expect(try await reopened.documents().count == 1)
        #expect(try await reopened.pageManifest(documentID: doc.id) == before)
        #expect(try await reopened.drawing(documentID: doc.id, page: 0) == Data("original ink".utf8))
        #expect(try await reopened.drawing(documentID: doc.id, pageID: addedID) == Data("added ink".utf8))
        let original = try await reopened.originalURL(documentID: doc.id)
        #expect(try Data(contentsOf: original) == pdf)
    }

    @Test func newLooseBytesStillFileUnderUnfiledAfterRelink() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root.appendingPathComponent("Library"))
        let url = root.appendingPathComponent("Inbox/Worksheet.pdf")
        let proposed = try SourcePath(classFolder: "Unfiled", relativePath: "Worksheet.pdf")
        let source = try await store.source(forInboxURL: url, proposed: proposed)
        let pdf = Data("first synthetic PDF".utf8)
        let doc = try await store.importPDF(data: pdf, source: source, pageCount: 1)
        _ = try await apply([deliveredEntry(pdf, role: .student)], pdfs: [pdf], store: store, root: root)

        // A sender can replace a retained file, and a separate URL can deliver the same bytes.
        let changed = try await store.importPDF(data: Data("new synthetic PDF".utf8), source: source, pageCount: 1)
        let otherSource = try await store.source(forInboxURL: root.appendingPathComponent("Inbox/New.pdf"),
                                                proposed: SourcePath(classFolder: "Unfiled", relativePath: "New.pdf"))
        let other = try await store.importPDF(data: pdf, source: otherSource, pageCount: 1)
        #expect(changed.id != doc.id)
        #expect(other.id != doc.id)
        #expect(changed.source.source.classFolder == "Unfiled")
        #expect(other.source.source.key == "Unfiled/New.pdf")
        #expect(try await store.documents().count == 3)
    }

    @Test func looseTeacherCopyRemainsStudentAndKeepsItsInk() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root.appendingPathComponent("Library"))
        let url = root.appendingPathComponent("Inbox/Teacher Copy.pdf")
        let proposed = try SourcePath(classFolder: "Unfiled", relativePath: "Teacher Copy.pdf")
        let source = try await store.source(forInboxURL: url, proposed: proposed)
        let pdf = Data("synthetic teacher PDF".utf8)
        let doc = try await store.importPDF(data: pdf, source: source, pageCount: 1)
        try await store.saveDrawing(Data("loose teacher ink".utf8), documentID: doc.id, page: 0, hasInk: true)
        let report = try await apply([deliveredEntry(pdf, role: .teacher)], pdfs: [pdf], store: store, root: root)
        #expect(report.relinked == 0)
        #expect(report.imported == 1)

        let replay = try await store.importPDF(data: pdf, source: store.source(forInboxURL: url, proposed: proposed), pageCount: 1)
        #expect(replay.id == doc.id)
        #expect(replay.source.source == proposed)
        #expect(replay.role == .student)
        #expect(replay.status == .current)
        #expect(try await store.documents().count == 2)
        #expect(try await store.drawing(documentID: doc.id, page: 0) == Data("loose teacher ink".utf8))
    }

    private func deliveredEntry(_ pdf: Data, role: DocumentRole) throws -> ManifestEntry {
        try ManifestEntry(source: SourcePath(classFolder: "Synthetic Class", relativePath: "Topic/\(role.rawValue).pdf"),
                          sha256: .digest(pdf), size: Int64(pdf.count), modifiedAt: fixtureDate,
                          publication: Publication(subject: "Synthetic Subject", paperKey: PaperKey(rawValue: "synthetic/replay"),
                                                   role: role, title: "Synthetic worksheet"))
    }

    private func apply(_ entries: [ManifestEntry], pdfs: [Data], store: LibraryStore, root: URL) async throws -> DeliveryReport {
        let folder = root.appendingPathComponent("Delivery")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for pdf in pdfs { try pdf.write(to: folder.appendingPathComponent(LibraryDelivery.fileName(for: .digest(pdf)))) }
        let manifest = try Manifest(version: 2, generatedAt: fixtureDate, files: entries)
        let delivery = InboxLibraryDelivery(manifest: manifest, manifestDigest: .digest(try ManifestCodec.encode(manifest)),
                                            filesDirectory: folder)
        return try await LibraryDeliveryApplier.apply(delivery, to: store, pageCount: { _ in 1 })
    }
}
