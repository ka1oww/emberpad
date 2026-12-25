#if os(macOS)
import Foundation
import Testing
@testable import EmberSyncKit

/// EP242: subfolders of the Mac's Ember Slate Imports folder. A PDF one folder down lands in the iPad's library folder
/// of that name; what is left alone, older apps on either side, no doubles after a move, and a folder named like a
/// subject the Mac delivers. Every name and PDF is synthetic, in temporary folders.
@Suite(.serialized)
struct ImportFoldersTests {
    // MARK: - What the Mac offers

    @Test func onlyPlainPDFsOneFolderDownAreOfferedWithTheirFolder() throws {
        let mac = try MacFolder(); defer { mac.remove() }
        try mac.drop("top", "Top.pdf")
        try mac.drop("sheet", "数学/Sheet.pdf")
        try mac.drop("accented", "Cafe\u{301}/Menu.pdf")
        // Left alone: anything deeper, hidden, not a PDF, or in a folder the iPad could not show under its own name.
        try mac.drop("deep", "数学/Deeper/Deep.pdf")
        try mac.drop("hidden file", "数学/.Hidden.pdf")
        try mac.drop("text", "数学/Notes.txt")
        for folder in [".Hidden", "Source", "Notes Source (LaTeX)", " Leading space", "Back\\slash", "Bell\u{7}", "Bundle.rtfd"] {
            try mac.drop("left alone in \(folder)", "\(folder)/Left.pdf")
        }
        let outside = mac.base.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("%PDF outside".utf8).write(to: outside.appendingPathComponent("Outside.pdf"))
        try FileManager.default.createSymbolicLink(at: mac.url("Linked"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: mac.url("数学/Link.pdf"),
                                                   withDestinationURL: outside.appendingPathComponent("Outside.pdf"))

        let offers = try mac.folder.offers()
        #expect(offers.map(\.place) == ["Café/Menu.pdf", "数学/Sheet.pdf", "/Top.pdf"])
        // One Unicode form on the wire, whichever way the Mac stored the accent.
        #expect(offers.first?.folder?.unicodeScalars.elementsEqual("Caf\u{e9}".unicodeScalars) == true)
        for offer in offers { #expect(try mac.folder.file(for: offer.sha256)?.size == UInt64(offer.size)) }
        #expect(try mac.folder.file(for: .digest(Data("%PDF outside".utf8))) == nil)
        #expect(try mac.folder.file(for: .digest(Data("%PDF deep".utf8))) == nil)
    }

    @Test func aFileStillArrivingInASubfolderWaitsAndAVanishedFolderIsSkipped() throws {
        let mac = try MacFolder(); defer { mac.remove() }
        let sheet = try mac.drop("sheet", "数学/Sheet.pdf")
        let top = try mac.drop("top", "Top.pdf")
        #expect(try ImportsFolder(root: mac.root, settle: 60).offers().isEmpty, "changed a moment ago")
        #expect(try mac.folder.offers().count == 2)

        // Renamed after it was offered: its bytes are still served, from where they are now.
        try FileManager.default.moveItem(at: mac.url("数学"), to: mac.url("Renamed"))
        #expect(try mac.folder.file(for: sheet)?.size == UInt64("%PDF sheet".utf8.count))
        #expect(try mac.folder.offers().map(\.place) == ["Renamed/Sheet.pdf", "/Top.pdf"])
        // Gone after it was offered: not found, and the rest carries on.
        try FileManager.default.removeItem(at: mac.url("Renamed"))
        #expect(try mac.folder.file(for: sheet) == nil)
        #expect(try mac.folder.file(for: top) != nil)
        #expect(try mac.folder.offers().map(\.place) == ["/Top.pdf"])
    }

    @Test func aFolderSwappedForALinkAfterItWasOfferedServesNothing() throws {
        let mac = try MacFolder(); defer { mac.remove() }
        let sheet = try mac.drop("sheet", "数学/Sheet.pdf")
        #expect(try mac.folder.offers().count == 1)
        let moved = mac.base.appendingPathComponent("Elsewhere", isDirectory: true)
        try FileManager.default.moveItem(at: mac.url("数学"), to: moved)
        try FileManager.default.createSymbolicLink(at: mac.url("数学"), withDestinationURL: moved)
        #expect(try mac.folder.file(for: sheet) == nil)
    }

    @Test func filesWithTheSameNameInTwoFoldersKeepTheirOwnBytes() throws {
        let mac = try MacFolder(); defer { mac.remove() }
        // The same length and the same modification date, so only where they sit tells them apart.
        let hashes = try ["one", "two", "six"].enumerated().map { index, text in
            try mac.drop(text, ["Same.pdf", "数学/Same.pdf", "Café/Same.pdf"][index], modified: fixtureDate)
        }
        for _ in 0..<2 {
            let offers = try mac.folder.offers()
            #expect(Dictionary(uniqueKeysWithValues: offers.map { ($0.place, $0.sha256) })
                    == ["/Same.pdf": hashes[0], "数学/Same.pdf": hashes[1], "Café/Same.pdf": hashes[2]])
        }
    }

    @Test func aPDFFromTheIPadIsNotOfferedBackFromASubfolder() throws {
        let mac = try MacFolder(); defer { mac.remove() }
        #expect(try PDFImportTests.put(Data("%PDF from the iPad".utf8), PDFImportTests.header(UUID(), "From iPad.pdf"), into: mac.folder) == true)
        try FileManager.default.createDirectory(at: mac.url("数学"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: mac.url("From iPad.pdf"), to: mac.url("数学/Renamed.pdf"))
        #expect(try mac.folder.offers().isEmpty)
        // Once the teacher changes it, it is a new PDF.
        try mac.drop("edited", "数学/Renamed.pdf")
        #expect(try mac.folder.offers().map(\.place) == ["数学/Renamed.pdf"])
    }

    // MARK: - The manifest and older apps

    /// The offer and its checks as an iPad from before EP242 decodes them.
    private struct OldManifest: Codable {
        struct Offer: Codable {
            let name: String
            let sha256: ContentHash
            let size: Int64
            let modifiedAt: Date
        }
        let version: Int
        let generatedAt: Date
        let files: [ManifestEntry]
        let imports: [Offer]?
    }

    @Test func anOlderIPadIsServedAManifestItAcceptsAndCanMatch() throws {
        let mac = try MacFolder(); defer { mac.remove() }
        let provider = ImportsContentProvider(base: TestProvider(manifestValue: try syntheticManifest()), imports: mac.folder)
        try mac.drop("top", "Same.pdf")
        // Without a subfolder in use, every iPad since EP165 is served the bytes it always was.
        let plain = try ManifestCodec.encode(provider.manifest())
        #expect(try Self.served(provider, versions: 1...6).json == plain)
        #expect(try Self.served(provider, versions: 1...7).json == plain)
        #expect(!String(decoding: plain, as: UTF8.self).contains("folder"))

        try mac.drop("sheet", "数学/Same.pdf")
        try mac.drop("menu", "Café/Same.pdf")
        try mac.drop("own", "数学/Own.pdf")
        let old = try Self.served(provider, versions: 1...6)
        let decoded = try ManifestCodec.decoder().decode(OldManifest.self, from: old.json)
        // It refuses a whole manifest with a repeated name, so each name is its own; all four PDFs are there.
        #expect(Set(decoded.imports?.map(\.name) ?? []) == ["Same.pdf", "Same (2).pdf", "Same (3).pdf", "Own.pdf"])
        #expect(decoded.imports?.first { $0.name == "Same.pdf" }?.sha256 == .digest(Data("%PDF top".utf8)))
        // What it files is byte for byte what the Mac's digest covers, so its minute check settles.
        #expect(try ManifestCodec.encoder().encode(decoded) == old.json)
        #expect(old.digest == .digest(old.json))

        let new = try Self.served(provider, versions: WireProtocol.supportedVersions)
        #expect(new.digest == .digest(new.json))
        #expect(try ManifestCodec.decode(new.json).imports?.map(\.place)
                == ["数学/Own.pdf", "/Same.pdf", "Café/Same.pdf", "数学/Same.pdf"])
    }

    @Test func anOfferNamesOnlyAFolderTheIPadCanUse() throws {
        func offer(_ folder: String?) throws -> ImportOffer {
            try ImportOffer(name: "x.pdf", folder: folder, sha256: .digest(Data("x".utf8)), size: 1, modifiedAt: fixtureDate)
        }
        for folder in ["", " ", "..", ".hidden", "a/b", "a\\b", "Word Source", "tab\t"] {
            #expect(throws: (any Error).self) { try offer(folder) }
        }
        for folder in ["数学", "Café", "Text Sources", "Imports"] { #expect(try offer(folder).folder == folder) }
        let twice = [try offer("Cafe\u{301}"), try offer("Caf\u{e9}")]
        #expect(throws: (any Error).self) { try syntheticManifest().with(imports: twice) }
    }

    // MARK: - Loopback syncs

    @Test(.timeLimit(.minutes(1))) func aSyncFilesASubfoldersPDFInTheFolderOfThatNameOnce() async throws {
        let harness = try ImportHarness(); defer { harness.remove() }
        let mac = try MacFolder(root: harness.macImports)
        try mac.drop("top", "Same.pdf")
        try mac.drop("sheet", "数学/Same.pdf")
        try mac.drop("menu", "Cafe\u{301}/Menu.pdf")
        let first = try await harness.sync(mac: mac.folder)
        #expect(first.isComplete && first.imports.count == 3 && first.importsFailed == 0)
        #expect(try await harness.imported() == ["Café/Menu.pdf": "%PDF menu", "Imports/Same.pdf": "%PDF top", "数学/Same.pdf": "%PDF sheet"])
        // The iPad holds exactly the manifest the Mac serves, so its minute check has nothing to do.
        #expect(try await harness.isSettled(with: mac.folder))

        // Moved out of, into and between folders on the Mac: known PDFs, so nothing arrives again and nothing moves.
        try FileManager.default.moveItem(at: mac.url("数学/Same.pdf"), to: mac.url("Out.pdf"))
        try FileManager.default.moveItem(at: mac.url("Same.pdf"), to: mac.url("数学/In.pdf"))
        try FileManager.default.moveItem(at: mac.url("Cafe\u{301}/Menu.pdf"), to: mac.url("数学/Menu.pdf"))
        let before = try await harness.store.documents()
        let second = try await harness.sync(mac: mac.folder)
        #expect(second.isComplete && second.imports.isEmpty && second.backup == InkBackupReport())
        #expect(try await harness.store.documents() == before)

        // A new PDF in a folder already there joins it, under a free name.
        try mac.drop("another", "数学/Same.pdf")
        #expect(try await harness.sync(mac: mac.folder).imports.count == 1)
        #expect(try await harness.imported()["数学/Same (2).pdf"] == "%PDF another")
    }

    @Test(.timeLimit(.minutes(1))) func anOlderIPadFilesASubfoldersPDFUnderImportsAndItStaysThere() async throws {
        let harness = try ImportHarness(); defer { harness.remove() }
        let mac = try MacFolder(root: harness.macImports)
        try mac.drop("top", "Same.pdf")
        try mac.drop("sheet", "数学/Same.pdf")
        let old = try await harness.sync(mac: mac.folder, clientVersions: 1...6)
        #expect(old.isComplete && old.macVersion == 6 && old.imports.count == 2)
        #expect(try await harness.imported() == ["Imports/Same.pdf": "%PDF top", "Imports/Same (2).pdf": "%PDF sheet"])
        #expect(try await harness.isSettled(with: mac.folder, versions: 1...6))
        // Updated afterwards, it leaves both where they are.
        #expect(try await harness.sync(mac: mac.folder).imports.isEmpty)
        #expect(try await harness.imported().keys.sorted() == ["Imports/Same (2).pdf", "Imports/Same.pdf"])
    }

    @Test(.timeLimit(.minutes(1))) func anOlderMacOffersItsTopLevelAsBefore() async throws {
        let harness = try ImportHarness(); defer { harness.remove() }
        let mac = try MacFolder(root: harness.macImports)
        try mac.drop("top", "Top.pdf")
        let result = try await harness.sync(mac: mac.folder, serverVersions: 1...6)
        #expect(result.isComplete && result.macVersion == 6)
        #expect(try await harness.imported() == ["Imports/Top.pdf": "%PDF top"])
    }

    // MARK: - A folder named like a subject the Mac delivers

    /// The worst case: the Mac later delivers another PDF under the import's own path, then the import's own bytes
    /// under another path, then neither. The import keeps its bytes, ink and place throughout, and the subject's
    /// papers are filed, updated and archived exactly as without it.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aLibraryDeliveryNeverTouchesAnImportInItsSubject(inked: Bool) async throws {
        let harness = try ImportHarness(); defer { harness.remove() }
        let mac = try MacFolder(root: harness.macImports)
        let paper = Data("paper".utf8), other = Data("other".utf8), sheet = Data("%PDF sheet".utf8)
        func library(_ files: [(path: String, bytes: Data)], day: Double) throws -> (manifest: Manifest, files: [Data]) {
            let entries = try files.map { file in
                try publishedEntry("Synthetic Subject/\(file.path)", .student, path: file.path, bytes: String(decoding: file.bytes, as: UTF8.self))
            }
            return (try Manifest(version: 2, generatedAt: fixtureDate.addingTimeInterval(day * 86_400), files: entries), files.map(\.bytes))
        }
        _ = try await harness.sync(mac: mac.folder, library: library([("Paper.pdf", paper)], day: 0))
        try mac.drop("sheet", "Synthetic Subject/Paper.pdf")
        try mac.drop("sheet two", "Synthetic Subject/Sheet.pdf")
        #expect(try await harness.sync(mac: mac.folder, library: library([("Paper.pdf", paper)], day: 1)).imports.count == 2)
        // The subject's own Paper.pdf keeps its name; the import takes the next one.
        let imports = try await harness.store.documents().filter(\.isMacFolderImport)
        #expect(Set(imports.map(\.source.source.key)) == ["Synthetic Subject/Paper (2).pdf", "Synthetic Subject/Sheet.pdf"])
        if inked {
            for record in imports {
                try await harness.store.saveDrawing(Data("synthetic ink".utf8), documentID: record.id, page: 0, hasInk: true)
            }
        }
        let kept = try await harness.store.documents().filter(\.isMacFolderImport)

        for (day, files) in [[("Paper.pdf", paper), ("Sheet.pdf", other), ("Copy.pdf", sheet)],
                             [("Paper.pdf", paper), ("Sheet.pdf", paper)], [("Paper.pdf", other)]].enumerated() {
            let result = try await harness.sync(mac: mac.folder, library: library(files, day: Double(day + 2)))
            #expect(result.isComplete && result.imports.isEmpty)
            let documents = try await harness.store.documents()
            #expect(documents.filter(\.isMacFolderImport) == kept)
            let delivered = documents.filter { !$0.isMacFolderImport && $0.status == .current }
            #expect(Dictionary(uniqueKeysWithValues: delivered.map { ($0.source.source.relativePath, $0.source.sha256) })
                    == Dictionary(uniqueKeysWithValues: files.map { ($0.0, .digest($0.1)) }))
            #expect(try await harness.store.appliedDelivery()?.manifestGeneratedAt == fixtureDate.addingTimeInterval(Double(day + 2) * 86_400))
        }
        for record in kept {
            #expect(try Data(contentsOf: await harness.store.originalURL(documentID: record.id)).starts(with: sheet))
            #expect(try await harness.store.drawing(documentID: record.id, page: 0) == (inked ? Data("synthetic ink".utf8) : nil))
        }
        #expect(try await harness.store.previousVersions().allSatisfy { version in !kept.contains { $0.id == version.documentID } })
    }

