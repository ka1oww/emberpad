import Foundation
import Testing
@testable import EmberSyncKit

struct MoveDocumentTests {
    private func destination(_ store: LibraryStore, path: String = "ADDITIONAL QUESTIONS/CONCEPT REVIEW/Anchor.pdf") async throws -> LibraryFolderItem {
        let data = Data("target".utf8)
        let publication = try Publication(subject: "Chemistry", paperKey: PaperKey(rawValue: "anchor"), role: .student, title: "Anchor")
        let entry = try ManifestEntry(source: SourcePath(classFolder: "Chemistry", relativePath: path),
                                      sha256: .digest(data), size: Int64(data.count), modifiedAt: fixtureDate, publication: publication)
        _ = try await store.importPDF(data: data, entry: entry, pageCount: 1)
        return LibraryFolderItem(subject: "Chemistry", path: ["ADDITIONAL QUESTIONS", "CONCEPT REVIEW"], itemCount: 1)
    }

    @Test func moveKeepsDocumentPagesInkAndOriginalAcrossReopenAndInboxReplay() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        let url = root.appendingPathComponent("Inbox/Paper 3.pdf")
        let proposed = try SourcePath(classFolder: "Unfiled", relativePath: "Paper 3.pdf")
        let source = try await store.source(forInboxURL: url, proposed: proposed)
        let pdf = Data("loose original".utf8), ink = Data("editable strokes".utf8)
        let original = try await store.importPDF(data: pdf, source: source, pageCount: 2)
        try await store.saveDrawing(ink, documentID: original.id, page: 1, hasInk: true)
        let inserted = try await store.insertPage(.a4Squared, at: 2, documentID: original.id)
        let addedID = inserted.pages[2].id
        try await store.saveDrawing(Data("added page ink".utf8), documentID: original.id, pageID: addedID, hasInk: true)
        _ = try await store.setBookmark(true, pageID: addedID, documentID: original.id)
        let beforePages = try await store.pageManifest(documentID: original.id)
        let target = try await destination(store)
        let moved = try await store.moveDocument(original.id, to: target)
        #expect(moved.id == original.id)
        #expect(moved.subject == "Chemistry")
        #expect(moved.source.source.relativePath == "ADDITIONAL QUESTIONS/CONCEPT REVIEW/Paper 3.pdf")
        #expect(moved.role == original.role)
        #expect(moved.pairedDocumentID == original.pairedDocumentID)
        #expect(moved.importedAt == original.importedAt)
        #expect(try await store.pageManifest(documentID: moved.id) == beforePages)
        let reopened = try LibraryStore(root: root)
        let replaySource = try await reopened.source(forInboxURL: url, proposed: proposed)
        let replayed = try await reopened.importPDF(data: pdf, source: replaySource, pageCount: 2)
        #expect(replayed.id == original.id)
        #expect(try await reopened.drawing(documentID: original.id, page: 1) == ink)
        #expect(try await reopened.drawing(documentID: original.id, pageID: addedID) == Data("added page ink".utf8))
        #expect(try Data(contentsOf: await reopened.originalURL(documentID: original.id)) == pdf)
        #expect(try await reopened.documents().count == 2)
    }

    @Test func collisionRequiresConsentAndKeepBothNeverOverwrites() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        let target = try await destination(store, path: "ADDITIONAL QUESTIONS/CONCEPT REVIEW/paper 3.pdf")
        let original = try await store.importPDF(data: Data("loose".utf8), source: SourcePath(classFolder: "Unfiled", relativePath: "Paper 3.pdf"), pageCount: 1)
        await #expect(throws: LibraryError.folderNameCollision) { try await store.moveDocument(original.id, to: target) }
        #expect(try await store.document(original.id).subject == "Unfiled")
        let moved = try await store.moveDocument(original.id, to: target, keepBoth: true)
        #expect(moved.id == original.id)
        #expect(moved.source.source.filename == "Paper 3 (2).pdf")
        #expect(try await store.documents().count == 2)
    }

    @Test func onlyProvenLoosePDFsMoveAndOnlyToVisibleExistingFolders() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        let target = try await destination(store)
        let legacyMac = try ManifestEntry(source: SourcePath(classFolder: "Legacy", relativePath: "Mac.pdf"), sha256: .digest(Data("Mac".utf8)), size: 3, modifiedAt: fixtureDate)
        let delivered = try await store.importPDF(data: Data("Mac".utf8), entry: legacyMac, pageCount: 1)
        let grid = try await store.createGridNotebook(pdf: Data("grid".utf8))
        #expect(!delivered.canMoveToFolder)
        #expect(!grid.canMoveToFolder)
        for id in [delivered.id, grid.id] {
            await #expect(throws: LibraryError.invalidDocument) { try await store.moveDocument(id, to: target) }
        }
        let loose = try await store.importPDF(data: Data("loose".utf8), source: SourcePath(classFolder: "Unfiled", relativePath: "Loose.pdf"), pageCount: 1)
        #expect(loose.canMoveToFolder)
        for path in [["Missing"], ["Source"], [".."]] {
            let invalid = LibraryFolderItem(subject: "Chemistry", path: path, itemCount: 0)
            await #expect(throws: LibraryError.invalidPath) { try await store.moveDocument(loose.id, to: invalid) }
        }
    }
    @Test func legacyLooseReceiptsAndFilesRegistryProveProvenanceWithoutEnablingLegacyMac() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        let pdf = Data("legacy".utf8)
        let inboxSource = try await store.source(forInboxURL: root.appendingPathComponent("Inbox/Legacy.pdf"), proposed: SourcePath(classFolder: "Unfiled", relativePath: "Legacy.pdf"))
        let inbox = try await store.importPDF(data: pdf, entry: ManifestEntry(source: inboxSource, sha256: .digest(pdf), size: Int64(pdf.count), modifiedAt: fixtureDate), pageCount: 1)
        let files = try await store.importPDF(data: pdf, entry: ManifestEntry(source: SourcePath(classFolder: "Imports", relativePath: "Files.pdf"), sha256: .digest(pdf), size: Int64(pdf.count), modifiedAt: fixtureDate), pageCount: 1)
        let mac = try await store.importPDF(data: pdf, entry: ManifestEntry(source: SourcePath(classFolder: "Legacy Mac", relativePath: "Mac.pdf"), sha256: .digest(pdf), size: Int64(pdf.count), modifiedAt: fixtureDate), pageCount: 1)
        try await store.recognizeLooseImports(documentIDs: [files.id])
        #expect(try await store.document(inbox.id).canMoveToFolder)
        #expect(try await store.document(files.id).canMoveToFolder)
        #expect(try await store.document(mac.id).canMoveToFolder == false)
        let reopened = try LibraryStore(root: root)
        #expect(try await reopened.document(files.id).canMoveToFolder)
    }

    @Test func repeatedMovesKeepTheOriginalInboxIdentityAndCollisionSuffix() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        let target = try await destination(store, path: "ADDITIONAL QUESTIONS/CONCEPT REVIEW/Paper 3.pdf")
        let pdf = Data("loose".utf8)
        let url = root.appendingPathComponent("Inbox/Paper 3.pdf")
        let proposed = try SourcePath(classFolder: "Unfiled", relativePath: "Paper 3.pdf")
        let source = try await store.source(forInboxURL: url, proposed: proposed)
        let loose = try await store.importPDF(data: pdf, source: source, pageCount: 1)
        _ = try await store.moveDocument(loose.id, to: target, keepBoth: true)
        let parent = LibraryFolderItem(subject: "Chemistry", path: ["ADDITIONAL QUESTIONS"], itemCount: 1)
        _ = try await store.moveDocument(loose.id, to: parent)
        let reopened = try LibraryStore(root: root)
        let replay = try await reopened.source(forInboxURL: url, proposed: proposed)
        let same = try await reopened.importPDF(data: pdf, source: replay, pageCount: 1)
        #expect(same.id == loose.id)
        #expect(same.source.source.key == "Chemistry/ADDITIONAL QUESTIONS/Paper 3 (2).pdf")
        #expect(try await reopened.documents().count == 2)
    }

}
