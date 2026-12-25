import SwiftUI
import XCTest
import UIKit
import EmberSyncKit
@testable import EmberPad

/// EP242: PDFs from subfolders of the Mac's Ember Slate Imports folder. Each lands in the library folder named after
/// its subfolder, beside Imports, and is known from then on. Every PDF and name is synthetic.
@MainActor
final class ImportFoldersTests: XCTestCase {
    func testAMacSubfoldersPDFsAreFiledInTheirOwnFolderBesideImports() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("EP242-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let registryURL = root.appendingPathComponent("Imports/registry.json")
        let store = try LibraryStore(root: root.appendingPathComponent("Library", isDirectory: true))
        let library = LibraryController(store: store, inbox: root.appendingPathComponent("Inbox", isDirectory: true),
                                        importRegistryURL: registryURL)
        let syncFolder = LibrarySyncFolder(root: root.appendingPathComponent("Sync", isDirectory: true))
        func offer(_ name: String, in folder: String?) throws -> ImportOffer {
            let data = PDFImportTests.syntheticPDF("\(folder ?? "Top level") \(name)", pages: 1)
            let url = syncFolder.importURL(for: .digest(data))
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
            return try ImportOffer(name: name, folder: folder, sha256: .digest(data), size: Int64(data.count), modifiedAt: Date())
        }
        let offers = [try offer("Worksheet.pdf", in: nil), try offer("Worksheet.pdf", in: "数学"), try offer("Second.pdf", in: "数学")]

        await library.fileMacImports(offers, from: syncFolder)

        XCTAssertNil(library.errorMessage)
        let filed = Dictionary(uniqueKeysWithValues: library.documents.map { ($0.source.source.key, $0) })
        XCTAssertEqual(filed.keys.sorted(), ["Imports/Worksheet.pdf", "数学/Second.pdf", "数学/Worksheet.pdf"])
        XCTAssertEqual(filed["Imports/Worksheet.pdf"]?.source.sha256, offers[0].sha256)
        XCTAssertEqual(filed["数学/Worksheet.pdf"]?.source.sha256, offers[1].sha256, "each keeps its own bytes")
        XCTAssertEqual(library.subjectsWithCounts.map(\.name), ["Imports", "数学"], "top-level folders, side by side")
        XCTAssertEqual(library.subjectsWithCounts.map(\.count), [1, 2])
        XCTAssertFalse(library.documents.contains(where: \.canMoveToFolder), "Mac imports are not loose iPad imports")
        // Known from now on, never sent back to the Mac, and the transport copies are gone.
        XCTAssertEqual(LibraryController.knownImportHashes(registryURL), Set(offers.map(\.sha256)))
        XCTAssertTrue(ImportRegistry.load(from: registryURL).uploads.isEmpty)
        for offer in offers { XCTAssertFalse(FileManager.default.fileExists(atPath: syncFolder.importURL(for: offer.sha256).path)) }

        try await attachPicture(of: library, root: root)
    }

    /// The library with the subfolder open, sidebar and all.
    private func attachPicture(of library: LibraryController, root: URL) async throws {
        library.sidebarSelection = .subject("数学")
        let hosting = UIHostingController(rootView: LibraryView(
            library: library,
            presentation: PresentationState(),
            pairing: PairingController(),
            sync: SyncClient(library: library,
                             folder: LibrarySyncFolder(root: root.appendingPathComponent("Sync", isDirectory: true)),
                             credential: { nil },
                             defaults: UserDefaults(suiteName: "EmberPadImportFolders-" + UUID().uuidString)!),
            signingExpiryDate: Date().addingTimeInterval(30 * 86_400),
            thumbnailCache: nil))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 1194, height: 834)
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        for _ in 0..<3 {
            try await Task.sleep(for: .milliseconds(120))
            window.layoutIfNeeded()
        }
        let picture = XCTAttachment(image: UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        })
        picture.name = "library-import-folders"
        picture.lifetime = .keepAlways
        add(picture)
    }
}