    /// A loose Inbox PDF at the import's path is filed beside it, and never makes it a movable loose import.
    @Test func aLooseInboxDeliveryDoesNotTakeAnImportsPlace() async throws {
        let root = temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        let data = Data("%PDF sheet".utf8)
        let offer = try ImportOffer(name: "Sheet.pdf", folder: "数学", sha256: .digest(data), size: Int64(data.count), modifiedAt: fixtureDate)
        let record = try await store.importFromMac(offer, data: data, pageCount: 1)
        let loose = try await store.importPDF(data: Data("%PDF loose".utf8), source: record.source.source, pageCount: 1)
        #expect(loose.id != record.id)
        #expect(try await store.source(forInboxURL: root.appendingPathComponent("Inbox/Sheet.pdf"), proposed: record.source.source).filename == "Sheet (2).pdf")
        _ = try await store.recognizeLooseImports()
        #expect(try await store.document(record.id) == record && !record.canMoveToFolder)
        #expect(record.subject == "数学" && record.title == "Sheet.pdf")
    }

    @Test func anAccentStoredEitherWayIsOneLibraryFolder() async throws {
        let root = temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        try await store.importPDF(data: Data("decomposed".utf8), source: SourcePath(classFolder: "Cafe\u{301}", relativePath: "Sheet.pdf"), pageCount: 1)
        let data = Data("%PDF composed".utf8)
        let offer = try ImportOffer(name: "Sheet.pdf", folder: "Caf\u{e9}", sha256: .digest(data), size: Int64(data.count), modifiedAt: fixtureDate)
        #expect(try await store.importFromMac(offer, data: data, pageCount: 1).source.source.relativePath == "Sheet (2).pdf")
        #expect(Set(try await store.documents().map(\.subject)).count == 1)
    }

    // MARK: - Helpers

    /// The manifest and digest a real server session answers an iPad speaking `versions` with.
    private static func served(_ provider: any WireContentProvider, versions: ClosedRange<UInt16>) throws -> (json: Data, digest: ContentHash) {
        var pair = SessionPair(serving: provider, clientVersions: versions)
        let (_, request) = try pair.client.requestManifest(now: wireT0)
        let events = pair.toClient(pair.toServer(request)).events
        guard case .manifest(_, let manifest)? = events.first else { throw WireTestFailure() }
        let (_, ask) = try pair.client.requestDigest(now: wireT0)
        guard case .digest(_, let digest)? = pair.toClient(pair.toServer(ask)).events.first else { throw WireTestFailure() }
        return (try ManifestCodec.encode(manifest), digest)
    }
}

/// A temporary Ember Slate Imports folder. Files are offered at once.
private struct MacFolder {
    let base: URL
    let root: URL
    let folder: ImportsFolder

    init(root: URL? = nil) throws {
        base = temporaryRoot()
        self.root = root ?? base.appendingPathComponent("Ember Slate Imports", isDirectory: true)
        folder = ImportsFolder(root: self.root, settle: 0, now: { Date().addingTimeInterval(10) })
        try folder.prepare()
    }

    func remove() { try? FileManager.default.removeItem(at: base) }

    func url(_ path: String) -> URL { root.appendingPathComponent(path) }

    /// Writes `%PDF <text>` at `path`, creating its folder.
    @discardableResult
    func drop(_ text: String, _ path: String, modified: Date? = nil) throws -> ContentHash {
        let data = Data("%PDF \(text)".utf8)
        try FileManager.default.createDirectory(at: url(path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url(path))
        if let modified { try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url(path).path) }
        return .digest(data)
    }
}

private extension ImportHarness {
    /// Every PDF from the Mac's folder in the iPad's library: its place and its bytes.
    func imported() async throws -> [String: String] {
        var result: [String: String] = [:]
        for record in try await store.documents() where record.source.publication == nil {
            result[record.source.source.key] = String(decoding: try Data(contentsOf: await store.originalURL(documentID: record.id)), as: UTF8.self)
        }
        return result
    }

    /// The iPad's minute check: the digest the Mac answers equals the delivery the library last filed.
    func isSettled(with mac: ImportsFolder, versions: ClosedRange<UInt16> = WireProtocol.supportedVersions) async throws -> Bool {
        var pair = SessionPair(serving: ImportsContentProvider(base: backup.provider(try backup.manifest()), imports: mac), clientVersions: versions)
        let (id, request) = try pair.client.requestDigest(now: wireT0)
        let filed = try #require(try await store.appliedDelivery()).manifestSHA256
        return pair.toClient(pair.toServer(request)).events == [.digest(id, filed)]
    }
}
#endif
